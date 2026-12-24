# LR15-UPGRADE-PREFLIGHT-01. Evidence only, never a lease or an execution plan.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Ownership = Import-Module (Join-Path $PSScriptRoot 'router-install-ownership.psm1') -PassThru
Import-Module (Join-Path $PSScriptRoot 'router-install-identity.psm1')
Import-Module (Join-Path $PSScriptRoot 'router-runtime-binding.psm1')

# Only absence is benign. Do not turn an access error or a dangling link into a free target.
function Test-EntryPresent([string]$Path) {
    try { $null = [IO.File]::GetAttributes($Path); return $true }
    catch [IO.FileNotFoundException] { return $false }
    catch [IO.DirectoryNotFoundException] { return $false }
}

function Get-ExistingAncestor([string]$Path) {
    while ($Path) {
        if (Test-EntryPresent $Path) { return $Path }
        $Path = [IO.Path]::GetDirectoryName($Path)
    }
    throw 'missing volume'
}

# Refuse links before any ledger or file contents are read by BIND1 or composition verification.
function Assert-ReleaseFiles([string]$Root) {
    & $script:Ownership {
        param($path)
        foreach ($file in Get-RouterTreeFiles $path) {
            if ((Get-Item -LiteralPath $file -Force).LinkType) { throw 'linked file' }
        }
    } $Root
}

function Assert-ReleasePath([string]$Path) {
    if ($Path -cnotmatch '^[a-zA-Z]:\\[^\\]' -or $Path.EndsWith('\') -or
        $Path.Substring(3) -match '[<>:"/|?*\x00-\x1F]|[. ](\\|$)|~[0-9]' -or
        $Path -match '\\(CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(\.|\\|$)' -or
        -not [string]::Equals($Path, [IO.Path]::GetFullPath($Path), [StringComparison]::Ordinal)) {
        throw 'invalid path'
    }
}

function Assert-ReleaseIsolation($Probe, [string[]]$Roots, [string[]]$Homes) {
    $all = @($Roots) + @($Homes)
    foreach ($path in $all) { Assert-ReleasePath $path }
    foreach ($path in $Roots) {
        if ($path -match '\\\.codex(\\|$)') { throw 'reserved directory' }
    }
    & $script:Ownership {
        param($paths, $roots)
        Assert-RouterCompositionPlatform
        Assert-RouterTrustedExecutor $roots
        for ($i = 0; $i -lt $paths.Count; $i++) {
            for ($j = 0; $j -lt $i; $j++) {
                if (Test-RouterPathsOverlap $paths[$i] $paths[$j]) { throw 'overlap' }
            }
        }
    } $all $Roots

    # Pin existing directories or the nearest existing ancestor of an absent home/target.
    # The BIND2 probe checks every component's final path, fixed NTFS and reparse status.
    foreach ($path in $all) {
        $ancestor = Get-ExistingAncestor $path
        $null = $Probe.PinDirectory($ancestor)
    }
}

function Get-ReleaseConflict($Probe, [string]$InstallRoot, [string]$TargetRoot, [string]$Store,
                             [guid]$Id, [string[]]$Homes) {
    if (Test-EntryPresent $TargetRoot) { return 'target_exists' }
    if (Test-EntryPresent (Join-Path $InstallRoot 'router-uninstall-progress.json')) { return 'uninstall_progress_present' }
    $record = 'router-uninstall-' + $Id.ToString('D') + '.digest.json'
    foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($Store)) {
        $name = [IO.Path]::GetFileName($entry)
        if ($name -eq $record -or $name -like "$record.*.tmp") { return 'uninstall_digest_present' }
    }
    # A process name alone is not an installation identity. Never trust a PID from disk.
    $image = Join-Path $InstallRoot 'router-host\Router.Host.exe'
    $processes = [Diagnostics.Process]::GetProcessesByName('Router.Host')
    try {
        foreach ($process in $processes) {
            $actual = $process.MainModule.FileName
            if (-not $actual) { return 'host_unverifiable' }
            if ($actual -eq $image) { return 'host_running' }
        }
    } catch { return 'host_unverifiable' }
    finally { foreach ($process in $processes) { $process.Dispose() } }
    foreach ($dir in $Homes) {
        $runtime = Join-Path $dir 'multimodel-manager\local-router\runtime'
        $existing = Get-ExistingAncestor $runtime
        $key = $Probe.PinDirectory($existing)
        if ($existing -ne $runtime) { continue }
        $owner = [CodexManager.Installation.RouterRuntimeBindingProbe]::StartupGateOwner($key)
        if ($owner -gt 0) { return 'runtime_gate_held' }
        if ($owner -eq 0) { return 'runtime_gate_unowned' }
        foreach ($file in 'router.pid.json','router.control.json','router.state.json') {
            if (Test-EntryPresent (Join-Path $runtime $file)) { return 'runtime_record_present' }
        }
    }
}

