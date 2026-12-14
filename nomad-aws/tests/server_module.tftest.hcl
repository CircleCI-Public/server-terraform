mock_provider "aws" {
  mock_data "aws_ami" {
    defaults = {
      id               = "ami-12345678"
      root_device_name = "/dev/xvda"
    }
  }
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

variables {
  aws_region             = "us-east-1"
  vpc_id                 = "vpc-12345678"
  basename               = "test"
  nomad_server_hostname  = "example.com"
  random_string_suffix   = "abcd"
  server_nlb_arn         = "arn:aws:elasticloadbalancing:us-east-1:123456789012:loadbalancer/net/nomad-nlb/1234567890123456"
  apt_helpers            = ""
  apt_retry_max_attempts = 3
}

run "test_server_script_reads_os_release" {
  command = plan
  module {
    source = "./modules/nomad-server-aws"
  }

  assert {
    condition     = strcontains(data.cloudinit_config.nomad_server_user_data.part[0].content, "https://apt.releases.hashicorp.com $(. /etc/os-release && echo \"$VERSION_CODENAME\") main")
    error_message = "The server script should read the apt codename from /etc/os-release"
  }

  assert {
    condition     = !strcontains(data.cloudinit_config.nomad_server_user_data.part[0].content, "lsb_release")
    error_message = "The server script should not use lsb_release"
  }
}

run "test_rejects_non_debian_server_ami" {
  command = plan
  module {
    source = "./modules/nomad-server-aws"
  }

  override_data {
    target = data.aws_ami.ubuntu_focal
    values = {
      id               = "ami-87654321"
      root_device_name = "/dev/sda1"
    }
  }

  expect_failures = [aws_launch_template.nomad-servers]
}
