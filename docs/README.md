# Voting App – Infrastructure and Deployment

This repository contains the Terraform infrastructure and deployment automation for running the Voting App on AWS EC2 instances.

The infrastructure is provisioned using Terraform, while `deploy.sh` automates server configuration, application deployment, systemd service setup, and verification.

## Architecture

![docs/architecture.png](architecture.png)

### Network and security

- **Internet Gateway (IGW):** Attached to the VPC to provide internet connectivity to resources in the public subnet.
- **Public subnet:** Contains the Web Server and NAT Gateway. The Web Server has a public IP address and acts as the SSH jump host for accessing private instances.
- **Private subnet:** Contains the Data Server and Worker Server. Neither instance has a public IP address.
- **Public route table:** Associated with the public subnet and routes internet-bound traffic (`0.0.0.0/0`) through the Internet Gateway.
- **Private route table:** Associated with the private subnet and routes internet-bound traffic (`0.0.0.0/0`) through the NAT Gateway. This allows the private instances to initiate outbound internet connections, for example, to download packages and dependencies, without being directly accessible from the internet.
- **NAT Gateway:** Deployed in the public subnet with an Elastic IP address. It allows private instances to initiate outbound internet connections, such as downloading packages and dependencies, without exposing them directly to the internet.
- **Security groups:** Each EC2 instance has its own security group. Inbound rules restrict access to the required ports and trusted sources.

#### Inbound security group rules

| Security group | Port / Protocol | Allowed source | Purpose |
|---|---|---|---|
| `web_sg` | TCP 80 | `0.0.0.0/0` | Vote application |
| `web_sg` | TCP 8080 | `0.0.0.0/0` | Result application |
| `web_sg` | TCP 22 | Configured public IP (`my_ip_cidr`) | SSH administration |
| `worker_sg` | TCP 22 | `web_sg` | SSH through the Web Server |
| `data_sg` | TCP 6379 | `web_sg`, `worker_sg` | Redis access |
| `data_sg` | TCP 5432 | `web_sg`, `worker_sg` | PostgreSQL access |
| `data_sg` | TCP 22 | `web_sg` | SSH through the Web Server |

All three security groups allow outbound traffic.

### Application data flow

1. The Vote application on the Web Server receives votes and pushes them into Redis on the Data Server.
2. The Worker service on the Worker Server consumes votes from Redis and stores them in PostgreSQL on the Data Server.
3. The Result application on the Web Server queries PostgreSQL to retrieve aggregated voting results.

## Terraform Infrastructure

The `terraform/` directory provisions the AWS infrastructure, including:

- VPC, public and private subnets.
- Internet Gateway, NAT Gateway, and route tables.
- Security groups for the three EC2 instances.
- Web, Worker, and Data EC2 instances.
- An ED25519 SSH key pair generated through the Terraform TLS provider.
- Terraform outputs for public and private instance IP addresses.

The infrastructure uses the `us-east-1` AWS region and a default VPC CIDR of `10.15.0.0/16`.

### Compute and operating system selection

All three instances use the same Ubuntu Server 26.04 LTS AMI and `t3.micro` instance type.

A common Ubuntu AMI provides a consistent operating environment and simplifies package installation, deployment automation, and maintenance.

The `t3.micro` instance type was selected to keep infrastructure costs low while providing a suitable starting point for the project's demonstration workloads. Its burstable CPU performance supports workloads with generally low CPU utilisation and occasional increases in demand.

Each instance type is defined independently in Terraform variables, allowing individual servers to be scaled when necessary.

The generated ED25519 private SSH key is saved as `votingapp.pem` in the project root with restricted file permissions.

## Systemd Services

The `systemd/` directory contains the service unit files used to manage the applications on their respective EC2 instances.

| Service | Runtime | Server |
|---|---|---|
| `vote.service` | Flask with Gunicorn | Web |
| `result.service` | Node.js | Web |
| `worker.service` | .NET 10 | Worker |

Each service runs under its own dedicated Linux user rather than root. The services are configured to start during system boot and restart when they fail.

