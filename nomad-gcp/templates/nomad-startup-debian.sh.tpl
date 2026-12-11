#!/bin/bash

export DEBIAN_FRONTEND=noninteractive
CODENAME="$(. /etc/os-release && echo "$VERSION_CODENAME")"
[ "$CODENAME" = "bookworm" ] || { echo "nomad-startup-debian.sh needs Debian 12 (bookworm), found '$CODENAME'. Check machine_image_family and machine_image_os."; exit 1; }

# if the host is on the cgroup version of its runtime (v2 for podman, v1 for docker) and nomad is installed then the system has been initialized and does not need to be re-initialized
# an image that already boots the right cgroup version still runs the initialization on its first boot
if [ "${use_podman}" == "true" ]; then
	if stat -fc %T /sys/fs/cgroup/ | grep -q cgroup2fs && command -v nomad >/dev/null 2>&1; then
		echo "cgroup v2 is active and Nomad is installed, skipping system initialization"
		exit 0
	fi
elif stat -fc %T /sys/fs/cgroup/ | grep -q tmpfs && command -v nomad >/dev/null 2>&1; then
	echo "cgroup v1 is active and Nomad is installed, skipping system initialization"
	exit 0
fi
echo "Running system initialization"

log() {
	msg=$1
	color="\e[1;36m" # Bold, Cyan
	reset="\e[0m"
	#echo -e "$${color}$${msg}$${reset}"
	echo -e "$${msg}"
}

tune_io_scheduler() {
	log "--------------------------------------"
	log "Tuning kernel IO scheduler if needed"
	log "--------------------------------------"
	if [ -f /sys/block/nvme0n1/queue/scheduler ] && grep -q 'mq-deadline' /sys/block/nvme0n1/queue/scheduler
	then
		echo 'mq-deadline' > /sys/block/nvme0n1/queue/scheduler
		echo 'ACTION=="add|change", KERNEL=="nvme0n1", ATTR{queue/scheduler}="mq-deadline"' > /etc/udev/rules.d/99-circleci-io-scheduler.rules
	update-grub
	fi
}

${apt_helpers}

system_update() {
	log "--------------------------------------"
	log "Updating system"
	log "--------------------------------------"
	retry apt-get update
	retry apt-get -y upgrade
}

retry() {
    local -r -i max_attempts=${apt_retry_max_attempts}
    local -i attempt_num=1

    until "$@"; do
        if (( attempt_num == max_attempts )); then
            echo "Attempt $attempt_num failed and there are no more attempts left!"
            exit 1
        else
            echo "Attempt $attempt_num failed! Trying again in 5s... ($attempt_num/$max_attempts)"
            ((attempt_num++))
            sleep 5
        fi
    done
}

install() {
	package=$@
	log "--------------------------------------"
	log "Installing $${package}"
	log "--------------------------------------"
	retry apt-get install -y $${package}
}

mitigate_cve_2026_31431() {
  echo "install algif_aead /bin/false" > /etc/modprobe.d/disable-algif.conf
  rmmod algif_aead 2>/dev/null || true
}

add_docker_repo() {
	retry apt-get install -y apt-transport-https ca-certificates curl
	mkdir -p /etc/apt/keyrings
	retry curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
	echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $CODENAME stable" | tee /etc/apt/sources.list.d/docker.list
}

enabled_docker_userns() {
	# Enabled user namespacing in Docker (root in container != root on host)
	# Mitigates CVE 2019-5736
	[ -f /etc/docker/daemon.json ] || echo '{}' > /etc/docker/daemon.json
	tmp=$(mktemp)
	cp /etc/docker/daemon.json /etc/docker/daemon.json.orig

	echo "--------------------------------------"
	echo "   Creating docker daemon file"
	echo "--------------------------------------"

	cat <<-EOT > /etc/docker/daemon.json
	{
		"userns-remap": "default",
		"default-address-pools": [
			{ "base":"${docker_network_cidr}" , "size":24 }
		]
	}
	EOT
	echo 'export no_proxy="true"' >> /etc/default/docker

	systemctl restart docker
}

configure_circleci() {
	log "----------------------------------------------"
	log "Configuring CircleCI"
	log "----------------------------------------------"
	public_ip="$(curl -H 'Metadata-Flavor: Google' http://169.254.169.254/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip)"
	private_ip="$(hostname --ip-address)"
	if ! (echo $public_ip | grep -qP "^[\d.]+$"); then
		echo "Setting the IPv4 address below in /etc/circleci/public-ipv4."
		echo "This address will be used in builds with \"Rebuild with SSH\"."
		mkdir -p /etc/circleci
		echo $private_ip | tee /etc/circleci/public-ipv4
	fi
}

