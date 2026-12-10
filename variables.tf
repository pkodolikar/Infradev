variable "subscription_id" {
  description = "Azure subscription ID in which the environment will be created."
  type        = string
}

variable "resource_group_name" {
  description = "Name of the existing resource group where the AVD environment resources will be created."
  type        = string
  default     = "rg_dev_india_south_central"
}

variable "location" {
  description = "Azure region for the resources; configured separately from the existing resource group's name."
  type        = string
}

variable "name_prefix" {
  description = "Short lowercase prefix used in Azure resource names and host computer names."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9-]{2,8}$", var.name_prefix))
    error_message = "name_prefix must be 2-8 lowercase letters, digits, or hyphens."
  }
}

variable "developers" {
  description = "Developer aliases mapped to Entra user principal names and object IDs. Add entries as developers join."
  type = map(object({
    user_principal_name = string
    object_id           = string
  }))

  validation {
    condition     = length(var.developers) >= 1
    error_message = "Provide at least one developer identity."
  }

  validation {
    condition = alltrue([
      for alias, developer in var.developers :
      can(regex("^[a-z0-9-]{1,10}$", alias)) &&
      can(regex("^[0-9a-fA-F-]{36}$", developer.object_id)) &&
      length(developer.user_principal_name) > 3
    ])
    error_message = "Developer aliases must be 1-10 lowercase letters, digits, or hyphens; provide each user's UPN and Entra object ID."
  }
}

variable "session_host_count" {
  description = "Number of pooled multi-session Windows session hosts to create. Increase to add capacity."
  type        = number
  default     = 1

  validation {
    condition     = var.session_host_count >= 1 && var.session_host_count == floor(var.session_host_count)
    error_message = "session_host_count must be a positive whole number."
  }
}

variable "maximum_sessions_per_host" {
  description = "Maximum concurrent user sessions allowed on each pooled session host."
  type        = number
  default     = 6

  validation {
    condition     = var.maximum_sessions_per_host >= 1 && var.maximum_sessions_per_host == floor(var.maximum_sessions_per_host)
    error_message = "maximum_sessions_per_host must be a positive whole number."
  }
}

variable "image_publisher" {
  description = "Marketplace publisher for the Windows Enterprise multi-session image."
  type        = string
  default     = "MicrosoftWindowsDesktop"
}

variable "image_offer" {
  description = "Marketplace offer for the Windows Enterprise multi-session image with Microsoft 365 Apps."
  type        = string
  default     = "office-365"
}

variable "image_sku" {
  description = "Marketplace SKU for the Windows Enterprise multi-session image with Microsoft 365 Apps."
  type        = string
  default     = "win11-26h2-avd-m365"
}

variable "image_version" {
  description = "Pinned Marketplace image version. Update deliberately after validating the new version and region."
  type        = string
  default     = "26300.9974.261110"
}

variable "vm_size" {
  description = "Azure VM size for each pooled multi-session host."
  type        = string
  default     = "Standard_D8s_v5"
}

variable "os_disk_size_gb" {
  description = "Managed OS disk size in GiB."
  type        = number
  default     = 128
}

variable "local_admin_username" {
  description = "Local Windows administrator name used during VM provisioning."
  type        = string
  default     = "avdadmin"
}

variable "local_admin_password" {
  description = "Local Windows administrator password. Supply through a secure variable source; it is stored in Terraform state."
  type        = string
  sensitive   = true
}

variable "registration_token_expiration" {
  description = "UTC RFC3339 expiration timestamp for the short-lived AVD host-pool registration token; set shortly before deployment and within 30 days."
  type        = string
}

variable "avd_service_principal_object_id" {
  description = "Tenant object ID of the Azure Virtual Desktop service principal used by native autoscale."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", var.avd_service_principal_object_id))
    error_message = "avd_service_principal_object_id must be a GUID."
  }
}

variable "schedule_time_zone" {
  description = "Time zone used for the AVD power-management schedule."
  type        = string
  default     = "India Standard Time"
}

