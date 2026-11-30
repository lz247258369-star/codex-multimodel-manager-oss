param(
    [string]$SourcePackageRoot='', [string]$ExpectedSourcePackageSha256='', [string]$ExpectedSourceManifestSha256='',
    [string]$HostReleaseRoot='', [string]$ExpectedHostManifestSha256='', [string]$ExpectedHostPackageSha256='',
    [string]$Version='', [string]$SourceCommit='', [string]$OutputRoot='', [string]$TargetRuntime='win-x64',
    [switch]$Verify, [string]$VerifyTarget='', [string]$ExpectedCompositionSha256=''
)
# LR15-COMPOSITION: release composition CLI. Composes already built PR6/PR9
# artifacts, or verifies an existing composition against an external digest.
# It never installs, starts, signs, or reads a trusted digest from a package.
$ErrorActionPreference='Stop'
try {
    $null = Import-Module (Join-Path $PSScriptRoot 'router-release-composition.psm1') -PassThru
    if ($Verify) {
        $policy = Import-Module (Join-Path $PSScriptRoot 'router-install-ownership.psm1') -PassThru
        $result = & $policy { param($r, $d) Get-RouterVerifiedComposition -CompositionRoot $r -ExpectedCompositionSha256 $d } $VerifyTarget $ExpectedCompositionSha256
        Write-Host "Router release composition verified: $($result.files.Count) files; version $($result.release.version); external digest only; no signature claimed"
    }
    else {
        New-RouterReleaseComposition -SourcePackageRoot $SourcePackageRoot -ExpectedSourcePackageSha256 $ExpectedSourcePackageSha256 `
            -ExpectedSourceManifestSha256 $ExpectedSourceManifestSha256 -HostReleaseRoot $HostReleaseRoot `
            -ExpectedHostManifestSha256 $ExpectedHostManifestSha256 -ExpectedHostPackageSha256 $ExpectedHostPackageSha256 `
            -Version $Version -SourceCommit $SourceCommit -OutputRoot $OutputRoot -TargetRuntime $TargetRuntime | ConvertTo-Json -Depth 4
    }
    exit 0
}
catch { Write-Host "Router release composition refused: $($_.Exception.Message)"; exit 6 }
