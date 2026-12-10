locals {
  virtual_network_name     = "${var.name_prefix}-avd-vnet"
  host_pool_name           = "${var.name_prefix}-pooled"
  workspace_name           = "${var.name_prefix}-workspace"
  app_group_name           = "${var.name_prefix}-desktop"
  avd_package_storage_name = "avd${replace(var.name_prefix, "-", "")}${substr(sha256(data.azurerm_resource_group.avd.id), 0, 8)}"
  avd_agent_packages = {
    bootloader = {
      file_name = "RDAgentBootLoader.msi"
      path      = "${path.module}/.avd-packages/RDAgentBootLoader.msi"
    }
    agent = {
      file_name = "RDAgent.msi"
      path      = "${path.module}/.avd-packages/RDAgent.msi"
    }
  }
  session_host_keys     = [for index in range(var.session_host_count) : format("sh%02d", index + 1)]
  schedule_start_minute = tonumber(substr(var.schedule_start_time, 0, 2)) * 60 + tonumber(substr(var.schedule_start_time, 3, 2))
  schedule_end_minute   = tonumber(substr(var.schedule_end_time, 0, 2)) * 60 + tonumber(substr(var.schedule_end_time, 3, 2))
  ramp_up_start_time    = formatdate("hh:mm", timeadd("2000-01-01T${var.schedule_start_time}:00Z", "-${var.schedule_warmup_minutes}m"))
  off_peak_start_time   = formatdate("hh:mm", timeadd("2000-01-01T${var.schedule_end_time}:00Z", "1m"))
  outbound_service_tag_rules = merge(var.additional_outbound_service_tag_rules, {
    avd_https = {
      service_tag       = "WindowsVirtualDesktop"
      protocol          = "Tcp"
      destination_ports = ["443"]
    }
    avd_shortpath_udp = {
      service_tag       = "WindowsVirtualDesktop"
      protocol          = "Udp"
      destination_ports = ["3478"]
    }
    entra_sign_in = {
      service_tag       = "AzureActiveDirectory"
      protocol          = "Tcp"
      destination_ports = ["443"]
    }
    marketplace_catalog = {
      service_tag       = "AzureFrontDoor.Frontend"
      protocol          = "Tcp"
      destination_ports = ["443"]
    }
    certificate_status = {
      service_tag       = "AzureFrontDoor.FirstParty"
      protocol          = "Tcp"
      destination_ports = ["80"]
    }
    avd_monitoring = {
      service_tag       = "AzureMonitor"
      protocol          = "Tcp"
      destination_ports = ["443"]
    }
    avd_storage = {
      service_tag       = "Storage.${replace(var.location, " ", "")}"
      protocol          = "Tcp"
      destination_ports = ["443"]
    }
    windows_activation = {
      service_tag       = "Internet"
      protocol          = "Tcp"
      destination_ports = ["1688"]
    }
    }, var.allow_azure_cloud_https_for_bootstrap ? {
    avd_agent_bootstrap = {
      service_tag       = "AzureCloud"
      protocol          = "Tcp"
      destination_ports = ["443"]
    }
  } : {})
}

data "azurerm_resource_group" "avd" {
  name = var.resource_group_name
}

data "azurerm_client_config" "current" {}

resource "azurerm_virtual_network" "avd" {
  name                = local.virtual_network_name
  location            = var.location
  resource_group_name = data.azurerm_resource_group.avd.name
  address_space       = [var.vnet_address_space]
}

resource "azurerm_subnet" "session_hosts" {
  name                 = "session-hosts"
  resource_group_name  = data.azurerm_resource_group.avd.name
  virtual_network_name = azurerm_virtual_network.avd.name
  address_prefixes     = [var.session_hosts_subnet_prefix]
  service_endpoints    = ["Microsoft.Storage"]
}