setup_liveness_check() {
	log "----------------------------------------------"
	log "Setting up Nomad liveness check"
	log "----------------------------------------------"
	echo "${set_unhealthy_script}" | base64 -d > /usr/local/bin/nomad-set-unhealthy.sh
	chmod 0700 /usr/local/bin/nomad-set-unhealthy.sh

	echo "${liveness_check_script}" | base64 -d > /usr/local/bin/nomad-liveness-check.sh
	chmod 0700 /usr/local/bin/nomad-liveness-check.sh

	cat <<-EOT > /etc/systemd/system/nomad-liveness-check.service
	[Unit]
	Description=Nomad client liveness check
	After=network.target
	[Service]
	Type=simple
	Restart=always
	RestartSec=30
	StartLimitIntervalSec=3600
	StartLimitBurst=3
	ExecStart=/usr/local/bin/nomad-liveness-check.sh
	StandardOutput=journal
	StandardError=journal
	[Install]
	WantedBy=multi-user.target
	EOT

	cat <<-EOT > /etc/logrotate.d/nomad-liveness-check
	/var/log/nomad-liveness-check.log {
	    daily
	    rotate 7
	    compress
	    missingok
	    notifempty
	    copytruncate
	}
	EOT

	systemctl daemon-reload
	systemctl enable --now nomad-liveness-check
}

install_nomad() {
	log "----------------------------------------------"
	log "Installing Nomad version ${nomad_version}"
	log "----------------------------------------------"
	retry apt-get install -y nomad=${nomad_version}

	nomad --version || ( echo "Nomad failed to install" && exit 1 )
}

