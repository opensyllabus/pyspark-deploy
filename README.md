
# Spark deploy

This directory contains a Terraform project for deploying Spark clusters.

## Setup

1. Install [Terraform](https://www.terraform.io/) and [Poetry](https://python-poetry.org/).
1. Run `./setup.sh` to initialize the Terraform and Poetry projects.

Create a filed in this directory called `secrets.auto.tfvars` with the three required credentials:

```hlcl
aws_access_key_id     = "XXX"
aws_secret_access_key = "XXX"
wandb_api_key         = "XXX"
```

In the parent directory, create a directory called `cluster/` and add a file called `default.tfvars`. This file contains default variables that will be applied to all clusters. Generally it makes sense to define at least these four variables, which are required:

```hcl
ecr_server    = "XXX.dkr.ecr.us-east-1.amazonaws.com"
ecr_repo      = "XXX:latest"
aws_vpc_id    = "vpc-XXX"
aws_subnet_id = "subnet-XXX"
```

Then, custom cluster "profiles" can be defined as `.tfvars` files under `../cluster/profiles/`. For example, if a project needs a CPU cluster for ETL jobs and a GPU cluster for model inference, these could be defined with two profiles like -

`../cluster/profiles/cpu.tfvars`

```hcl
spot_worker_count = 30
executor_memory   = "360g"

# Spot workers come from an Auto Scaling group that draws on all of these
# pools. Keep them the same size, so that `executor_memory` fits every one.
spot_worker_instance_types = [
  "m5.24xlarge", "m5.metal", "m5a.24xlarge", "m6i.24xlarge",
  "m6a.24xlarge", "m7i.24xlarge", "m7i.metal-24xl", "m7a.24xlarge",
]
```

Changing the launch template (eg, the AMI, `root_vol_size`, or the cloud-init config) or `spot_worker_instance_types` only affects spot workers launched afterwards; running ones keep their old configuration. To roll them onto the new one, either `--drain` and re-apply (a new cluster's workers launch from the latest template), or apply once with `refresh_spot_workers = true` while no job is running, which replaces the workers in batches and so kills any executors on them.

If a spot worker is interrupted, the Auto Scaling group replaces it with a new instance (of whichever type has capacity), so anything on the old worker's disk is lost, including shuffle files, which fails the stage that needs them (`spark.stage.maxConsecutiveAttempts` is raised to 20 to ride out the churn). Set `spot_worker_on_demand_base` to keep that many of the workers on-demand, so that they can't be reclaimed. The AWS credentials in the tfvars are also used on the cluster's nodes to terminate it, so they need `autoscaling:UpdateAutoScalingGroup` as well as the EC2 permissions.

`../cluster/profiles/gpu.tfvars`

```hcl
on_demand_worker_count = 10
gpu_workers            = true
worker_instance_type   = "g4dn.2xlarge"
executor_memory        = "28g"
```

## Usage

Then, use `./cluster.sh <command>` to control the cluster.

### `./cluster.sh create <profile>`
 
Create a cluster. If a profile name is passed, the variables in the corresponding `.tfvars` file under `../cluster/profiles/` will be added as overrides to the Terraform configuration.

The `create` command will apply the Terraform configuration and then tail the outputs of the `/var/log/cloud-init-output.log` file on the master node, to give some visibility onto the state of the startup process. When cloud-init finishes, the command will exit.

### `./cluster.sh run [--profile <profile>] [--drain] <command>`

Create a cluster and run a command on it. The cluster is left up by default; pass `--drain` to terminate the workers when the command finishes (the master stays up). The command runs in the Spark container on the master node (with the cluster's Spark config), and its output is streamed to the terminal. For example -

```sh
./cluster.sh run --profile cpu "spark-submit s3a://bucket/job.py"
```

`run` exits with the command's exit code. The job runs detached on the master, so a dropped connection doesn't affect it; reconnect with `./cluster.sh attach [job]`. With `--drain`, the master terminates the workers when the job finishes, whether it succeeds or fails. Change your mind while it runs with `./cluster.sh policy keep|drain`. The master stays up until you run `./cluster.sh destroy` (see below) or it has been idle for `idle_shutdown_minutes` (default 120), after which the whole cluster is terminated. If the job never starts (eg, `terraform apply` fails), `--drain` destroys everything.

All output (Terraform, the cloud-init log, and the command) is also saved to `logs/<timestamp>-<profile>.log` in this directory, so it's available for debugging after the cluster is gone. Executor logs, which live on the workers, are not captured.

### `./cluster.sh update`

Pull the latest Docker image on every node of a running cluster and restart the Spark containers, without recreating the cluster. The master is updated first, and waited on, with its output streamed. The update is then started in the background on each worker, and the command polls the workers every 10 seconds, reporting each as it finishes, until all are done. The SSH sessions don't stay open during the image pull. Running jobs are killed.

On each node, the cached image is removed and the Spark container is restarted via the per-boot script, so `docker run` pulls the current image. A worker's output and exit status are kept in `/tmp/spark-update.log` and `/tmp/spark-update.status` on that worker. The exit code is non-zero if the update fails on any node, or a worker can't be reached (eg, a spot worker that was reclaimed). Nodes that are no longer running (eg, workers terminated by `run --drain`) are skipped.

### `./cluster.sh attach [job]`

Reattach to a job started by `run`, streaming its output from the beginning until it finishes. Defaults to the latest job. Exits with the job's exit code. Ctrl-C detaches without affecting the job.

### `./cluster.sh policy [keep|drain]`

Show or change what happens to the workers when the running job finishes: `keep` leaves them up, `drain` terminates them (the master stays up). It can be changed any number of times while the job runs, but has no effect once the job is done.

### `./cluster.sh scale [<profile>] [--yes]`

Resize the workers of the running cluster to match a profile, without touching the master or a running job. Edit the profile's `on_demand_worker_count` or `spot_worker_count` (or pass a differently-sized copy of it), then run `scale` with the profile name. Spark hands new workers to the running job, so scaling up speeds it up.

The change is planned first, and only applied if it just adds or removes workers (with confirmation, unless `--yes`). If the plan would change anything else, such as the master, nothing is applied. Scaling down terminates workers, which kills the executors on them; their tasks are rerun elsewhere. Spot workers come and go with the Auto Scaling group, so scaling them down doesn't choose which ones are removed.

### `./cluster.sh destroy`
 
Destroy the cluster. This deletes the spot workers' Auto Scaling group (so they aren't relaunched) and tells AWS to terminate the instances, but doesn't wait for them to finish terminating (which `terraform destroy` would), so a new cluster can be created right away. The security group and master network interface can't be deleted until the instances are gone, so they're left behind (they're free, and tagged `Project=pyspark-deploy`) and the Terraform state is moved to `terraform.tfstate.destroyed`.

### `./cluster.sh clean [--region <region>]`

Delete the leftover security groups and network interfaces from destroyed clusters. Anything still in use is skipped, so it's safe to run any time.

### `./cluster.sh login [worker]`
 
SSH into the master node, or into a worker by index (see `list`).

### `./cluster.sh list`

Print the workers and their indices.

### `./cluster.sh stats [--samples 5] [--interval 2]`

Sample usage on every running worker (including master) and print the averages: CPU utilization, 1-minute load against core count and memory in use, plus each GPU's utilization, memory and power draw on workers that have one. Use it to tell what a running job is bound by: a GPU well under 100% utilization or far below its power limit is starving.

### `./cluster.sh admin`
 
Open the Spark web UI in a browser.

### `./cluster.sh cat-cloudinit-log`
 
Download the `cloud-init-output.log` file from the master node. Useful for debugging cluster startup problems.

## Idle shutdown

The master terminates the whole cluster, itself included, once it has been continuously idle for `idle_shutdown_minutes` (default 120; 0 disables it). The cluster counts as idle only if no job is running, no Spark application is active, and nobody is logged in to the master. Anything unexpected, such as the Spark master not answering, counts as active, and any activity restarts the clock. Set it in a profile or in `default.tfvars`:

```hcl
idle_shutdown_minutes = 240
```

This is set up when the master is created, so it only applies to new clusters.
