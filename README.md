# Azure development desktops

This Terraform project defines a cost-conscious Phase 1 Azure Virtual Desktop (AVD) pool for three initially assigned developers in the existing resource group `rg_dev_india_south_central`: one private Windows 11 Enterprise multi-session VM, one pooled host pool, and one desktop application group. The host is configured for up to six concurrent sessions so capacity is available as developers are added. A native AVD power-management scaling plan schedules the host for developer hours. The session hosts have no public IPs, inbound RDP is denied, and AVD clients connect through the AVD reverse-connect service. Phase 1 uses an NSG for IP/service-tag egress rules and a NAT Gateway for outbound SNAT; NAT Gateway does **not** filter traffic.

Terraform looks up the existing deployment resource group and does not create or delete it. The selected resource `location` remains a separate input and does not derive from the resource group's name or location. The project does not create Entra users, change Conditional Access or Security Defaults, configure profile storage, install third-party development tools, or grant software licenses. It creates a separate private Blob container for the signed AVD agent packages, assigns narrowly scoped upload/read roles, and installs/registers the agent using a VM extension. Remote-state storage is pre-created and remains outside this deployment. **Review the egress and RBAC requirements below before applying.**

## Phase 1 architecture

- One pooled AVD host pool, desktop application group, and workspace.
- The default deployment resource group is the existing `rg_dev_india_south_central`; Terraform reads it but does not manage its lifecycle. Set `resource_group_name` to another existing group only if intentionally targeting a different one. `location` is a separate Azure resource-region input.
- One private multi-session VM, with defaults for `Standard_D8s_v5` and six concurrent sessions. These are pilot sizing assumptions, not a performance guarantee; test developer workloads and add hosts or resize before expanding.
- A native AVD power-management scaling plan, defaulting to all days in `India Standard Time`: ramp-up begins at 06:30, peak hours start at 07:00, and ramp-down begins at 22:00. The 30-minute warm-up is configurable. Scale-down does not force users off by default; active or disconnected sessions can keep the VM running past 22:00.
- The pinned Marketplace image is Windows 11 Enterprise multi-session with Microsoft 365 Apps: publisher `MicrosoftWindowsDesktop`, offer `office-365`, SKU `win11-26h2-avd-m365`, version `26300.9974.261110`. Azure CLI listed this version in East US 2 on 2026-12-09. The defaults are variables; verify availability and support in the deployment region before applying. Pinning the version makes builds reproducible; review and deliberately update it as Microsoft publishes new images.
- An Azure NAT Gateway and Standard static public IP provide outbound SNAT only. No public IP is attached to a session host and there is no unsolicited inbound path.
- A dedicated Azure Storage account and private Blob container mirror the Microsoft-signed AVD agent and bootloader packages. Terraform uploads them from the ignored local `.avd-packages` directory; the VM's system-assigned identity receives only `Storage Blob Data Reader` on that container. Shared-key authentication and anonymous blob access are disabled. The storage account's public endpoint is enabled for authenticated Azure AD access, and the VM reaches it through the region's `Storage.<region>` service tag and a Storage service endpoint.
- The subnet NSG allows selected Microsoft service tags and operator-supplied IPv4 CIDR rules, then explicitly denies other `Internet` traffic. Existing Azure platform endpoints remain subject to Azure's platform routing behavior; the NSG is not an FQDN-aware firewall.
- Per-user AVD desktop access and VM-login roles use supplied Entra object IDs. Terraform does not create identities.

### Verify the Marketplace image

The image publisher/offer/SKU and version were checked with the Azure CLI in East US 2. Verify the pinned version in the chosen region before deployment:

```powershell
az vm image list `
  --location eastus2 `
  --publisher MicrosoftWindowsDesktop `
  --offer office-365 `
  --sku win11-26h2-avd-m365 `
  --all `
  --query "[?version=='26300.9974.261110'].{publisher:publisher,offer:offer,sku:sku,version:version}" `
  --output table
```

The selected image is from the Microsoft `office-365` offer; it avoids a custom image build and includes Microsoft 365 Apps. Before deployment, review the publisher terms and verify their acceptance status:

```powershell
az vm image terms show `
  --publisher MicrosoftWindowsDesktop `
  --offer office-365 `
  --plan win11-26h2-avd-m365 `
  --output json