configure_nomad() {

	log "----------------------------------------------"
	log "Installing TLS Certificates"
	log "----------------------------------------------"

	mkdir -p /etc/ssl/nomad/
	chmod 0755 /etc/ssl/nomad/
	cat <<-EOT > /etc/ssl/nomad/client.pem
	${client_tls_cert}
	EOT
	cat <<-EOT > /etc/ssl/nomad/key.pem
	${client_tls_key}
	EOT
	cat <<-EOT > /etc/ssl/nomad/ca.pem
	${tls_ca}
	EOT
	ls -l /etc/ssl/nomad

	echo "----------------------------------------------"
	echo "      Setting environment variables"
	echo "----------------------------------------------"
	echo 'export NOMAD_CACERT=/etc/ssl/nomad/ca.pem' >> /etc/environment
	echo 'export NOMAD_CLIENT_CERT=/etc/ssl/nomad/client.pem' >> /etc/environment
	echo 'export NOMAD_CLIENT_KEY=/etc/ssl/nomad/key.pem' >> /etc/environment

	[ "${external_nomad_server}" == "true" ] && SCHEME="https" || SCHEME="http"
	echo "export NOMAD_ADDR=$SCHEME://localhost:4646" >> /etc/environment

	source /etc/environment
	env | grep "NOMAD_"

	log "Setting nomad configuration"
	mkdir -p /etc/nomad
	cat <<-EOT > /etc/nomad/client.hcl
	log_level = "DEBUG"
	name = "$(hostname)"
	data_dir = "/opt/nomad"
	datacenter = "default"
	advertise {
	  http = "$(hostname --ip-address)"
	  rpc = "$(hostname --ip-address)"
	  serf = "$(hostname --ip-address)"
	}
	client {
	  enabled = true
	EOT
	# Expecting to have DNS record for nomad server(s)
	if [ "${add_server_join}" ]; then
	cat <<-EOT >> /etc/nomad/client.hcl
	  server_join = {
		retry_join = ["${server_retry_join}"]
	  }
	EOT
	fi
	cat <<-EOT >> /etc/nomad/client.hcl
	  node_class = "linux-64bit"
	}
	plugin "raw_exec" {
	  config {
	    enabled = true
	  }
	}
	telemetry {
	  collection_interval = "1s"
	  disable_hostname = true
	  prometheus_metrics = true
	  publish_allocation_metrics = true
	  publish_node_metrics = true
	}
	EOT

	if [ "${external_nomad_server}" == "true" ]; then
	cat <<-EOT >> /etc/nomad/client.hcl
	tls {
		http = true
		rpc  = true
		# This verifies the CN ([role].[region].nomad) in the certificate,
		# not the hostname or DNS name of the of the remote party.
		# https://learn.hashicorp.com/tutorials/nomad/security-enable-tls?in=nomad/transport-security#node-certificates
		verify_server_hostname = true
		verify_https_client = false
		ca_file   = "/etc/ssl/nomad/ca.pem"
		cert_file = "/etc/ssl/nomad/client.pem"
		key_file  = "/etc/ssl/nomad/key.pem"
	}
	EOT
	else
	cat <<-EOT >> /etc/nomad/client.hcl
	tls {
		http = false
		rpc  = true
		# This verifies the CN ([role].[region].nomad) in the certificate,
		# not the hostname or DNS name of the of the remote party.
		# https://learn.hashicorp.com/tutorials/nomad/security-enable-tls?in=nomad/transport-security#node-certificates
		verify_server_hostname = true
		verify_https_client = false
		ca_file   = "/etc/ssl/nomad/ca.pem"
		cert_file = "/etc/ssl/nomad/client.pem"
		key_file  = "/etc/ssl/nomad/key.pem"
	}
	EOT
	fi
	ls -l /etc/nomad/client.hcl

	echo "--------------------------------------"
	echo "  Disabling systemd-resolved DNS cache"
	echo "--------------------------------------"
	mkdir -p /etc/systemd/resolved.conf.d
	cat <<-EOT > /etc/systemd/resolved.conf.d/no-cache.conf
	[Resolve]
	Cache=no
	EOT
	systemctl restart systemd-resolved

	log "Writing nomad systemd unit"
	cat <<-EOT > /etc/systemd/system/nomad.service
	[Unit]
	Description="nomad"
	OnFailure=nomad-reconnect.service
	StartLimitIntervalSec=300
	StartLimitBurst=5
	[Service]
	Environment="NOMAD_CACERT=/etc/ssl/nomad/ca.pem"
	Environment="NOMAD_CLIENT_CERT=/etc/ssl/nomad/client.pem"
	Environment="NOMAD_CLIENT_KEY=/etc/ssl/nomad/key.pem"
	Environment="NOMAD_ADDR=$NOMAD_ADDR"
	Restart=always
	RestartSec=30
	TimeoutStartSec=1m
	ExecStart=/usr/bin/nomad agent -config /etc/nomad/client.hcl
	[Install]
	WantedBy=multi-user.target
	EOT

	echo "----------------------------------------------"
	log "Starting up nomad"
	echo "----------------------------------------------"
	systemctl enable --now nomad

	echo "--------------------------------------"
	echo "  Creating nomad reconnect handler"
	echo "--------------------------------------"
	cat <<-EOT > /usr/local/bin/nomad-reconnect.sh
	#!/bin/bash
	log() {
	    echo "\$(date -u '+%Y-%m-%dT%H:%M:%SZ') [nomad-reconnect] \$*" | tee -a /var/log/nomad-liveness-check.log
	}
	log "Nomad failed — flushing DNS cache and restarting"
	resolvectl flush-caches
	sleep 30
	systemctl restart nomad.service
	log "Nomad restarted"
	EOT
	chmod 0700 /usr/local/bin/nomad-reconnect.sh

	cat <<-EOT > /etc/systemd/system/nomad-reconnect.service
	[Unit]
	Description=Nomad reconnect after failure
	[Service]
	Type=oneshot
	ExecStart=/usr/local/bin/nomad-reconnect.sh
	EOT

	systemctl daemon-reload
}

create_ci_network() {
	docker network create \
	   --label keep \
	   --driver=bridge \
	   --opt com.docker.network.bridge.name=ci-privileged \
	   ci-privileged
}

setup_docker_gc() {
	log "--------------------------------------"
	log "setting up Docker garbage collection"
	log "--------------------------------------"

	cat <<-EOT > /etc/systemd/system/docker-gc.service
	[Unit]
	Description=Docker garbage collector
	[Service]
	Type=simple
	Restart=always
	ExecStart=/etc/docker-gc-start.rc
	ExecStop=/bin/bash -c "docker rm -f docker-gc || true"
	[Install]
	WantedBy=multi-user.target
	EOT
	chown root:root /etc/systemd/system/docker-gc.service
	chmod 0600 /etc/systemd/system/docker-gc.service

	cat <<-EOT > /etc/docker-gc-start.rc
	#!/bin/bash
	set -euo pipefail
	timeout 1m docker pull circleci/docker-gc:2.0
	docker rm -f docker-gc || true
	# Will return exit 0 if volume already exists
	docker volume create docker-gc --label=keep
	docker run \
	  --rm \
	  --interactive \
	  --name "docker-gc" \
	  --privileged \
	  --userns=host \
	  --volume /var/run/docker.sock:/var/run/docker.sock \
	  --volume /var/lib/docker:/var/lib/docker:ro \
	  --volume docker-gc:/state \
	  --network=ci-privileged \
	  --network-alias=docker-gc.internal.circleci.com \
	  "circleci/docker-gc:2.0" \
	  -threshold-percent 50 \
	  -o11y-format text
	EOT
	chmod 0700 /etc/docker-gc-start.rc

	echo "----------------------------------------------"
	log "starting docker garbage collection"
	echo "----------------------------------------------"
	systemctl enable --now docker-gc
}

