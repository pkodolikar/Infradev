[CmdletBinding()]
param(
  [string]$TerraformDirectory,
  [switch]$Refresh
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($TerraformDirectory)) {
  $TerraformDirectory = Split-Path -Parent $PSScriptRoot
}

$terraformRoot = (Resolve-Path -LiteralPath $TerraformDirectory -ErrorAction Stop).Path
$packageDirectory = Join-Path $terraformRoot ".avd-packages"
New-Item -ItemType Directory -Path $packageDirectory -Force | Out-Null

$packages = @(
  @{
    FileName = "RDAgentBootLoader.msi"
    Uri      = "https://go.microsoft.com/fwlink/?linkid=2311028"
  },
  @{
    FileName = "RDAgent.msi"
    Uri      = "https://go.microsoft.com/fwlink/?linkid=2310011"
  }
)

foreach ($package in $packages) {
  $destination = Join-Path $packageDirectory $package.FileName

  if ((Test-Path -LiteralPath $destination -PathType Leaf) -and -not $Refresh) {
    $signature = Get-AuthenticodeSignature -LiteralPath $destination
    if ($signature.Status -eq "Valid" -and $signature.SignerCertificate.Subject -match "Microsoft") {
      Write-Output "Using verified cached package $($package.FileName)."
      continue
    }

    Remove-Item -LiteralPath $destination -Force
  }

  $temporaryPath = "$destination.$([Guid]::NewGuid().ToString('N')).download"
  try {
    Invoke-WebRequest -UseBasicParsing -Uri $package.Uri -OutFile $temporaryPath -TimeoutSec 300
    $signature = Get-AuthenticodeSignature -LiteralPath $temporaryPath
    if ($signature.Status -ne "Valid" -or $signature.SignerCertificate.Subject -notmatch "Microsoft") {
      throw "Downloaded $($package.FileName) is not validly signed by Microsoft (status: $($signature.Status), signer: $($signature.SignerCertificate.Subject))."
    }

    Move-Item -LiteralPath $temporaryPath -Destination $destination -Force
    Write-Output "Downloaded and verified $($package.FileName) from Microsoft."
  } finally {
    if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
      Remove-Item -LiteralPath $temporaryPath -Force
    }
  }
}
