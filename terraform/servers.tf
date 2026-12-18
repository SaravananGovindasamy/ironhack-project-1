# The three servers. Tag Name them web-server, worker-server and data-server so the whole class talks about the same machines.

resource "aws_instance" "web-server" {
  ami           = var.ubuntu_ami
  instance_type = var.web_instance_type
  subnet_id     = aws_subnet.public.id
  key_name      = aws_key_pair.votingapp.key_name
  security_groups = [aws_security_group.web_sg.id]
  associate_public_ip_address = true
  region       = var.region
  metadata_options {
    http_tokens = "required"
  }
  tags = {
    Name = "web-server"
    student = local.student
  }
}

resource "aws_instance" "worker-server" {
  ami           = var.ubuntu_ami
  instance_type = var.worker_instance_type
  subnet_id     = aws_subnet.private.id
  key_name      = aws_key_pair.votingapp.key_name
  security_groups = [aws_security_group.worker_sg.id]
  region       = var.region
  metadata_options {
    http_tokens = "required"
  }
  tags = {
    Name = "worker-server"
    student = local.student
  }
}

resource "aws_instance" "data-server" {
  ami           = var.ubuntu_ami
  instance_type = var.data_instance_type
  subnet_id     = aws_subnet.private.id
  key_name      = aws_key_pair.votingapp.key_name
  security_groups = [aws_security_group.data_sg.id]
  region       = var.region
  metadata_options {
    http_tokens = "required"
  }
  tags = {
    Name = "data-server"
    student = local.student
  }
}