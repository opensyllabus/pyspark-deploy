provider "aws" {
  region = var.aws_region
}

resource "aws_security_group" "spark" {

  description = "Standalone Spark cluster"
  vpc_id      = var.aws_vpc_id

  tags = {
    Project = "pyspark-deploy"
  }

  ingress {
    from_port   = 22
    to_port     = 22
    cidr_blocks = ["0.0.0.0/0"]
    protocol    = "tcp"
  }

  ingress {
    from_port   = 80
    to_port     = 80
    cidr_blocks = ["0.0.0.0/0"]
    protocol    = "tcp"
  }

  egress {
    from_port   = 80
    to_port     = 80
    cidr_blocks = ["0.0.0.0/0"]
    protocol    = "tcp"
  }

  ingress {
    from_port   = 443
    to_port     = 443
    cidr_blocks = ["0.0.0.0/0"]
    protocol    = "tcp"
  }

  egress {
    from_port   = 443
    to_port     = 443
    cidr_blocks = ["0.0.0.0/0"]
    protocol    = "tcp"
  }

  # All ports open intra-group, for Spark random assignment.
  ingress {
    from_port = 0
    to_port   = 65535
    self      = true
    protocol  = "tcp"
  }

  egress {
    from_port = 0
    to_port   = 65535
    self      = true
    protocol  = "tcp"
  }

  # Spark UI
  ingress {
    from_port   = 8080
    to_port     = 8081
    cidr_blocks = ["0.0.0.0/0"]
    protocol    = "tcp"
  }

  # Spark UI "Application detail"
  ingress {
    from_port   = 4040
    to_port     = 4040
    cidr_blocks = ["0.0.0.0/0"]
    protocol    = "tcp"
  }
}

resource "aws_key_pair" "spark" {
  public_key = file(var.public_key_path)
}

# TODO: Provision the subnet directly?
resource "aws_network_interface" "master" {
  subnet_id       = var.aws_subnet_id
  security_groups = [aws_security_group.spark.id]

  tags = {
    Project = "pyspark-deploy"
  }
}

locals {
  # Known up front (not from the ASG resource, which depends on the user data)
  # so that the nodes can scale the group down.
  spot_asg_name = "pyspark-deploy-workers-${aws_security_group.spark.id}"
}

locals {
  user_data_vars = {
    ecr_server             = var.ecr_server
    ecr_repo               = var.ecr_repo
    aws_access_key_id      = var.aws_access_key_id
    aws_secret_access_key  = var.aws_secret_access_key
    wandb_api_key          = var.wandb_api_key
    driver_memory          = var.driver_memory
    executor_memory        = var.executor_memory
    gpu_workers            = var.gpu_workers
    max_driver_result_size = var.max_driver_result_size
    data_dir               = var.data_dir
    spark_packages         = var.spark_packages
    master_private_ip      = aws_network_interface.master.private_ip
    aws_region             = var.aws_region
    security_group_id      = aws_security_group.spark.id
    idle_shutdown_minutes  = var.idle_shutdown_minutes
    spot_asg_name          = var.spot_worker_count > 0 ? local.spot_asg_name : ""
  }
}

locals {
  master_user_data = templatefile(
    "cloud-config.yaml",
    merge(local.user_data_vars, {
      master = true
    })
  )
  worker_user_data = templatefile(
    "cloud-config.yaml",
    merge(local.user_data_vars, {
      master = false
    })
  )
}

# Changing the instance type in place stops the instance first, which can hang
# in "stopping" for the full 10m timeout. Replace it instead: terminating is
# much faster than a graceful stop.
resource "terraform_data" "master_instance_type" {
  input = var.master_instance_type
}

