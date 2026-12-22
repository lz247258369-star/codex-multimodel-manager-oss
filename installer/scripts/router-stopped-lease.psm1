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
# exited, does NOT cover arbitrary assembly loading, and the lease itself does NOT
# authorize or perform composition uninstall, upgrade, rollback or recovery. The same
# trusted guard also opens the SEPARATE uninstall transaction (BeginUninstall,
# router-uninstall-transaction.cs), which is not a lease and leaves the lease unchanged.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The lease is compiled into the SAME assembly as router-uninstall-safety.cs so
# it can use the internal PR8 handle chain without exposing raw handles. A
# session that already compiled the PR8 file alone cannot host the lease.
if (-not ('CodexManager.Installation.WindowsStoppedLease' -as [type])) {
    if ('CodexManager.Installation.WindowsOwnedFile' -as [type]) {
        throw 'stopped_lease_runtime_unavailable: the PR8 native helper was loaded without the stopped lease; import router-stopped-lease.psm1 first in a new session'
    }
    # LR15-PR8-COMPOSITION-UNINSTALL: the separate uninstall transaction shares the assembly.
    Add-Type -Path @((Join-Path $PSScriptRoot 'router-uninstall-safety.cs'), (Join-Path $PSScriptRoot 'router-stopped-lease.cs'),
        (Join-Path $PSScriptRoot 'router-uninstall-transaction.cs'))
}
Import-Module (Join-Path $PSScriptRoot 'router-install-identity.psm1')
$script:Ownership = Import-Module (Join-Path $PSScriptRoot 'router-install-ownership.psm1') -PassThru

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

# LR15-PR8-COMPOSITION-UNINSTALL partial-uninstall identity: BIND1 refuses a partial
# installation by design, so recovery re-runs the trusted composition (external digest)
# and the PR7 ledger chain over the ORIGINAL ownership record authenticated by the trusted
# digest store, allowing exactly the absent paths that receipt authorizes. Every remaining
# owned file is re-hashed here; the native transaction then re-proves identities on its handles.
$script:VerifyRecovery = {
    param([string]$CompositionRoot, [string]$CompositionSha256, [string]$InstallRoot, [guid]$InstallationId, [string]$OwnershipJson, [string[]]$MissingPaths)
    $arguments = @{
        PackageRoot = $CompositionRoot; InstallRoot = $InstallRoot; ExpectedPackageSha256 = $CompositionSha256
        ExpectedInstallationId = $InstallationId; OwnershipJson = $OwnershipJson; MissingOwnedPaths = @($MissingPaths)
    }
    if (-not (Test-Path -LiteralPath (Join-Path $CompositionRoot 'release-composition.json') -PathType Leaf)) { throw 'uninstall_recovery_composition_required' }
    $plan = & $script:Ownership { param($a) Get-RouterOwnedRemovalPlanCore @a } $arguments
    if ($plan.installation_id -cne $InstallationId.ToString('D') -or $plan.install_root -cne $InstallRoot -or $plan.execution_permitted -ne $false) { throw 'uninstall_recovery_identity_unverified' }
    return $true
}

function New-RouterStoppedLeaseGuard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$CompositionRoot,
        [Parameter(Mandatory)][string]$ExpectedCompositionSha256
    )
    $verifier = [Func[string, string, string, guid, CodexManager.Installation.StoppedLeaseIdentity]]$script:Verify
    $recovery = [Func[string, string, string, guid, string, string[], bool]]$script:VerifyRecovery
    return [CodexManager.Installation.WindowsStoppedLeaseGuard]::new($verifier, $recovery, $CompositionRoot, $ExpectedCompositionSha256)
}

Export-ModuleMember -Function New-RouterStoppedLeaseGuard
