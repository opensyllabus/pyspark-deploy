
variable "ecr_server" {
  type = string
}

variable "ecr_repo" {
  type = string
}

# AWS

variable "aws_region" {
  default = "us-east-1"
}

variable "aws_vpc_id" {
  type = string
}

variable "aws_subnet_id" {
  type = string
}

# Deep Learning Base OSS Nvidia Driver GPU AMI (Ubuntu 22.04) 20261204.
variable "aws_ami" {
  default = "ami-00aaf3176b93e9f42"
}

variable "public_key_path" {
  default = "~/.ssh/spark.pub"
}

# Instances

variable "root_vol_size" {
  default = 100
}

variable "master_instance_type" {
  default = "c5.xlarge"
}

# TODO: Possible to automatically use, eg, 0.8 * instance ram?
variable "driver_memory" {
  default = "4g"
}

variable "worker_instance_type" {
  default = "c5.xlarge"
}

# Instance types the spot workers may use, all of which should have the same
# vCPU and memory (so that `executor_memory` fits every one). The spot
# workers are launched by an Auto Scaling group that picks from these pools
# by capacity and price. Defaults to just `worker_instance_type`.
variable "spot_worker_instance_types" {
  type    = list(string)
  default = []
}

# Replace the running spot workers (in rolling batches) when the launch
# template or instance types change, rather than only the workers launched
# afterwards. Terminates workers, so only set it when no job is running.
variable "refresh_spot_workers" {
  type    = bool
  default = false
}

variable "executor_memory" {
  default = "4g"
}

variable "spot_worker_count" {
  default = 0
}

# How many of the Auto Scaling group's workers are on-demand rather than spot.
# These can't be reclaimed, so they keep the shuffle data on their disks for the
# whole job. Must not exceed `spot_worker_count`.
variable "spot_worker_on_demand_base" {
  default = 0
}

variable "on_demand_worker_count" {
  default = 0
}

variable "gpu_workers" {
  default = false
}

# Config

variable "data_dir" {
  default = "/data"
}

variable "max_driver_result_size" {
  default = "10g"
}

# AWS / S3 packages for Spark 3.3.
variable "spark_packages" {
  default = [
    "org.apache.spark:spark-hadoop-cloud_2.13:3.3.2"
  ]
}

# Terminate the whole cluster once the master has been idle (no running job,
# no active Spark app, nobody logged in) for this many minutes. 0 disables it.
variable "idle_shutdown_minutes" {
  default = 120
}

# Secrets
# TODO: Use a single env_vars list / dict variable?

variable "aws_access_key_id" {
  type      = string
  sensitive = true
}

variable "aws_secret_access_key" {
  type      = string
  sensitive = true
}

variable "wandb_api_key" {
  type      = string
  sensitive = true
}