function Get-ReleaseDirection([string]$Mode, [string]$Current, [string]$Candidate) {
    & $script:Ownership {
        param($a,$b)
        Assert-RouterCompositionVersion $a
        Assert-RouterCompositionVersion $b
    } $Current $Candidate
    if ($Current -match '\s' -or $Candidate -match '\s') { throw 'version' }
    $order = ([version]$Candidate).CompareTo([version]$Current)
    if ($order -eq 0) { return 'same_version' }
    if (($Mode -eq 'Upgrade') -ne ($order -gt 0)) { return 'wrong_direction' }
    # Neither an old package nor a caller-supplied digest is evidence of a prior approved release.
    if ($Mode -eq 'Rollback') { return 'rollback_approval_unavailable' }
    return 'eligible'
}

function Get-PreflightObservation($Request, [string]$DefaultHome) {
    $result = [ordered]@{
        schema_version = 1
        mode = 'Invalid'
        current_version = $null
        candidate_version = $null
        current_identity_verified = $false
        candidate_identity_verified = $false
        isolation_verified = $false
        conflict_check = 'not_checked'
        reason = 'invalid_mode'
        passed = $false
        revalidation_required = $true
        stop_proof = $false
        lease_granted = $false
        install_permitted = $false
        uninstall_permitted = $false
        upgrade_permitted = $false
        rollback_permitted = $false
        execution_permitted = $false
    }
    $probe = $null
    try {
        if (-not [string]::Equals($Request.Mode, 'Upgrade', [StringComparison]::Ordinal) -and
            -not [string]::Equals($Request.Mode, 'Rollback', [StringComparison]::Ordinal)) { throw 'mode' }
        $result.mode = $Request.Mode
        $result.reason = 'external_identity_required'
        $id = [guid]::Empty
        # TryParseExact('D') also accepts whitespace, signs and legacy hexadecimal prefixes.
        if (-not [guid]::TryParseExact($Request.ExpectedInstallationId, 'D', [ref]$id) -or $id -eq [guid]::Empty -or
            !$id.ToString('D').Equals($Request.ExpectedInstallationId, [StringComparison]::OrdinalIgnoreCase) -or
            $Request.ExpectedCompositionSha256 -cnotmatch '\A[0-9a-f]{64}\z' -or
            $Request.ExpectedCandidateSha256 -cnotmatch '\A[0-9a-f]{64}\z' -or
            $Request.ExpectedCandidateSourceCommit -cnotmatch '\A[0-9a-f]{40}\z') { throw 'evidence' }
        $result.reason = 'invalid_version'
        & $script:Ownership { param($v) Assert-RouterCompositionVersion $v } $Request.ExpectedCandidateVersion
        if ($Request.ExpectedCandidateVersion -match '\s') { throw 'version' }

        $result.reason = 'isolation_unverified'
        $probe = [CodexManager.Installation.RouterRuntimeBindingProbe]::new()
        # Use filesystem equality. Linguistic comparisons can collapse distinct NTFS paths.
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $null = $seen.Add($DefaultHome)
        $homes = @($DefaultHome)
        if ($Request.ContainsKey('CodexHome')) {
            Assert-ReleasePath $Request.CodexHome
            if ($seen.Add($Request.CodexHome)) { $homes += $Request.CodexHome }
        }
        if ($null -ne $env:CODEX_HOME) {
            Assert-ReleasePath $env:CODEX_HOME
            if ($seen.Add($env:CODEX_HOME)) { $homes += $env:CODEX_HOME }
        }
        $roots = @($Request.InstallRoot, $Request.TargetRoot, $Request.CompositionRoot,
                   $Request.CandidateRoot, $Request.TrustedDigestStore)
        Assert-ReleaseIsolation $probe $roots $homes
        $result.reason = 'target_parent_missing'
        if (-not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($Request.TargetRoot))) { throw 'parent' }
        $result.reason = 'digest_store_unavailable'
        if (-not [IO.Directory]::Exists($Request.TrustedDigestStore)) { throw 'store' }
        $result.isolation_verified = $true
        $check = @{
            Probe = $probe; InstallRoot = $Request.InstallRoot; TargetRoot = $Request.TargetRoot
            Store = $Request.TrustedDigestStore; Id = $id; Homes = $homes
        }
        foreach ($phase in 'before','after') {
            $result.reason = 'observation_unavailable'
            $result.conflict_check = 'unknown'
            $conflict = Get-ReleaseConflict @check
            if ($conflict) {
                $result.reason = $conflict
                $result.conflict_check = 'blocked'
                throw 'conflict'
            }
            $probe.VerifyPinsUnchanged()
            $result.conflict_check = 'no_conflict_observed'
            if ($phase -eq 'after') { break }

            $result.reason = 'current_identity_unverified'
            Assert-ReleaseFiles $Request.InstallRoot
            Assert-ReleaseFiles $Request.CompositionRoot
            $current = Get-RouterVerifiedInstallIdentity -CompositionRoot $Request.CompositionRoot -InstallRoot $Request.InstallRoot `
                -ExpectedCompositionSha256 $Request.ExpectedCompositionSha256 -ExpectedInstallationId $id
            if (-not $current.verified) { throw 'installation' }
            $result.current_version = $current.version
            $result.current_identity_verified = $true

            $result.reason = 'candidate_integrity_unverified'
            Assert-ReleaseFiles $Request.CandidateRoot
            $candidate = & $script:Ownership {
                param($path,$digest)
                Get-RouterVerifiedComposition -CompositionRoot $path -ExpectedCompositionSha256 $digest
            } $Request.CandidateRoot $Request.ExpectedCandidateSha256
            $result.reason = 'candidate_identity_mismatch'
            if ($candidate.release.version -cne $Request.ExpectedCandidateVersion -or
                $candidate.release.source_commit -cne $Request.ExpectedCandidateSourceCommit) { throw 'candidate' }
            $result.candidate_version = $candidate.release.version
            $result.candidate_identity_verified = $true
        }
        $result.reason = 'invalid_version'
        $result.reason = Get-ReleaseDirection $result.mode $result.current_version $result.candidate_version
        $result.passed = $result.reason -ceq 'eligible'
    }
    catch {
        # Only stable stage codes cross this boundary. Never emit paths, record bytes or exceptions.
        $result.passed = $false
    }
    finally { if ($probe) { $probe.Dispose() } }
    return [pscustomobject]$result
}

function Get-RouterUpgradePreflight {
    [CmdletBinding()]
    param(
        [string]$Mode,
        [string]$InstallRoot,
        [string]$ExpectedInstallationId,
        [string]$CompositionRoot,
        [string]$ExpectedCompositionSha256,
        [string]$CandidateRoot,
        [string]$ExpectedCandidateSha256,
        [string]$ExpectedCandidateVersion,
        [string]$ExpectedCandidateSourceCommit,
        [string]$TargetRoot,
        [string]$TrustedDigestStore,
        [string]$CodexHome
    )
    $default = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.codex'
    Get-PreflightObservation $PSBoundParameters $default
}

Export-ModuleMember -Function Get-RouterUpgradePreflight
