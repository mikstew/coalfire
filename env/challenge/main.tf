locals {
    account_number      = "649952650143"
    app_tags            = {
        Name = "app-1"
    }
    subnet_cidrs        = {
        "Application" = "10.1.0.0/24"
        "Management"  = "10.1.1.0/24"
        "Backend"     = "10.1.2.0/24"
    }
}

data "aws_caller_identity" "current" {}

module "account-setup" {
    source = "git::https://github.com/Coalfire-CF/terraform-aws-account-setup?ref=v0.2.4"

    aws_region               = var.aws_region
    default_aws_region       = var.aws_region
    account_number           = local.account_number
    resource_prefix          = var.resource_prefix
    config_cross_account_ids = []
}

data "aws_availability_zones" "available" {}

module "vpc" {
    source = "git::https://github.com/Coalfire-CF/terraform-aws-vpc-nfw.git?ref=v3.3.0"

    vpc_name = "primary"
    cidr     = "10.1.0.0/16"
    azs      = slice(data.aws_availability_zones.available.names, 0, 2)

    flow_log_destination_type = "cloud-watch-logs"

    subnets = [
        {
            tag               = "Application"
            cidr              = local.subnet_cidrs["Application"]
            type              = "private"
            availability_zone = data.aws_availability_zones.available.names[1]
        },
        {
            tag               = "Management"
            cidr              = local.subnet_cidrs["Management"]
            type              = "public"
            availability_zone = data.aws_availability_zones.available.names[0]
        },
        {
            tag               = "Backend"
            cidr              = local.subnet_cidrs["Backend"]
            type              = "private"
            availability_zone = data.aws_availability_zones.available.names[1]
        }
    ]

    single_nat_gateway     = false
    enable_nat_gateway     = true
    one_nat_gateway_per_az = true
    enable_vpn_gateway     = false
    enable_dns_hostnames   = true
}

data "aws_ami" "linux_ami" {
    most_recent = true
    owners      = ["amazon"]
    filter {
        name   = "name"
        values = ["amzn2-ami-hvm-*-x86_64-gp2"] # Amazon Linux 2 AMI
    }

    filter {
        name   = "virtualization-type"
        values = ["hvm"]
    }
}

data "aws_subnets" "management_subnet" {
    filter {
        name   = "vpc-id"
        values = [module.vpc.vpc_id]
    }
    filter {
        name   = "cidr-block"
        values = ["10.1.1.0/24"]
    }
}

module "app_1_sg" {
    source = "git::https://github.com/Coalfire-CF/terraform-aws-securitygroup?ref=v1.1.6"

    name           = "app-1-sg"
    tags           = local.app_tags
    vpc_id         = module.vpc.vpc_id
    sg_name_prefix = "app-1"

    ingress_rules = {
        "allow_https" = {
            ip_protocol                  = "tcp"
            from_port                    = "443"
            to_port                      = "443"
            referenced_security_group_id = module.app_1_alb.security_group_id
        }
        "allow_ssh" = {
            ip_protocol = "tcp"
            from_port   = "22"
            to_port     = "22"
            cidr_ipv4   = local.subnet_cidrs["Management"]
        }
    }

    egress_rules = {
        "allow_all_egress" = {
            ip_protocol = "-1"
            cidr_ipv4   = "0.0.0.0/0"
            description = "Allow all egress"
        }
    }
}

data "aws_subnets" "application_subnet" {
    filter {
        name   = "vpc-id"
        values = [module.vpc.vpc_id]
    }
    filter {
        name   = "cidr-block"
        values = ["10.1.0.0/24"]
    }
}

module "app_1_asg" {
    source  = "terraform-aws-modules/autoscaling/aws"
    version = "~> 9.2.0"

    name = "app-1"

    min_size                  = 2
    max_size                  = 6
    desired_capacity          = 2
    wait_for_capacity_timeout = 0
    health_check_type         = "EC2"
    vpc_zone_identifier       = data.aws_subnets.application_subnet.ids

    traffic_source_attachments = {
        app-1-alb = {
            traffic_source_identifier = module.app_1_alb.target_groups["app_1_asg"].arn
            traffic_source_type       = "elbv2"
        }
    }