revert_cgroups(){
      sudo sed -i '/^GRUB_CMDLINE_LINUX/ s/"$/ systemd.unified_cgroup_hierarchy=0"/' /etc/default/grub
      sudo update-grub
}

enable_cgroups_v2(){
      local f rc=0
      for f in /etc/default/grub /etc/default/grub.d/*.cfg; do
            [ -f "$f" ] || continue
            sudo sed -i '/^GRUB_CMDLINE_LINUX/ s/ systemd.unified_cgroup_hierarchy=0//g' "$f" || rc=1
      done
      sudo update-grub || rc=1
      return $rc
}

if [ "${use_podman}" == "true" ] && stat -fc %T /sys/fs/cgroup/ | grep -q tmpfs; then
	echo "--------------------------------------"
	echo "	Enabling Cgroup v2 for Podman"
	echo "--------------------------------------"
	cgroup_v2_marker=/var/lib/circleci/cgroup-v2-reboot
	if [ -e "$cgroup_v2_marker" ]; then
		echo "ERROR: cgroup v1 is still active after the reboot to enable cgroup v2, stopping. Kernel command line: $(cat /proc/cmdline)"
		exit 1
	fi
	if ! enable_cgroups_v2 || grep -q 'systemd.unified_cgroup_hierarchy=0' /boot/grub/grub.cfg; then
		echo "ERROR: could not remove systemd.unified_cgroup_hierarchy=0 from the kernel command line, stopping"
		exit 1
	fi
	mkdir -p /var/lib/circleci
	touch "$cgroup_v2_marker"
	echo "Rebooting once to enable cgroup v2"
	reboot
	exit 0
fi

# Switch before the initialization: the DOCKER-USER rules it adds do not survive a reboot.
# The same reboot boots the newest kernel, apt-get upgrade does not install a kernel with a new ABI.
if [ "${use_podman}" != "true" ] && stat -fc %T /sys/fs/cgroup/ | grep -q cgroup2fs; then
	echo "--------------------------------------"
	echo "	Enabling Cgroup v1 for Docker"
	echo "--------------------------------------"
	cgroup_v1_marker=/var/lib/circleci/cgroup-v1-reboot
	if [ -e "$cgroup_v1_marker" ]; then
		echo "ERROR: cgroup v2 is still active after the reboot to enable cgroup v1, stopping. Kernel command line: $(cat /proc/cmdline)"
		exit 1
	fi
	prepare_apt
	retry apt-get update
	install linux-image-cloud-amd64
	if ! revert_cgroups || ! grep -q 'systemd.unified_cgroup_hierarchy=0' /boot/grub/grub.cfg; then
		echo "ERROR: could not add systemd.unified_cgroup_hierarchy=0 to the kernel command line, stopping"
		exit 1
	fi
	mkdir -p /var/lib/circleci
	touch "$cgroup_v1_marker"
	echo "Rebooting once to enable cgroup v1"
	reboot
	exit 0
fi

tune_io_scheduler
prepare_apt
mitigate_cve_2026_31431

retry apt-get update
distrust_compromised_ca_roots
install wget gpg coreutils jq

echo "--------------------------------------"
echo "  Adding HashiCorp apt repository"
echo "--------------------------------------"
wget -O- https://apt.releases.hashicorp.com/gpg | gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $CODENAME main" | tee /etc/apt/sources.list.d/hashicorp.list

if [ "${use_podman}" != "true" ]; then
echo "--------------------------------------"
echo "  Adding Docker apt repository"
echo "--------------------------------------"
add_docker_repo
fi

system_update

if [ "${use_podman}" == "true" ]; then

echo "----------------------------------------"
echo "	Installing Podman  "
echo "----------------------------------------"
install podman

echo "--------------------------------------"
echo "    Configuring cgroupv2 tuning"
echo "--------------------------------------"

mkdir -p /etc/systemd/system/system.slice.d
cat <<-EOT > /etc/systemd/system/system.slice.d/cgroup.conf
[Slice]
CPUWeight=1000
IOWeight=1000
EOT

mkdir -p /etc/systemd/system/podman.service.d
cat <<-EOT > /etc/systemd/system/podman.service.d/cgroup.conf
[Service]
CPUWeight=1000
IOWeight=1000
OOMScoreAdjust=-1000
EOT

total_cpus=$(nproc)
CIRCLECI_CPU_QUOTA="$((total_cpus * ${podman_cpu_quota_percent}))%"

if [ -n "${podman_tasks_max}" ]; then
	CIRCLECI_TASKS_MAX="${podman_tasks_max}"
else
	max_pids=$(cat /proc/sys/kernel/pid_max)
	CIRCLECI_TASKS_MAX=$((max_pids - 2048))
fi

mkdir -p /etc/systemd/system/circleci.slice.d
cat <<-EOT > /etc/systemd/system/circleci.slice.d/cgroup.conf
[Slice]
CPUQuota=$CIRCLECI_CPU_QUOTA
TasksMax=$CIRCLECI_TASKS_MAX
MemorySwapMax=0
EOT

echo "circleci.slice: CPUQuota=$CIRCLECI_CPU_QUOTA TasksMax=$CIRCLECI_TASKS_MAX"

systemctl daemon-reload

# Pre-cache podman info for docker-agent
curl -o /tmp/info-stash --unix-socket /run/podman/podman.sock http://v1.41/info || true

%{ if custom_ca_cert != "" ~}
echo "--------------------------------------"
echo "   Installing Custom CA Certificate"
echo "--------------------------------------"
cat <<EOT > /usr/local/share/ca-certificates/circleci-custom-ca.crt
${custom_ca_cert}
EOT
update-ca-certificates
echo "Custom CA certificate installed successfully"
systemctl restart podman || true
curl -o /tmp/info-stash --unix-socket /run/podman/podman.sock http://v1.41/info || true
%{ endif ~}

configure_circleci
setup_liveness_check
install_nomad || (echo "=================\nFailed to install nomad\n==================\n" && exit 1)
configure_nomad

resume_apt_timers

else

install "linux-image-$(uname -r)"

echo "----------------------------------------"
echo "	Removing Docker If Already Installed  "
echo "----------------------------------------"
sudo apt-get -y purge docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras

echo "----------------------------------------"
echo "	Installing Docker  "
echo "----------------------------------------"
DOCKER_VERSION="5:28.5.2-1~debian.12~bookworm"
echo "Installing docker-ce $DOCKER_VERSION"
apt-get install -y docker-ce="$DOCKER_VERSION" docker-ce-cli="$DOCKER_VERSION" || (echo "=================\nFailed to install docker-ce\n==================\n" && exit 1)

enabled_docker_userns

%{ if custom_ca_cert != "" ~}
echo "--------------------------------------"
echo "   Installing Custom CA Certificate"
echo "--------------------------------------"
cat <<EOT > /usr/local/share/ca-certificates/circleci-custom-ca.crt
${custom_ca_cert}
EOT
update-ca-certificates
echo "Custom CA certificate installed successfully"
systemctl restart docker
%{ endif ~}

configure_circleci
setup_liveness_check
install_nomad || (echo "=================\nFailed to install nomad\n==================\n" && exit 1)
configure_nomad

create_ci_network
setup_docker_gc

echo "--------------------------------------"
echo "	Securing Docker network interfaces"
echo "--------------------------------------"
docker_chain="DOCKER-USER"
# Blocking meta-data endpoint access
/sbin/iptables --wait --insert $docker_chain 1 -i br+ --destination 169.254.169.254/32 -p tcp --dport 53 --jump RETURN # Allow DNS queries
/sbin/iptables --wait --insert $docker_chain 2 -i br+ --destination 169.254.169.254/32 -p udp --dport 53 --jump RETURN # Allow DNS queries
/sbin/iptables --wait --insert $docker_chain 3 -i docker+ --destination "169.254.0.0/16" --jump DROP
/sbin/iptables --wait --insert $docker_chain 4 -i br-+ --destination "169.254.0.0/16" --jump DROP

# Blocking internal cluster resources
%{ for cidr_block in blocked_cidrs ~}
/sbin/iptables --wait --insert $docker_chain 5 -i docker+ --destination "${cidr_block}" --jump DROP
/sbin/iptables --wait --insert $docker_chain 5 -i br+ --destination "${cidr_block}" --jump DROP
%{ endfor ~}

resume_apt_timers

fi