```

Only after an authorized administrator has reviewed and approved the terms, accept them for the subscription:

```powershell
az vm image terms accept `
  --publisher MicrosoftWindowsDesktop `
  --offer office-365 `
  --plan win11-26h2-avd-m365
```

This image offer does not require a Marketplace `plan` block in the VM resource; Terraform intentionally omits it.

## Egress restrictions and an important limitation

NSGs filter **IP addresses, CIDRs, and service tags—not FQDNs**. They cannot directly express rules such as `query.prod.cms.rt.microsoft.com`, Office CDN hostnames, GitHub CLI download domains, or VS Code download domains. The configuration has explicit starter rules for:

- `WindowsVirtualDesktop` TCP/443 and UDP/3478.
- `AzureActiveDirectory` TCP/443.
- `AzureFrontDoor.Frontend` TCP/443 for Marketplace catalog traffic.
- `AzureFrontDoor.FirstParty` TCP/80 for certificate-status traffic.
- `AzureMonitor` TCP/443.
- The region-specific `Storage.<region>` service tag TCP/443.
- The documented Windows activation path, represented as `Internet` TCP/1688. This is intentionally a port-limited but destination-broad rule.
- Explicit IPv4 prefix rules supplied through `outbound_ipv4_rules`, followed by a deny rule for other Internet traffic.

