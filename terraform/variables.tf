# DONE FOR YOU: the region. verify-teardown.sh reads it from here, so set it only here.
# Add your own variables below (for example, the address that may SSH in).
variable "region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
  default     = "10.15.0.0/16"
}

variable "public_subnet_cidr" {
  description = "CIDR block for the public subnet"
  type        = string
  default     = "10.15.10.0/24"
}

variable "private_subnet_cidr" {
  description = "CIDR block for the private subnet"
  type        = string
  default     = "10.15.20.0/24"
}

variable "my_ip_cidr" {
  description = "Your public IP as a /32 CIDR block"
  type        = string
  default     = "178.25.3.125/32"
}

variable "ubuntu_ami" {
  description = "AMI ID for the Ubuntu server"
  type        = string
  default     = "ami-0bea84de378110048" # Ubuntu Server 26.04 LTS (HVM),EBS General Purpose (SSD) Volume Type.
}

variable "web_instance_type" {
  description = "Instance type for the web server"
  type        = string
  default     = "t3.micro"
}

variable "worker_instance_type" {
  description = "Instance type for the worker server"
  type        = string
  default     = "t3.micro"
}

variable "data_instance_type" {
  description = "Instance type for the data server"
  type        = string
  default     = "t3.micro"
}