resource "aws_instance" "master" {
  ami           = var.aws_ami
  instance_type = var.master_instance_type
  key_name      = aws_key_pair.spark.key_name
  user_data     = local.master_user_data

  lifecycle {
    replace_triggered_by = [terraform_data.master_instance_type]
  }

  network_interface {
    network_interface_id = aws_network_interface.master.id
    device_index         = 0
  }

  root_block_device {
    volume_size = var.root_vol_size
  }

  tags = {
    Name = "spark-master"
  }
}

resource "aws_instance" "workers" {
  ami                         = var.aws_ami
  instance_type               = var.worker_instance_type
  subnet_id                   = var.aws_subnet_id
  vpc_security_group_ids      = [aws_security_group.spark.id]
  key_name                    = aws_key_pair.spark.key_name
  associate_public_ip_address = true
  count                       = var.on_demand_worker_count
  user_data                   = local.worker_user_data

  root_block_device {
    volume_size = var.root_vol_size
  }

  tags = {
    Name    = "spark-worker"
    Project = "pyspark-deploy"
  }
}

# Spot workers are an Auto Scaling group rather than aws_instance resources,
# so that they can draw on several instance types' spot pools at once: a
# single type often can't be filled at this size. An interrupted worker is
# replaced by a new instance (of whichever type has capacity), which boots
# through cloud-config.yaml and rejoins the master. Scale the group to 0
# before terminating the instances, or it relaunches them: see
# `cluster-terminate` and `fast_destroy`.
data "aws_ami" "worker" {
  include_deprecated = true

  filter {
    name   = "image-id"
    values = [var.aws_ami]
  }
}

locals {
  spot_worker_types = (
    length(var.spot_worker_instance_types) > 0
    ? var.spot_worker_instance_types
    : [var.worker_instance_type]
  )
}

resource "aws_launch_template" "spot_workers" {
  count       = var.spot_worker_count > 0 ? 1 : 0
  name_prefix = "pyspark-deploy-workers-"
  image_id    = var.aws_ami
  key_name    = aws_key_pair.spark.key_name
  user_data   = base64encode(local.worker_user_data)

  block_device_mappings {
    device_name = data.aws_ami.worker.root_device_name

    ebs {
      volume_size = var.root_vol_size
    }
  }

  network_interfaces {
    associate_public_ip_address = true
    security_groups             = [aws_security_group.spark.id]
  }

  tag_specifications {
    resource_type = "instance"

    tags = {
      Name    = "spark-spot-worker"
      Project = "pyspark-deploy"
    }
  }
}

resource "aws_autoscaling_group" "spot_workers" {
  count               = var.spot_worker_count > 0 ? 1 : 0
  name                = local.spot_asg_name
  vpc_zone_identifier = [var.aws_subnet_id]
  min_size            = 0
  max_size            = var.spot_worker_count
  desired_capacity    = var.spot_worker_count

  # Don't make `apply` wait for spot capacity that may take a while to show up.
  wait_for_capacity_timeout = "0"

  # Changing the launch template (or the instance types) only affects workers
  # launched from then on. To also replace the running ones, set
  # `refresh_spot_workers`; it is off by default because the replacement
  # terminates workers, which kills the executors running on them.
  dynamic "instance_refresh" {
    for_each = var.refresh_spot_workers ? [1] : []

    content {
      strategy = "Rolling"

      preferences {
        min_healthy_percentage = 50
      }
    }
  }

  mixed_instances_policy {
    instances_distribution {
      on_demand_base_capacity                  = var.spot_worker_on_demand_base
      on_demand_percentage_above_base_capacity = 0
      spot_allocation_strategy                 = "price-capacity-optimized"
    }

    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.spot_workers[0].id
        version            = aws_launch_template.spot_workers[0].latest_version
      }

      dynamic "override" {
        for_each = local.spot_worker_types

        content {
          instance_type = override.value
        }
      }
    }
  }
}

data "aws_instance" "master" {
  instance_id = aws_instance.master.id
}

# XXX: Pull from the "data" source, which will read the (possibly new) DNS
# after the plan is applied.
output "master_dns" {
  value = data.aws_instance.master.public_dns
}