variable "schedule_start_time" {
  description = "Local wall-clock time when the scheduled workday starts, in HH:MM format."
  type        = string
  default     = "07:00"

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.schedule_start_time))
    error_message = "schedule_start_time must use 24-hour HH:MM format."
  }
}

variable "schedule_end_time" {
  description = "Local wall-clock time when the scheduled workday ends, in HH:MM format."
  type        = string
  default     = "22:00"

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.schedule_end_time))
    error_message = "schedule_end_time must use 24-hour HH:MM format."
  }
}

variable "schedule_days_of_week" {
  description = "Days on which the AVD power-management schedule runs."
  type        = list(string)
  default     = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

  validation {
    condition = length(var.schedule_days_of_week) > 0 && alltrue([
      for day in var.schedule_days_of_week :
      contains(["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"], day)
    ])
    error_message = "schedule_days_of_week must contain one or more valid day names."
  }
}

variable "schedule_warmup_minutes" {
  description = "Minutes before the scheduled start time to begin ramp-up and start the host."
  type        = number
  default     = 30

  validation {
    condition     = var.schedule_warmup_minutes >= 1 && var.schedule_warmup_minutes <= 120 && var.schedule_warmup_minutes == floor(var.schedule_warmup_minutes)
    error_message = "schedule_warmup_minutes must be a whole number from 1 to 120."
  }
}

variable "ramp_down_force_logoff_users" {
  description = "Whether AVD autoscale may force users to log off after the ramp-down wait period. Keep false unless forced logoff is explicitly approved."
  type        = bool
  default     = false
}

variable "vnet_address_space" {
  description = "Unused virtual network CIDR range."
  type        = string
}

variable "session_hosts_subnet_prefix" {
  description = "Unused subnet CIDR for private AVD session hosts."
  type        = string
}

variable "additional_outbound_service_tag_rules" {
  description = "Additional approved service-tag egress rules keyed by unique rule name."
  type = map(object({
    service_tag       = string
    protocol          = string
    destination_ports = list(string)
  }))
  default = {}

  validation {
    condition     = length(var.additional_outbound_service_tag_rules) <= 1000
    error_message = "At most 1000 additional service-tag rules can be configured."
  }

  validation {
    condition = alltrue([
      for name, rule in var.additional_outbound_service_tag_rules :
      can(regex("^[A-Za-z0-9-]{1,50}$", name)) &&
      contains(["Tcp", "Udp", "*"], rule.protocol) &&
      length(rule.destination_ports) > 0
    ])
    error_message = "Use simple rule names, Tcp/Udp/* protocols, and at least one destination port."
  }
}

variable "outbound_ipv4_rules" {
  description = "Explicit IPv4 CIDR egress rules for approved endpoints without suitable service tags. NSGs cannot filter by FQDN."
  type = map(object({
    destination_prefix = string
    protocol           = string
    destination_ports  = list(string)
  }))
  default = {}

  validation {
    condition     = length(var.outbound_ipv4_rules) <= 1000
    error_message = "At most 1000 custom IPv4 rules can be configured."
  }

  validation {
    condition = alltrue([
      for name, rule in var.outbound_ipv4_rules :
      can(regex("^[A-Za-z0-9-]{1,50}$", name)) &&
      can(cidrnetmask(rule.destination_prefix)) &&
      contains(["Tcp", "Udp", "*"], rule.protocol) &&
      length(rule.destination_ports) > 0
    ])
    error_message = "Use simple rule names, IPv4 CIDR prefixes, Tcp/Udp/* protocols, and at least one destination port."
  }
}

variable "allow_azure_cloud_https_for_bootstrap" {
  description = "Allow TCP/443 to the global AzureCloud service tag for Phase 1 bootstrap endpoints that use changing Azure-hosted addresses; this does not cover the AVD package CDN."
  type        = bool
  default     = true
}

variable "windows_license_type" {
  description = "Optional Azure Hybrid Benefit license type. Set only when the organization has the corresponding license rights."
  type        = string
  default     = null

  validation {
    condition     = var.windows_license_type == null || var.windows_license_type == "Windows_Client"
    error_message = "windows_license_type must be null or Windows_Client."
  }
}
