# Outputs: whatever you need to reach and use your servers (the public address, the private addresses, the two URLs...).
 
output "web_server_public_ip" {
  value = aws_instance.web-server.public_ip
}

output "worker_server_private_ip" {
  value = aws_instance.worker-server.private_ip
}

output "data_server_private_ip" {
  value = aws_instance.data-server.private_ip
}