    security_groups = [module.app_1_sg.id]

    # Launch template configuration
    image_id      = data.aws_ami.linux_ami.id
    instance_type = "t2.micro"
    key_name      = aws_key_pair.management_key_pair.key_name

    user_data = base64encode(file("${path.module}/install_apache.sh"))
}

module "acm" {
  source  = "terraform-aws-modules/acm/aws"
  version = "~> 6.3.0"

  domain_name  = "my-domain.com"
  # Assuming this new app would be part of an existing domain
  # that is managed elsewhere in the infra stack.
  zone_id      = "Z1234ABCD"

  validation_method = "DNS"

  subject_alternative_names = [
    "*.my-domain.com"
  ]

  wait_for_validation = true

  tags = {
    Name = "my-domain.com"
  }
}


module "app_1_alb" {
    source  = "terraform-aws-modules/alb/aws"
    version = "~> 10.5.0"

    name    = "app-1-alb"
    vpc_id  = module.vpc.vpc_id
    subnets = data.aws_subnets.management_subnet.ids

    # Security Group
    security_group_ingress_rules = {
        all_http = {
            from_port   = 80
            to_port     = 80
            ip_protocol = "tcp"
            description = "HTTP web traffic"
            cidr_ipv4   = "0.0.0.0/0"
        }
        all_https = {
            from_port   = 443
            to_port     = 443
            ip_protocol = "tcp"
            description = "HTTPS web traffic"
            cidr_ipv4   = "0.0.0.0/0"
        }
    }
    security_group_egress_rules = {
        all = {
        ip_protocol = "-1"
        cidr_ipv4   = module.vpc.vpc_cidr_block
        }
    }

    listeners = {
        ex-http-https-redirect = {
            port     = 80
            protocol = "HTTP"
            redirect = {
                port        = "443"
                protocol    = "HTTPS"
                status_code = "HTTP_301"
            }
        }
        ex-https = {
            port            = 443
            protocol        = "HTTPS"
            certificate_arn = module.acm.acm_certificate_arn

            forward = {
                target_group_key = "app_1_asg"
            }
        }
    }

    target_groups = {
        app_1_asg = {
            name_prefix = "app-1"
            protocol    = "HTTPS"
            port        = 443
            target_type = "instance"

            # Attachment happens in asg module
            create_attachment = false
        }
    }

    tags = local.app_tags
}

resource "tls_private_key" "ssh" {
  algorithm = "ED25519"
}

resource "local_sensitive_file" "ssh_private_key_pem" {
  filename        = "./.generated/coalfire-challenge.pem"
  content         = tls_private_key.ssh.private_key_openssh
  file_permission = "0600"
}

resource "aws_key_pair" "management_key_pair" {
  key_name   = "coalfire-challenge"
  public_key = tls_private_key.ssh.public_key_openssh
}

module "management_instance" {
    source = "git::https://github.com/Coalfire-CF/terraform-aws-ec2?ref=v2.2.6"

    name            = "management"
    resource_prefix = var.resource_prefix

    ami               = data.aws_ami.linux_ami.id
    ec2_instance_type = "t2.micro"
    instance_count    = 1
    ebs_optimized     = false

    vpc_id = module.vpc.vpc_id
    subnet_ids = data.aws_subnets.management_subnet.ids

    root_volume_size = "10"

    ec2_key_pair    = aws_key_pair.management_key_pair.key_name
    ebs_kms_key_arn = ""

    # Security Group Rules
    ingress_rules = {
        "ssh" = {
            ip_protocol = "tcp"
            from_port   = "22"
            to_port     = "22"
            cidr_ipv4   = "73.193.27.138/32"
            description = "Allow SSH from 73.193.27.138"
        }
    }

    egress_rules = {
        "allow_all_egress" = {
            ip_protocol = "-1"
            from_port   = "0"
            to_port     = "0"
            cidr_ipv4   = "0.0.0.0/0"
            description = "Allow all egress"
        }
    }

    # Tagging
    global_tags = {}
}