These are not a complete allowlist for every AVD, Entra, Marketplace/VM-extension, Office, Windows Update, or developer-tool endpoint. Microsoft's current [AVD endpoint requirements](https://learn.microsoft.com/azure/virtual-desktop/required-fqdn-endpoint) include FQDNs that have no stable IP-only allowlist; the AVD documentation warns that blocking required endpoints is unsupported. The AVD-agent bootstrap uses Microsoft's [agent](https://go.microsoft.com/fwlink/?linkid=2310011) and [bootloader](https://go.microsoft.com/fwlink/?linkid=2311028) download links in bootloader-then-agent order. The links redirect to `res.cdn.office.net` on an Akamai EdgeSuite CDN; the deployed host cannot reach that CDN under the approved AzureCloud-only HTTPS rule, and static CDN IP rules would be unreliable. The bootstrap avoids widening VM egress by downloading and verifying the Microsoft signatures on the deployment workstation, then uploading the packages to the private Blob mirror. The VM retrieves them using its managed identity over the already-allowed regional Storage service tag. The old `query.prod.cms.rt.microsoft.com` bootloader binary ID returned HTTP 404 and is no longer used.

The configurable `allow_azure_cloud_https_for_bootstrap` rule remains enabled by default and allows **TCP/443 to the global `AzureCloud` service tag**. This permits HTTPS to Azure public IP space across regions and services; it is **not** FQDN enforcement and is materially broader than the other default service-tag rules. It does not include the current AVD package CDN; agent bootstrap instead uses the Azure-hosted mirror. Do not work around the CDN limitation with static IP rules because CDN addresses can change and NSGs cannot filter by FQDN.

The Terraform identity needs permission to assign `Storage Blob Data Contributor` to itself at the dedicated artifact-container scope; the session-host identity receives only `Storage Blob Data Reader` there. The storage container is private, Shared Key auth is disabled, and only authenticated Entra principals with these roles can access its contents. Do not reuse the remote-state container for installer artifacts. The NSG continues to deny other Internet destinations and does not open all ports.

Microsoft service tags are Microsoft-maintained IP sets, but can include broad service address ranges. Review each tag and its current scope. After the bootstrap path is approved and AVD registration succeeds, validate sign-in, Office activation/updates, operating-system updates, and every required developer workflow. GitHub CLI and Visual Studio Code are not installed by this Marketplace image; install them only after their approved download endpoints are represented by reviewed egress rules or an internal package source.

## Power management and RBAC

The schedule inputs are `schedule_time_zone` (`India Standard Time`), `schedule_start_time` (`07:00`), `schedule_end_time` (`22:00`), `schedule_days_of_week` (all seven days), and `schedule_warmup_minutes` (`30`). Ramp-up starts before the configured workday so the VM can be ready at its start. The scaling plan transitions into off-peak one minute after the configured end because AVD requires distinct ramp-down and off-peak boundaries.

Ramp-down uses `ZeroSessions`, waits 30 minutes, and leaves `ramp_down_force_logoff_users` set to `false` by default. Active and disconnected sessions can therefore extend VM runtime and compute charges beyond the scheduled end. Setting the force-logoff input to `true` is an explicit opt-in that can interrupt users after the wait period.

Native AVD power management requires the **Desktop Virtualization Power On Off Contributor** role for the Azure Virtual Desktop service principal at **subscription scope**. This built-in role is narrower in its allowed actions than Owner, but subscription scope means its power-management permissions apply across that subscription; the service requires this scope for autoscale. Terraform creates the role assignment, so `avd_service_principal_object_id` must be set to the tenant's service-principal object ID. The app ID to look up is `9cdead84-a844-4324-93f2-b2e6bb768d07`:

```powershell
az ad sp show --id 9cdead84-a844-4324-93f2-b2e6bb768d07 --query id --output tsv
```

The identity running Terraform must already have `Microsoft.Authorization/roleAssignments/write` at subscription scope; Microsoft's built-in **User Access Administrator** includes it. Do not grant Owner for this deployment. If the operator lacks the needed permission, an authorized subscription administrator must handle the role assignment; otherwise Terraform cannot create it and native autoscale will not work. This AVD power-management assignment is intentionally subscription-scoped and is the RBAC exception to the deployment resource-group scope. The scaling-plan resource is documented by the AzureRM provider as preview with support in a limited set of regions; deploy the host pool and scaling plan in the same currently supported region and verify availability before applying.

## Identity and licensing

- AVD is not inherently blocked by Entra ID Free. Conditional Access requires Entra ID P1; P2 is not required solely for standard Conditional Access. Preserve existing tenant policy. This Terraform project does not remove, weaken, or bypass it.
- If an existing Conditional Access policy requires a license the tenant does not have, stop and work with the tenant administrator. Security Defaults may be an Entra Free alternative only after a deliberate tenant-admin decision; it is not an automatic workaround.
- Each developer needs eligible Windows/AVD access rights, and each user of Microsoft 365 Apps needs an appropriate Microsoft 365 Apps license. The Marketplace image and Azure resources do not grant these licenses. `windows_license_type` is unset by default; set `Windows_Client` only when the organization confirms entitlement to Azure Hybrid Benefit.
- Shared Computer Activation is generally appropriate for shared Microsoft 365 Apps sessions; verify the licensing terms for all three initially assigned users. It does not replace per-user licenses.
- FSLogix profile storage is not provisioned or priced here. Select and secure a supported Azure Files or Azure NetApp Files design separately, and verify its identity prerequisites, capacity, transactions, backup, and availability requirements before use.

## Inputs and growth

Required deployment inputs include:

| Input | Purpose |
|---|---|
| `subscription_id`, `resource_group_name`, `location`, `name_prefix` | Target subscription, existing deployment resource group, resource region, and resource naming. `resource_group_name` defaults to `rg_dev_india_south_central`; `location` is independent. |
| `developers` | Map of developer aliases to Entra UPNs and object IDs; supply three entries for the initial rollout and add identities as developers join |
| `avd_service_principal_object_id` | Tenant object ID for the AVD power-management role assignment |
| `vnet_address_space`, `session_hosts_subnet_prefix` | Unused, non-overlapping private CIDRs |
| `local_admin_password` | Provisioning password; pass through a secure variable source |
| `registration_token_expiration` | UTC RFC3339 timestamp within 30 days, set shortly before deployment |

Image defaults are the pinned Marketplace coordinates above. `session_host_count` defaults to 1, `maximum_sessions_per_host` to 6, `vm_size` to `Standard_D8s_v5`, and `os_disk_size_gb` to 128. To add more developers, add their identities and increase host count and/or the per-host session cap. A plan-time precondition prevents the declared user count exceeding configured pool capacity. Terraform creates the session hosts, network, NAT Gateway, AVD resources, and package mirror inside the existing deployment resource group only after an operator runs Terraform; it does not create the group.

Schedule defaults are listed above; `ramp_down_force_logoff_users` defaults to `false`. `allow_azure_cloud_https_for_bootstrap` defaults to `true` and adds only the global AzureCloud TCP/443 rule described above. `outbound_ipv4_rules` is a map of approved names to `destination_prefix`, `protocol` (`Tcp`, `Udp`, or `*`), and `destination_ports`. `additional_outbound_service_tag_rules` can add further reviewed service-tag rules with a tag, protocol, and destination ports. Keep these lists narrow and maintain them from current vendor sources.

## Setup, deployment, and destruction

1. Install Terraform 1.6 or newer, Azure CLI, and Windows PowerShell 5.1 or PowerShell 7. Sign in with an identity authorized to create resources in the existing deployment resource group and assign the required roles. Verify that `resource_group_name` exists in `subscription_id`; this project will not create it. Ensure the `Microsoft.DesktopVirtualization` resource provider is registered, and ensure the Terraform identity has the subscription-scope role-assignment permission described above:

   ```powershell
   az login
   az account set --subscription "<subscription-id>"
   ```

2. Verify that `rg_dev_india_south_central` exists in the selected subscription and that the deployment identity can create resources and role assignments in it, including the subscription-scope AVD power-management assignment and the artifact-container data-role assignment. Create an ignored local `terraform.tfvars` with the subscription, `resource_group_name`, independently selected resource `location`, unused network CIDRs, the three initially assigned developer identities, AVD service-principal object ID, required approved egress rules, and any chosen image override. Add further developer identities later as access is approved. For example:

   ```hcl
   subscription_id     = "<subscription-id>"
   resource_group_name = "rg_dev_india_south_central"
   location            = "<azure-resource-region>"

   developers = {
     dev01 = { user_principal_name = "<developer-1-upn>", object_id = "<developer-1-object-id>" }
     dev02 = { user_principal_name = "<developer-2-upn>", object_id = "<developer-2-object-id>" }
     dev03 = { user_principal_name = "<developer-3-upn>", object_id = "<developer-3-object-id>" }
   }

   avd_service_principal_object_id = "<tenant-service-principal-object-id>"

   outbound_ipv4_rules = {
     "approved-vendor-service" = {
       destination_prefix = "<reviewed-vendor-ipv4-cidr>"
       protocol           = "Tcp"
       destination_ports  = ["443"]
     }
   }
   ```

   Replace the placeholder with a real, reviewed CIDR before planning. Provide `local_admin_password` through a secure secret source, not a committed file. Terraform state contains the password and AVD registration token. Protect state and limit access.

3. Use a pre-created Azure Storage account/container for remote state, outside the deployment described here. Grant the operator state-blob access, such as **Storage Blob Data Contributor**. Create the ignored `avd.azurerm.tfbackend` file in the Terraform directory:

   ```hcl
   resource_group_name  = "<state-storage-resource-group>"
   storage_account_name = "<state-storage-account>"
   container_name       = "<state-container>"
   key                  = "developer-avd.tfstate"
   use_azuread_auth     = true
   ```

   The backend `resource_group_name` is the resource group containing the remote-state storage account; it is not the deployment `resource_group_name` input. The backend storage and its resource group are intentionally not created or managed here. Local state is also sensitive; never commit it. The scripts use this same backend file by default.

4. The interactive provision and teardown scripts prompt for `local_admin_password` with hidden input when `TF_VAR_local_admin_password` is not already set, then remove the temporary environment value after the run. They generate a fresh 24-hour registration-token expiry automatically. For direct Terraform commands, set required variables through an approved secret manager; never put the password in a committed file:

   ```powershell
   # Populate this from your approved secret manager when using direct Terraform.
   # Interactive scripts prompt securely when it is absent.
   $env:TF_VAR_local_admin_password = "<secret-from-approved-secret-manager>"
   $expiry = (Get-Date).ToUniversalTime().AddHours(24).ToString("yyyy-MM-ddTHH:mm:ssZ")
   $env:TF_VAR_registration_token_expiration = $expiry
   ```

5. After endpoint review and Marketplace terms acceptance, run the provisioning script:

   ```powershell
   .\scripts\provision.ps1
   ```

   The provisioning script first downloads the Microsoft agent packages to ignored `.avd-packages` and verifies their Authenticode signatures. After backend initialization, it detects an existing `AVDSessionHost` extension not tracked in Terraform state and imports that extension before planning. It then runs `terraform fmt -check -recursive` and `terraform validate`, displays a saved plan, and applies that exact plan only after you type `APPLY`. Terraform uploads the packages to the private Blob mirror using Azure AD; the VM downloads them using its managed identity. The deployment identity needs `Storage Blob Data Contributor` at the artifact-container scope. Use `.\scripts\stage-avd-agent.ps1 -Refresh` to deliberately refresh the local package cache; recheck the plan before applying an agent update. Direct `terraform plan`/`apply` users must run `.\scripts\stage-avd-agent.ps1` first. The provision script creates a unique temporary plan file and removes only that file on exit. For a non-default directory or file, pass `-TerraformDirectory`, `-BackendConfigFile`, and/or `-VariableFile`; use the same arguments for teardown. The default Terraform directory is the repository root, and relative config/variable file paths are resolved from that directory. After deployment, verify the host is healthy and registered, all three initially assigned users can connect, and unapproved Internet destinations are blocked.

6. To tear down the environment, keep the same backend file, variable file, and Terraform directory used for provisioning, then run:

   ```powershell
   .\scripts\teardown.ps1
   ```

   The script retries backend initialization up to five times for transient connectivity failures, then prompts for the local administrator password and displays the destroy plan. It applies that exact plan only if you type `DESTROY`; any other input cancels without applying. It removes the managed AVD package mirror along with the rest of the deployment, but does not delete the backend, Terraform state, or existing deployment resource group. It creates a unique temporary plan file and removes only that file on exit. Review the backend and subscription carefully before confirming. For custom paths, pass the same `-TerraformDirectory`, `-BackendConfigFile`, and `-VariableFile` values used for provisioning.

## Phase 1 monthly cost estimate

Illustrative USD retail estimate, queried 2026-12-09. Assumptions: **East US 2**, one `Standard_D8s_v5` Windows VM scheduled every day with 30 minutes of warm-up before 07:00 and ramp-down at 22:00 (15.5 scheduled hours/day, approximately **471.46 VM hours per 730-hour average month**), one 128-GiB Standard SSD E10 LRS OS disk, one Standard NAT Gateway and one Standard static public IPv4 billed for **730 hours/month**, and **100 GB/month** processed by NAT. This estimate assumes no active or disconnected sessions extend runtime beyond 22:00. Rates come from the [Azure Retail Prices API](https://prices.azure.com/api/retail/prices?api-version=2023-01-01-preview); recheck them for the actual region, date, agreement, and configuration.

| Phase 1 component | Assumption | Estimated monthly cost |
|---|---:|---:|
| Windows D8s v5 VM compute | $0.752/hour × 471.46 scheduled hours | $354.54 |
| Standard SSD E10 LRS OS disk | 128 GiB, one disk | $9.60 |
| Standard NAT Gateway | $0.045/hour × 730 hours, billed 24/7 even when the VM is deallocated | $32.85 |
| NAT data processing | $0.045/GB × 100 GB | $4.50 |
| Standard static public IPv4 | $0.005/hour × 730 hours | $3.65 |
| **Illustrative Phase 1 total** |  | **$405.14/month** |

The VM compute line uses the Windows D8s v5 retail meter and does not assume an Azure Hybrid Benefit. Confirm the correct Windows-client billing treatment before deployment; qualifying `Windows_Client` rights may change VM compute pricing. The managed OS disk and network services remain billable while the VM is off; in particular, the NAT Gateway and public IP are billed continuously rather than only during the VM schedule. The package mirror adds modest Blob capacity and transaction charges that are not itemized here. Active or disconnected sessions past 22:00 increase VM compute above this estimate. It excludes profile storage/FSLogix, Microsoft 365 Apps and Windows/AVD user-license costs, developer-tool licenses, Internet data-transfer/egress charges, taxes, monitoring/log retention, backups, and support. NAT processing is not the same as Internet data-transfer billing. A single host is a pilot assumption and has no host-level availability redundancy.

### Phase 2 comparison (not deployed)

Azure Firewall Basic in East US 2 was listed at **$0.395/hour** for deployment and **$0.065/GB** processed. At the same 730 hours and 100 GB assumption, that is about **$288.35 deployment + $6.50 processing**, plus an estimated **$3.65** for one Standard static public IPv4: **$298.50/month** for firewall egress components before Internet transfer charges. Phase 2 would replace NAT Gateway egress, not run both by default. Firewall Basic adds a fixed hourly cost but supports FQDN-aware application rules; validate its feature limits, current pricing, endpoint coverage, and region availability before choosing it.

## Validation without deployment

Stage the signed agent packages locally before validating or planning; this downloads only from Microsoft's documented package links and does not contact Azure. Then run the static checks without provisioning resources or configuring the remote backend:

```powershell
.\scripts\stage-avd-agent.ps1
terraform fmt -check -recursive
terraform init -backend=false
terraform validate
```

The validation commands do not deploy resources. `scripts/provision.ps1` stages packages automatically and performs Azure changes only after you explicitly type `APPLY`; `scripts/teardown.ps1` similarly requires `DESTROY`.
