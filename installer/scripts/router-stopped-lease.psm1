# LR15-STOPPED-LEASE: installation-level stopped lease for a complete, verified
# composition installation (PR8 IRouterLifecycleGuard). Reuses BIND1 for the
# trusted identity and the PR8 WindowsOwnedFile chain for every native check.
#
# A granted lease holds exclusive write-intent handles on the complete Host file
# set, so no supported start path (PR10B Start, Router.Host.exe, dotnet
# Router.Host.dll, any CODEX_HOME) can run this installation's Host while it is
# held, and none was running when it was granted. It does NOT stop a Host: a
# running Host must first be stopped by the caller through the PR10B graceful
# Stop. It is NOT a PR10B stop proof, does NOT prove that every related process
# exited, does NOT cover arbitrary assembly loading, and does NOT authorize or
# perform composition uninstall, upgrade, rollback or partial-uninstall recovery.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The lease is compiled into the SAME assembly as router-uninstall-safety.cs so
# it can use the internal PR8 handle chain without exposing raw handles. A
# session that already compiled the PR8 file alone cannot host the lease.
if (-not ('CodexManager.Installation.WindowsStoppedLease' -as [type])) {
    if ('CodexManager.Installation.WindowsOwnedFile' -as [type]) {
        throw 'stopped_lease_runtime_unavailable: the PR8 native helper was loaded without the stopped lease; import router-stopped-lease.psm1 first in a new session'
    }
    Add-Type -Path @((Join-Path $PSScriptRoot 'router-uninstall-safety.cs'), (Join-Path $PSScriptRoot 'router-stopped-lease.cs'))
}
Import-Module (Join-Path $PSScriptRoot 'router-install-identity.psm1')

# Fresh BIND1 verification for every acquisition. Its result is only the claim
# the native lease re-proves; it never grants anything by itself.
$script:Verify = {
    param([string]$CompositionRoot, [string]$CompositionSha256, [string]$InstallRoot, [guid]$InstallationId)
    $identity = Get-RouterVerifiedInstallIdentity -CompositionRoot $CompositionRoot -InstallRoot $InstallRoot `
        -ExpectedCompositionSha256 $CompositionSha256 -ExpectedInstallationId $InstallationId
    if ($identity.verified -ne $true -or $identity.stop_proof -ne $false -or $identity.lease_granted -ne $false) { throw 'stopped_lease_identity_unverified' }
    $files = @($identity.host_files)
    return [CodexManager.Installation.StoppedLeaseIdentity]::new([string]$identity.install_root, [guid]$identity.installation_id,
        [string]$identity.composition_sha256, [string]$identity.ownership_manifest_sha256, [string]$identity.ownership_manifest_identity,
        [string[]]@($files | ForEach-Object { [string]$_.path }), [long[]]@($files | ForEach-Object { [long]$_.size }),
        [string[]]@($files | ForEach-Object { [string]$_.sha256 }), [string[]]@($files | ForEach-Object { [string]$_.file_identity }))
}

function New-RouterStoppedLeaseGuard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$CompositionRoot,
        [Parameter(Mandatory)][string]$ExpectedCompositionSha256
    )
    $verifier = [Func[string, string, string, guid, CodexManager.Installation.StoppedLeaseIdentity]]$script:Verify
    return [CodexManager.Installation.WindowsStoppedLeaseGuard]::new($verifier, $CompositionRoot, $ExpectedCompositionSha256)
}

Export-ModuleMember -Function New-RouterStoppedLeaseGuard