resource "azurerm_storage_account" "avd_agent" {
  name                             = local.avd_package_storage_name
  resource_group_name              = data.azurerm_resource_group.avd.name
  location                         = var.location
  account_tier                     = "Standard"
  account_replication_type         = "LRS"
  account_kind                     = "StorageV2"
  min_tls_version                  = "TLS1_2"
  https_traffic_only_enabled       = true
  allow_nested_items_to_be_public  = false
  public_network_access_enabled    = true
  cross_tenant_replication_enabled = false
  shared_access_key_enabled        = false
}

resource "azurerm_storage_container" "avd_agent" {
  name                  = "avd-agent"
  storage_account_id    = azurerm_storage_account.avd_agent.id
  container_access_type = "private"
}

resource "azurerm_storage_blob" "avd_agent" {
  for_each = local.avd_agent_packages

  name                 = each.value.file_name
  storage_container_id = azurerm_storage_container.avd_agent.id
  type                 = "Block"
  source               = each.value.path
  content_type         = "application/x-msi"
  metadata = {
    source_md5 = filemd5(each.value.path)
  }

  depends_on = [
    azurerm_role_assignment.avd_agent_blob_uploader
  ]
}

resource "azurerm_role_assignment" "avd_agent_blob_uploader" {
  scope                = azurerm_storage_container.avd_agent.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "azurerm_network_security_group" "session_hosts" {
  name                = "${var.name_prefix}-avd-hosts-nsg"
  location            = var.location
  resource_group_name = data.azurerm_resource_group.avd.name

  security_rule {
    name                       = "Deny-Inbound-RDP"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "3389"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  dynamic "security_rule" {
    for_each = local.outbound_service_tag_rules

    content {
      name                       = "Allow-${security_rule.key}"
      priority                   = 200 + index(sort(keys(local.outbound_service_tag_rules)), security_rule.key)
      direction                  = "Outbound"
      access                     = "Allow"
      protocol                   = security_rule.value.protocol
      source_port_range          = "*"
      destination_port_ranges    = security_rule.value.destination_ports
      source_address_prefix      = "*"
      destination_address_prefix = security_rule.value.service_tag
    }
  }

  dynamic "security_rule" {
    for_each = var.outbound_ipv4_rules

    content {
      name                       = "Allow-IP-${security_rule.key}"
      priority                   = 2000 + index(sort(keys(var.outbound_ipv4_rules)), security_rule.key)
      direction                  = "Outbound"
      access                     = "Allow"
      protocol                   = security_rule.value.protocol
      source_port_range          = "*"
      destination_port_ranges    = security_rule.value.destination_ports
      source_address_prefix      = "*"
      destination_address_prefix = security_rule.value.destination_prefix
    }
  }

  security_rule {
    name                       = "Deny-Internet"
    priority                   = 4000
    direction                  = "Outbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "Internet"
  }
}

resource "azurerm_subnet_network_security_group_association" "session_hosts" {
  subnet_id                 = azurerm_subnet.session_hosts.id
  network_security_group_id = azurerm_network_security_group.session_hosts.id
}

resource "azurerm_public_ip" "nat" {
  name                = "${var.name_prefix}-avd-nat-pip"
  location            = var.location
  resource_group_name = data.azurerm_resource_group.avd.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_nat_gateway" "avd" {
  name                    = "${var.name_prefix}-avd-nat"
  location                = var.location
  resource_group_name     = data.azurerm_resource_group.avd.name
  sku_name                = "Standard"
  idle_timeout_in_minutes = 10
}

resource "azurerm_nat_gateway_public_ip_association" "avd" {
  nat_gateway_id       = azurerm_nat_gateway.avd.id
  public_ip_address_id = azurerm_public_ip.nat.id
}

resource "azurerm_subnet_nat_gateway_association" "session_hosts" {
  subnet_id      = azurerm_subnet.session_hosts.id
  nat_gateway_id = azurerm_nat_gateway.avd.id
}

resource "azurerm_virtual_desktop_host_pool" "pooled" {
  name                     = local.host_pool_name
  location                 = var.location
  resource_group_name      = data.azurerm_resource_group.avd.name
  type                     = "Pooled"
  load_balancer_type       = "DepthFirst"
  maximum_sessions_allowed = var.maximum_sessions_per_host
  validate_environment     = false
  friendly_name            = "Developer desktops"
  description              = "Pooled multi-session development desktops"

  lifecycle {
    precondition {
      condition     = length(var.developers) <= var.session_host_count * var.maximum_sessions_per_host
      error_message = "The configured host count and per-host session limit must provide capacity for every developer."
    }
  }
}

resource "azurerm_virtual_desktop_host_pool_registration_info" "pooled" {
  hostpool_id     = azurerm_virtual_desktop_host_pool.pooled.id
  expiration_date = var.registration_token_expiration
}

resource "azurerm_role_assignment" "avd_power_management" {
  scope                = "/subscriptions/${var.subscription_id}"
  role_definition_name = "Desktop Virtualization Power On Off Contributor"
  principal_id         = var.avd_service_principal_object_id
  principal_type       = "ServicePrincipal"

  skip_service_principal_aad_check = true
}

resource "azurerm_virtual_desktop_scaling_plan" "pooled" {
  name                = "${var.name_prefix}-avd-scaling"
  location            = var.location
  resource_group_name = data.azurerm_resource_group.avd.name
  friendly_name       = "Developer desktop schedule"
  description         = "Daily power management for the pooled developer desktop host pool."
  time_zone           = var.schedule_time_zone

  schedule {
    name                                 = "developer-hours"
    days_of_week                         = var.schedule_days_of_week
    ramp_up_start_time                   = local.ramp_up_start_time
    ramp_up_load_balancing_algorithm     = "BreadthFirst"
    ramp_up_minimum_hosts_percent        = 100
    ramp_up_capacity_threshold_percent   = 80
    peak_start_time                      = var.schedule_start_time
    peak_load_balancing_algorithm        = "DepthFirst"
    ramp_down_start_time                 = var.schedule_end_time
    ramp_down_load_balancing_algorithm   = "DepthFirst"
    ramp_down_minimum_hosts_percent      = 0
    ramp_down_force_logoff_users         = var.ramp_down_force_logoff_users
    ramp_down_wait_time_minutes          = 30
    ramp_down_notification_message       = "Work hours have ended. Save your work and sign out; sessions will not be forced off unless explicitly enabled."
    ramp_down_capacity_threshold_percent = 90
    ramp_down_stop_hosts_when            = "ZeroSessions"
    off_peak_start_time                  = local.off_peak_start_time
    off_peak_load_balancing_algorithm    = "DepthFirst"
  }

  host_pool {
    hostpool_id          = azurerm_virtual_desktop_host_pool.pooled.id
    scaling_plan_enabled = true
  }

  lifecycle {
    precondition {
      condition = (
        local.schedule_start_minute > var.schedule_warmup_minutes &&
        local.schedule_end_minute > local.schedule_start_minute &&
        local.schedule_end_minute < 1439
      )
      error_message = "The schedule must start after midnight plus its warm-up, end later than it starts, and end by 23:58."
    }
  }

  depends_on = [
    azurerm_role_assignment.avd_power_management
  ]
}

resource "azurerm_virtual_desktop_application_group" "desktop" {
  name                = local.app_group_name
  location            = var.location
  resource_group_name = data.azurerm_resource_group.avd.name
  type                = "Desktop"
  host_pool_id        = azurerm_virtual_desktop_host_pool.pooled.id
  friendly_name       = "Developer desktops"
  description         = "Shared desktop access for the developer team"
}

resource "azurerm_virtual_desktop_workspace" "avd" {
  name                = local.workspace_name
  location            = var.location
  resource_group_name = data.azurerm_resource_group.avd.name
  friendly_name       = "Developer workspace"
  description         = "Workspace for the developer desktops"
}

resource "azurerm_virtual_desktop_workspace_application_group_association" "desktop" {
  workspace_id         = azurerm_virtual_desktop_workspace.avd.id
  application_group_id = azurerm_virtual_desktop_application_group.desktop.id
}

resource "azurerm_role_assignment" "desktop_access" {
  for_each = var.developers

  scope                = azurerm_virtual_desktop_application_group.desktop.id
  role_definition_name = "Desktop Virtualization User"
  principal_id         = each.value.object_id
  principal_type       = "User"
}

resource "azurerm_network_interface" "desktop" {
  for_each = toset(local.session_host_keys)

  name                = "${var.name_prefix}-${each.key}-nic"
  location            = var.location
  resource_group_name = data.azurerm_resource_group.avd.name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.session_hosts.id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_windows_virtual_machine" "desktop" {
  for_each = toset(local.session_host_keys)

  name                = "${var.name_prefix}-${each.key}-vm"
  computer_name       = "${var.name_prefix}-${each.key}"
  location            = var.location
  resource_group_name = data.azurerm_resource_group.avd.name
  size                = var.vm_size
  admin_username      = var.local_admin_username
  admin_password      = var.local_admin_password
  source_image_reference {
    publisher = var.image_publisher
    offer     = var.image_offer
    sku       = var.image_sku
    version   = var.image_version
  }

  network_interface_ids = [
    azurerm_network_interface.desktop[each.key].id
  ]
  license_type              = var.windows_license_type
  provision_vm_agent        = true
  automatic_updates_enabled = true
  patch_mode                = "AutomaticByOS"

  identity {
    type = "SystemAssigned"
  }

  os_disk {
    name                 = "${var.name_prefix}-${each.key}-os"
    disk_size_gb         = var.os_disk_size_gb
    caching              = "ReadWrite"
    storage_account_type = "StandardSSD_LRS"
  }

  tags = {
    workload   = "shared-developer-desktop"
    managed_by = "terraform"
  }

  depends_on = [
    azurerm_subnet_nat_gateway_association.session_hosts,
    azurerm_subnet_network_security_group_association.session_hosts
  ]
}

resource "azurerm_virtual_machine_extension" "entra_login" {
  for_each = toset(local.session_host_keys)

  name                       = "AADLoginForWindows"
  virtual_machine_id         = azurerm_windows_virtual_machine.desktop[each.key].id
  publisher                  = "Microsoft.Azure.ActiveDirectory"
  type                       = "AADLoginForWindows"
  type_handler_version       = "2.2"
  auto_upgrade_minor_version = true
}

resource "azurerm_role_assignment" "avd_agent_blob_reader" {
  for_each = toset(local.session_host_keys)

  scope                            = azurerm_storage_container.avd_agent.id
  role_definition_name             = "Storage Blob Data Reader"
  principal_id                     = azurerm_windows_virtual_machine.desktop[each.key].identity[0].principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

resource "azurerm_role_assignment" "vm_login" {
  for_each = var.developers

  scope                = data.azurerm_resource_group.avd.id
  role_definition_name = "Virtual Machine User Login"
  principal_id         = each.value.object_id
  principal_type       = "User"
}

resource "azurerm_virtual_machine_extension" "avd_agent" {
  for_each = toset(local.session_host_keys)

  name                       = "AVDSessionHost"
  virtual_machine_id         = azurerm_windows_virtual_machine.desktop[each.key].id
  publisher                  = "Microsoft.Compute"
  type                       = "CustomScriptExtension"
  type_handler_version       = "1.10"
  auto_upgrade_minor_version = true

  protected_settings = jsonencode({
    commandToExecute = "powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand ${textencodebase64(templatefile("${path.module}/scripts/register-avd.ps1.tftpl", {
      registration_token = azurerm_virtual_desktop_host_pool_registration_info.pooled.token
      storage_account    = azurerm_storage_account.avd_agent.name
      bootloader_md5     = filemd5(local.avd_agent_packages.bootloader.path)
      agent_md5          = filemd5(local.avd_agent_packages.agent.path)
    }), "UTF-16LE")}"
  })

  depends_on = [
    azurerm_virtual_machine_extension.entra_login,
    azurerm_role_assignment.desktop_access,
    azurerm_role_assignment.avd_agent_blob_reader,
    azurerm_storage_blob.avd_agent
  ]
}
