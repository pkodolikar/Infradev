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
$planPath = Join-Path $terraformRoot ("avd-destroy-{0}.tfplan" -f [System.Guid]::NewGuid().ToString("N"))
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

function Initialize-TerraformBackend {
  for ($attempt = 1; $attempt -le 5; $attempt++) {
    & $terraformCommand init -input=false "-backend-config=$backendPath"
    if ($LASTEXITCODE -eq 0) {
      return
    }

    if ($attempt -lt 5) {
      Write-Warning "Terraform backend initialization failed on attempt $attempt of 5; retrying shortly."
      Start-Sleep -Seconds 5
    }
  }

  throw "Terraform backend initialization failed after 5 attempts."
}

try {
  Push-Location $terraformRoot
  try {
    Initialize-TerraformBackend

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

    Invoke-Terraform -Arguments @("plan", "-destroy", "-input=false", "-var-file=$variablePath", "-out=$planPath")

    $confirmation = Read-Host "Review the destroy plan above. Type DESTROY to apply it"
    if ($confirmation -cne "DESTROY") {
      Write-Warning "Teardown cancelled; no changes were applied."
      return
    }

    Invoke-Terraform -Arguments @("apply", "-input=false", $planPath)
    Write-Host "Terraform resources were destroyed. The backend and Terraform state were not removed."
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