## Deployment Automation

`deploy.sh` automates the configuration and deployment process after the infrastructure has been provisioned. It is designed to be **idempotent**: it can be executed repeatedly without unnecessarily recreating resources or breaking an existing deployment. It checks the current configuration and only applies changes or restarts services when required. Existing configurations are backed up before modification.

The script performs the following stages:

### 1. Prerequisite checks and SSH configuration

- Checks the SSH private key and `.known_hosts` file.
- Loads the database password from the local `.env` file.
- Retrieves the EC2 instance IP addresses from Terraform outputs.
- Dynamically generates an SSH configuration using the retrieved addresses.
- Configures SSH access to the private instances through the web server.
- Verifies SSH connectivity to all three instances.

### 2. Data server configuration

- Installs Redis and PostgreSQL.
- Configures Redis to accept connections from the application servers.
- Configures PostgreSQL listening addresses and client authentication.
- Creates the application database role and database.
- Applies the required database permissions.
- Verifies the database and Redis services.

### 3. Worker server configuration

- Installs the .NET 10 runtime.
- Creates the dedicated worker service account.
- Publishes the .NET application locally and transfers the published files to the worker instance.
- Configures the worker environment variables.
- Installs and configures `worker.service`.
- Enables and starts the worker service.
- Verifies the service and its connectivity to Redis and PostgreSQL.

### 4. Web server configuration

- Installs Python and the required development packages.
- Installs Node.js 26.
- Creates dedicated service accounts and application directories.
- Transfers the Vote and Result application files.
- Creates the Python virtual environment and installs Python dependencies.
- Installs Node.js production dependencies.
- Configures environment variables for both applications.
- Installs and configures `vote.service` and `result.service`.
- Enables and starts the services.

### 5. Final verification

The script checks that the Vote and Result applications respond successfully over HTTP and that their systemd services are active.

## Prerequisites

Before deployment, ensure the following are available:

- Linux environment: The deployment scripts are Bash shell scripts developed and tested on Ubuntu. Run them in an Ubuntu environment using WSL on Windows or OrbStack on macOS.
- Git, to fork and clone the repository.
- AWS CLI configured with appropriate AWS permissions.
- Terraform installed.
- SSH client.
- Python, Node.js, and .NET 10 SDK available locally for the deployment process.
- A `.env` file in the project root containing the database password:

  ```env
  DB_PASSWORD=your_password
  ```
- An existing `.known_hosts` file.
- The application source code and required dependency files.

The deployment script expects to be executed from the repository root.

## Deployment

### 0. Fork and clone from Github

Fork the repository on GitHub:

[https://github.com/SaravananGovindasamy/ironhack-project-1](https://github.com/SaravananGovindasamy/ironhack-project-1)

Clone your fork:

```bash
git clone 'https://github.com/<github_username>/ironhack-project-1'
cd ironhack-project-1
```

### 1. Initialize Terraform

```bash
cd terraform
terraform init
```

### 2. Provision the infrastructure

```bash
terraform plan
terraform apply
```

Terraform creates the AWS resources, generates the SSH key pair, and exposes the instance IP addresses through its outputs.

### 3. Configure and deploy the applications

Return to the project root:

```bash
cd ..
```

Ensure `.env` and `.known_hosts` are present, then execute:

```bash
./deploy.sh
```

The script retrieves the current infrastructure addresses directly from Terraform, so the IP addresses do not need to be manually configured.

## Configuration and Security

- The SSH private key (`votingapp.pem`), `.env`, `.known_hosts`, and Terraform state files should not be committed to version control.
- Database credentials are loaded from `.env` and transferred to the relevant instances through temporary environment files with restricted permissions.
- EC2 instances require IMDSv2.

## Cleanup

To remove the provisioned AWS infrastructure:

```bash
cd terraform
terraform destroy
```

After confirming the destruction, return to the project root and run the teardown verification script:

```bash
cd ..
./verify-teardown.sh
```

This verifies the teardown of the infrastructure after Terraform destruction.