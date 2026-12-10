[CmdletBinding()]
param(
  [string]$TerraformDirectory,
  [string]$BackendConfigFile = "avd.azurerm.tfbackend",
  [string]$VariableFile = "terraform.tfvars"
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($TerraformDirectory)) {
  $TerraformDirectory = Split-Path -Parent $PSScriptRoot
}

$terraformRoot = (Resolve-Path -LiteralPath $TerraformDirectory -ErrorAction Stop).Path
$backendPath = if ([System.IO.Path]::IsPathRooted($BackendConfigFile)) {
  $BackendConfigFile
} else {
  Join-Path $terraformRoot $BackendConfigFile
}
$variablePath = if ([System.IO.Path]::IsPathRooted($VariableFile)) {
  $VariableFile
} else {
  Join-Path $terraformRoot $VariableFile
}

if (-not (Test-Path -LiteralPath $backendPath -PathType Leaf)) {
  throw "Backend config file not found: $backendPath"
}
if (-not (Test-Path -LiteralPath $variablePath -PathType Leaf)) {
  throw "Variable file not found: $variablePath"
}

$terraformCommand = Get-Command terraform -ErrorAction Stop
$planPath = Join-Path $terraformRoot ("avd-provision-{0}.tfplan" -f [System.Guid]::NewGuid().ToString("N"))
$localAdminPasswordWasSet = -not [string]::IsNullOrWhiteSpace($env:TF_VAR_local_admin_password)
$registrationExpiryWasSet = -not [string]::IsNullOrWhiteSpace($env:TF_VAR_registration_token_expiration)
$securePassword = $null
$securePasswordPointer = [IntPtr]::Zero

function Invoke-Terraform {
  param([Parameter(Mandatory = $true)][string[]]$Arguments)

  & $terraformCommand @Arguments
  if ($LASTEXITCODE -ne 0) {
    throw "Terraform command failed with exit code $LASTEXITCODE."
  }
}

function Import-ExistingAvdAgentExtensions {
  $stateOutput = & $terraformCommand state pull
  if ($LASTEXITCODE -ne 0) {
    throw "Unable to read Terraform state before checking for an existing AVD agent extension."
  }

  $state = ($stateOutput -join [Environment]::NewLine) | ConvertFrom-Json
  $managedExtensions = @()
  foreach ($resource in $state.resources) {
    if ($resource.type -eq "azurerm_virtual_machine_extension" -and $resource.name -eq "avd_agent") {
      $managedExtensions += @($resource.instances | ForEach-Object { [string]$_.index_key })
    }
  }

  $vmResources = @($state.resources | Where-Object {
    $_.type -eq "azurerm_windows_virtual_machine" -and $_.name -eq "desktop"
  })

  foreach ($resource in $vmResources) {
    foreach ($instance in $resource.instances) {
      $hostKey = [string]$instance.index_key
      if ([string]::IsNullOrWhiteSpace($hostKey) -or $managedExtensions -contains $hostKey) {
        continue
      }

      $vmId = [string]$instance.attributes.id
      if ($vmId -notmatch "^/subscriptions/[^/]+/resourceGroups/([^/]+)/providers/Microsoft\.Compute/virtualMachines/([^/]+)$") {
        throw "Cannot identify the resource group and VM name for AVD host key '$hostKey'."
      }

      $resourceGroup = $Matches[1]
      $vmName = $Matches[2]
      $extensionAddress = 'azurerm_virtual_machine_extension.avd_agent["{0}"]' -f $hostKey
      $extensionId = "$vmId/extensions/AVDSessionHost"
      $existingExtensionId = & az vm extension show `
        --resource-group $resourceGroup `
        --vm-name $vmName `
        --name "AVDSessionHost" `
        --query id `
        --output tsv 2>$null

      if ($LASTEXITCODE -ne 0) {
        throw "Unable to check for an existing AVDSessionHost extension on '$vmName'. Verify Azure CLI access and retry."
      }

      if (-not [string]::IsNullOrWhiteSpace(($existingExtensionId -join ""))) {
        Write-Warning "Found an AVDSessionHost extension outside Terraform state on '$vmName'; importing it before planning."
        $terraformExtensionAddress = $extensionAddress.Replace('"', '\"')
        Invoke-Terraform -Arguments @(
          "import",
          "-input=false",
          "-var-file=$variablePath",
          $terraformExtensionAddress,
          $extensionId
        )
      }
    }
  }
}

try {
  Push-Location $terraformRoot
  try {
    & (Join-Path $PSScriptRoot "stage-avd-agent.ps1") -TerraformDirectory $terraformRoot

    if (-not $localAdminPasswordWasSet) {
      $securePassword = Read-Host "Enter the local Windows administrator password (input is hidden)" -AsSecureString
      if ($securePassword.Length -eq 0) {
        throw "A local Windows administrator password is required."
      }

      $securePasswordPointer = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePassword)
      $env:TF_VAR_local_admin_password = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($securePasswordPointer)
    }
    if (-not $registrationExpiryWasSet) {
      $env:TF_VAR_registration_token_expiration = (Get-Date).ToUniversalTime().AddHours(24).ToString("yyyy-MM-ddTHH:mm:ssZ")
    }

    Invoke-Terraform -Arguments @("init", "-input=false", "-backend-config=$backendPath")
    Import-ExistingAvdAgentExtensions
    Invoke-Terraform -Arguments @("fmt", "-check", "-recursive")
    Invoke-Terraform -Arguments @("validate")
    Invoke-Terraform -Arguments @("plan", "-input=false", "-var-file=$variablePath", "-out=$planPath")

    $confirmation = Read-Host "Review the plan above. Type APPLY to provision this environment"
    if ($confirmation -cne "APPLY") {
      Write-Warning "Provisioning cancelled; no changes were applied."
      return
    }

    Invoke-Terraform -Arguments @("apply", "-input=false", $planPath)
  } finally {
    if (Test-Path -LiteralPath $planPath -PathType Leaf) {
      Remove-Item -LiteralPath $planPath -Force
    }
    Pop-Location
  }
} finally {
  if ($securePasswordPointer -ne [IntPtr]::Zero) {
    [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($securePasswordPointer)
  }
  if ($null -ne $securePassword) {
    $securePassword.Dispose()
  }
  if (-not $localAdminPasswordWasSet) {
    Remove-Item Env:TF_VAR_local_admin_password -ErrorAction SilentlyContinue
  }
  if (-not $registrationExpiryWasSet) {
    Remove-Item Env:TF_VAR_registration_token_expiration -ErrorAction SilentlyContinue
  }
}
