output "vm_public_ip" {
  value       = azurerm_public_ip.public_ip.ip_address
  description = "Connect to your development machine using this IP"
}