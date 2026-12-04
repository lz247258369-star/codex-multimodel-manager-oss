# LR15-BIND1: read-only trusted installation identity verification.
#
# Proves that InstallationId, InstallRoot, the PR7 ownership record, the
# external composition digest and the installed router-host/Router.Host.exe
# (size, SHA-256 and native Windows file identity) all belong to ONE verified
# composition and installation. It only reads: no file, process, lease,
# Codex configuration or Provider state is created or changed.
#
# A verified identity is NOT a stop proof, NOT a stopped lease and NOT
# uninstall or execution authority; results say so explicitly.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Policy = Import-Module (Join-Path $PSScriptRoot 'router-install-ownership.psm1') -PassThru

function Read-RouterIdentityLedger([string]$Path, [string]$ExpectedSha256) {
    # One read: hash these bytes, then parse the same bytes.
    $bytes = [IO.File]::ReadAllBytes($Path)
    $sha = & $script:Policy { param($b) Get-RouterBytesSha256 $b } $bytes
    if ($sha -cne $ExpectedSha256) { throw 'install_identity_composition_changed' }
    return ([Text.UTF8Encoding]::new($false, $true).GetString($bytes) | ConvertFrom-Json)
}

# Steps 1-7: the trust checks that read files only through shared reads. They
# are shared, unchanged, with the LR15-BIND2 running-Host binding; the native
# file identity (step 8) is NOT part of this core.
function Get-RouterInstallIdentityCore([string]$CompositionRoot, [string]$InstallRoot, [string]$ExpectedCompositionSha256, [guid]$ExpectedInstallationId) {
    & $script:Policy { Assert-RouterCompositionPlatform }
    if ($ExpectedCompositionSha256 -cnotmatch '^[0-9a-f]{64}$') { throw 'install_identity_expected_digest_required' }
    if ($ExpectedInstallationId -eq [guid]::Empty) { throw 'install_identity_expected_installation_id_required' }
    $paths = & $script:Policy {
        param($c, $i) [pscustomobject]@{ composition = (Assert-RouterPlainPath $c); install = (Assert-RouterPlainPath $i) }
    } $CompositionRoot $InstallRoot
    # The identity names exactly one root spelling: short (8.3), relative,
    # trailing-separator or '..' forms are refused instead of normalized.
    if ($InstallRoot -cne $paths.install -or $paths.install -cne $paths.install.TrimEnd([char[]]@('\', '/'))) { throw 'install_identity_install_root_not_canonical' }
    # Only a composition carries a Host entry identity; a PR6-only package is
    # not ambiguous evidence of a Host installation.
    if (-not (Test-Path -LiteralPath (Join-Path $paths.composition 'release-composition.json') -PathType Leaf)) { throw 'install_identity_composition_required' }
    $ownershipPath = Join-Path $paths.install 'router-install-ownership.json'
    if (-not (Test-Path -LiteralPath $ownershipPath -PathType Leaf)) { throw 'install_identity_ownership_missing' }
    $ownershipBefore = [IO.File]::ReadAllBytes($ownershipPath)

    # 1. Trusted composition (external digest) and 2. trusted ownership: the
    # unchanged PR7 public plan re-verifies the package, the 9-field record,
    # the exact InstallationId/InstallRoot/digest/version/commit and every
    # owned file's size and hash. The plan itself is not returned.
    try {
        $composition = & $script:Policy { param($r, $d) Get-RouterVerifiedComposition -CompositionRoot $r -ExpectedCompositionSha256 $d } $paths.composition $ExpectedCompositionSha256
        $plan = & $script:Policy {
            param($a) Get-RouterOwnedRemovalPlan @a
        } @{ PackageRoot = $paths.composition; InstallRoot = $paths.install; ExpectedPackageSha256 = $ExpectedCompositionSha256; ExpectedInstallationId = $ExpectedInstallationId }
    }
    catch { throw "install_identity_refused: $($_.Exception.Message)" }

    $ownershipBytes = [IO.File]::ReadAllBytes($ownershipPath)
    if ([Convert]::ToBase64String($ownershipBytes) -cne [Convert]::ToBase64String($ownershipBefore)) { throw 'install_identity_ownership_changed' }
    $ownershipSha256 = & $script:Policy { param($b) Get-RouterBytesSha256 $b } $ownershipBytes
    $ownership = [Text.UTF8Encoding]::new($false, $true).GetString($ownershipBytes) | ConvertFrom-Json
    # 3-5. Exact identities (re-stated here, independent of the plan's checks).
    if ($ownership.installation_id -cne $ExpectedInstallationId.ToString('D') -or $plan.installation_id -cne $ExpectedInstallationId.ToString('D')) { throw 'install_identity_installation_id_mismatch' }
    if ($ownership.install_root -cne $paths.install -or $plan.install_root -cne $paths.install) { throw 'install_identity_install_root_mismatch' }
    if ($ownership.package_sha256 -cne $ExpectedCompositionSha256 -or $composition.release.package_sha256 -cne $ExpectedCompositionSha256) { throw 'install_identity_composition_digest_mismatch' }
    if ($ownership.version -cne $composition.release.version -or $ownership.source_commit -cne $composition.release.source_commit) { throw 'install_identity_release_mismatch' }

    # 6. The Host entry and every Host file are registered exactly as composed.
    $composedHost = @($composition.files | Where-Object { $_.path.StartsWith('router-host/', [StringComparison]::Ordinal) })
    $ownedHost = @($ownership.files | Where-Object { $_.path.StartsWith('router-host/', [StringComparison]::OrdinalIgnoreCase) })
    $composedKeys = [string[]]@($composedHost | ForEach-Object { "$($_.path):$($_.size):$($_.sha256)" }); [Array]::Sort($composedKeys, [StringComparer]::Ordinal)
    $ownedKeys = [string[]]@($ownedHost | ForEach-Object { "$($_.path):$($_.size):$($_.sha256)" }); [Array]::Sort($ownedKeys, [StringComparer]::Ordinal)
    if ($composedKeys.Count -eq 0 -or ($composedKeys -join '|') -cne ($ownedKeys -join '|')) { throw 'install_identity_host_ledger_mismatch' }
    $entry = @($ownedHost | Where-Object { $_.path -ceq 'router-host/Router.Host.exe' })
    if ($entry.Count -ne 1) { throw 'install_identity_host_entry_unregistered' }
    $ledger = Read-RouterIdentityLedger (Join-Path $paths.composition 'release-composition.json') $ExpectedCompositionSha256
    $hostComponent = $ledger.components.router_host
    if ($hostComponent.entry_file -cne 'router-host/Router.Host.exe' -or [long]$hostComponent.entry_size -ne [long]$entry[0].size -or
        $hostComponent.entry_sha256 -cne $entry[0].sha256) { throw 'install_identity_host_entry_mismatch' }

    # The installed router-host/ must still be exactly the trusted PR9 release:
    # no unregistered, missing or changed Host file and no unknown directory.
    try {
        $null = & $script:Policy {
            param($r, $m, $p, $v, $c) Invoke-RouterHostReleaseVerification $r $m $p $v $c
        } (Join-Path $paths.install 'router-host') $hostComponent.manifest_sha256 $hostComponent.package_sha256 $composition.release.version $composition.release.source_commit
    }
    catch { throw "install_identity_installed_host_refused: $($_.Exception.Message)" }

    return [pscustomobject]@{
        paths = $paths; ownership_path = $ownershipPath; ownership_bytes = $ownershipBytes; ownership_sha256 = $ownershipSha256
        composition = $composition; plan = $plan; owned_host = $ownedHost; host_component = $hostComponent
    }
}

function Get-RouterVerifiedInstallIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$CompositionRoot,
        [Parameter(Mandatory)][string]$InstallRoot,
        [Parameter(Mandatory)][string]$ExpectedCompositionSha256,
        [Parameter(Mandatory)][guid]$ExpectedInstallationId
    )
    $core = Get-RouterInstallIdentityCore $CompositionRoot $InstallRoot $ExpectedCompositionSha256 $ExpectedInstallationId
    $paths = $core.paths; $ownershipPath = $core.ownership_path; $ownershipBytes = $core.ownership_bytes
    $ownershipSha256 = $core.ownership_sha256; $composition = $core.composition; $plan = $core.plan; $ownedHost = $core.owned_host

    # 7-9. Native identity: exact size/hash, no reparse point, no hard link, no
    # path alias, read under an exclusive handle. The entry is proven twice.
    $hostFiles = @(
        foreach ($file in $ownedHost) {
            $full = [IO.Path]::GetFullPath((Join-Path $paths.install $file.path))
            $identity = & $script:Policy { param($p, $s, $h) Get-RouterCompositionFileIdentity $p $s $h } $full ([long]$file.size) ([string]$file.sha256)
            [pscustomobject]@{ path = [string]$file.path; full_path = $full; size = [long]$file.size; sha256 = [string]$file.sha256; file_identity = $identity }
        }
    )
    $ownershipIdentity = & $script:Policy { param($p, $s, $h) Get-RouterCompositionFileIdentity $p $s $h } $ownershipPath ([long]$ownershipBytes.Length) $ownershipSha256
    $hostEntry = @($hostFiles | Where-Object { $_.path -ceq 'router-host/Router.Host.exe' })[0]
    $again = & $script:Policy { param($p, $s, $h) Get-RouterCompositionFileIdentity $p $s $h } $hostEntry.full_path $hostEntry.size $hostEntry.sha256
    if ($again -cne $hostEntry.file_identity) { throw 'install_identity_host_entry_identity_unstable' }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($ownershipPath)) -cne [Convert]::ToBase64String($ownershipBytes)) { throw 'install_identity_ownership_changed' }

    $preserved = @($plan.preserve_files | ForEach-Object { [IO.Path]::GetRelativePath($paths.install, $_).Replace('\', '/') })
    return [pscustomobject]@{
        schema_version = 1
        kind = 'codex-multimodel-manager/install-identity'
        verified = $true
        installation_id = $ExpectedInstallationId.ToString('D')
        install_root = $paths.install
        composition_root = $paths.composition
        composition_sha256 = $ExpectedCompositionSha256
        ownership_manifest_sha256 = $ownershipSha256
        ownership_manifest_identity = $ownershipIdentity
        version = [string]$composition.release.version
        source_commit = [string]$composition.release.source_commit
        target_runtime = 'win-x64'
        host_entry = $hostEntry
        host_files = $hostFiles
        preserved_files = $preserved
        # Explicit non-authority: identity is evidence for a later binding only.
        stop_proof = $false
        lease_granted = $false
        uninstall_permitted = $false
        execution_permitted = $false
    }
}

Export-ModuleMember -Function Get-RouterVerifiedInstallIdentity
