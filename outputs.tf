output "connect_via_windows_rdp" {
  value       = azurerm_public_ip.public_ip.ip_address
  description = "Target Public IP Address for Remote Desktop Connection"
}