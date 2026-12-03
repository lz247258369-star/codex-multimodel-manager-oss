# LR15-BIND2: read-only runtime and process identity binding.
#
# Proves, at one observed moment, that a RUNNING Router Host process belongs to
# one verified installation and one runtime directory:
#
#   external InstallationId + composition digest (BIND1 steps 1-7, re-run now)
#   -> installed router-host/Router.Host.exe, pinned (no write/rename/delete),
#      content = composed entry, native identity = the identity BIND1 proved
#      while the Host was stopped (startup continuity anchor)
#   -> the process: handle held (no PID reuse), creation time and fingerprint
#      = the owner record, still running, image currently named exactly that
#      pinned entry file
#   -> the runtime directory: pinned, plain local NTFS, its kernel identity
#      holds the owner record and the PR10A startup gate is held for exactly
#      that identity.
#
# It only reads. It creates, writes, deletes, signals or terminates nothing,
# and its result is NOT a stop proof, NOT a stopped lease and NOT uninstall,
# upgrade, rollback or execution authority. The result describes the moment it
# was observed; any later decision must observe again.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Identity = Import-Module (Join-Path $PSScriptRoot 'router-install-identity.psm1') -PassThru
if (-not ('CodexManager.Installation.RouterRuntimeBindingProbe' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot 'router-runtime-binding.cs')
}

# Test seam for the verification/exit race: runs while every pin and the
# process handle are held, before the final consistency checks. It is never set
# by production code and is not exported.
$script:TestHookBeforeFinalCheck = $null

function Get-RouterRuntimeFingerprint([int]$ProcessId, [long]$Ticks) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$ProcessId`:$Ticks")))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-RouterBindingMessage($ErrorRecord) {
    $exception = $ErrorRecord.Exception
    while ($exception.InnerException) { $exception = $exception.InnerException }
    return [string]$exception.Message
}

function Read-RouterBindingOwner([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'runtime_binding_owner_record_missing' }
    try { $bytes = [CodexManager.Installation.RouterRuntimeBindingProbe]::ReadRecord($Path, 65536) }
    catch { throw "runtime_binding_owner_record_unreadable: $(Get-RouterBindingMessage $_)" }
    try { $record = [Text.UTF8Encoding]::new($false, $true).GetString($bytes) | ConvertFrom-Json }
    catch { throw 'runtime_binding_owner_record_unreadable: not UTF-8 JSON' }
    foreach ($field in @('schema_version', 'pid', 'process_start_ticks', 'process_fingerprint')) {
        if ($null -eq $record -or $null -eq $record.PSObject.Properties[$field]) { throw "runtime_binding_owner_record_invalid: missing $field" }
    }
    $ownerPid = 0; $ticks = 0L
    if (-not [int]::TryParse([string]$record.pid, [ref]$ownerPid) -or -not [long]::TryParse([string]$record.process_start_ticks, [ref]$ticks) -or
        $ownerPid -lt 1 -or $ticks -le 0 -or [string]$record.process_fingerprint -cnotmatch '^[0-9a-f]{64}$') { throw 'runtime_binding_owner_record_invalid' }
    # The fingerprint is derived from the identity it claims; a forged pair is refused.
    if ((Get-RouterRuntimeFingerprint $ownerPid $ticks) -cne [string]$record.process_fingerprint) { throw 'runtime_binding_owner_record_fingerprint_inconsistent' }
    return [pscustomobject]@{ bytes = $bytes; pid = $ownerPid; ticks = $ticks; fingerprint = [string]$record.process_fingerprint }
}

function Test-RouterBindingPathOverlap([string]$First, [string]$Second) {
    $a = [IO.Path]::GetFullPath($First).TrimEnd('\') + '\'
    $b = [IO.Path]::GetFullPath($Second).TrimEnd('\') + '\'
    return ($a.StartsWith($b, [StringComparison]::OrdinalIgnoreCase) -or $b.StartsWith($a, [StringComparison]::OrdinalIgnoreCase))
}

function Get-RouterVerifiedRuntimeBinding {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$CompositionRoot,
        [Parameter(Mandatory)][string]$InstallRoot,
        [Parameter(Mandatory)][string]$ExpectedCompositionSha256,
        [Parameter(Mandatory)][guid]$ExpectedInstallationId,
        # The entry's native identity from a BIND1 result taken while the Host
        # was stopped; never read from the installation or the runtime state.
        [Parameter(Mandatory)][string]$ExpectedHostEntryIdentity,
        # Explicit, isolated Codex home; the environment is never consulted.
        [Parameter(Mandatory)][string]$CodexHome
    )
    if ($ExpectedHostEntryIdentity -cnotmatch '^[0-9a-f]{8}:[0-9a-f]{16}$') { throw 'runtime_binding_expected_host_identity_required' }
    if (-not [IO.Path]::IsPathFullyQualified($CodexHome) -or $CodexHome.Contains('/') -or $CodexHome.EndsWith('\') -or
        $CodexHome -cne [IO.Path]::GetFullPath($CodexHome)) { throw 'runtime_binding_codex_home_not_canonical' }
    if (Test-RouterBindingPathOverlap $CodexHome $InstallRoot) { throw 'runtime_binding_codex_home_overlaps_installation' }

    # 1. Installation trust, re-proven now with BIND1's own steps 1-7 (shared
    # reads only, so a running Host does not block them).
    try {
        $core = & $script:Identity {
            param($a) Get-RouterInstallIdentityCore @a
        } @{ CompositionRoot = $CompositionRoot; InstallRoot = $InstallRoot; ExpectedCompositionSha256 = $ExpectedCompositionSha256; ExpectedInstallationId = $ExpectedInstallationId }
    }
    catch { throw "runtime_binding_install_refused: $(Get-RouterBindingMessage $_)" }
    $installRootPath = $core.paths.install
    $entry = @($core.owned_host | Where-Object { $_.path -ceq 'router-host/Router.Host.exe' })
    if ($entry.Count -ne 1) { throw 'runtime_binding_host_entry_unregistered' }
    $entryPath = [IO.Path]::GetFullPath((Join-Path $installRootPath 'router-host\Router.Host.exe'))
    $runtimeDirectory = Join-Path $CodexHome 'multimodel-manager\local-router\runtime'
    $ownerPath = Join-Path $runtimeDirectory 'router.pid.json'

    $probe = [CodexManager.Installation.RouterRuntimeBindingProbe]::new()
    try {
        # 2. RuntimeDirectory: pinned (no rename/delete of it or any ancestor),
        # plain directories only, local fixed NTFS, unaliased final path.
        try { $runtimeIdentity = $probe.PinDirectory($runtimeDirectory) }
        catch { throw "runtime_binding_runtime_directory_refused: $(Get-RouterBindingMessage $_)" }

        # 3. Owner record inside the pinned directory. A historical lifecycle
        # state is never consulted: only a live, verified process counts.
        $owner = Read-RouterBindingOwner $ownerPath

        # 4. The process: the handle is held from here on, so the PID cannot be
        # reused underneath the remaining checks.
        $opened = $probe.OpenHostProcess($owner.pid)
        if ($opened -ceq 'absent') { throw 'runtime_binding_process_absent' }
        if ($opened -cne 'opened') { throw "runtime_binding_process_identity_unverifiable: $opened" }
        try { $ticks = $probe.ProcessCreationUtcTicks(); $state = $probe.ProcessState() }
        catch { throw "runtime_binding_process_identity_unverifiable: $(Get-RouterBindingMessage $_)" }
        if ($ticks -ne $owner.ticks -or (Get-RouterRuntimeFingerprint $owner.pid $ticks) -cne $owner.fingerprint) { throw 'runtime_binding_process_identity_mismatch' }
        if ($state -cne 'running') { throw 'runtime_binding_process_exited' }

        # 5. Host binary: pinned without write/delete sharing, content equal to
        # the composed entry, identity equal to the pre-start BIND1 identity. A
        # byte-identical replacement has a new identity and is refused.
        try { $entryIdentity = $probe.PinFile($entryPath, [long]$entry[0].size, [string]$entry[0].sha256) }
        catch { throw "runtime_binding_host_entry_refused: $(Get-RouterBindingMessage $_)" }
        if ($entryIdentity -cne $ExpectedHostEntryIdentity) { throw 'runtime_binding_host_entry_identity_changed' }
        $hostFiles = @(
            foreach ($file in $core.owned_host) {
                $full = [IO.Path]::GetFullPath((Join-Path $installRootPath ([string]$file.path).Replace('/', '\')))
                if ([string]$file.path -ceq 'router-host/Router.Host.exe') { $identity = $entryIdentity }
                else {
                    try { $identity = $probe.PinFile($full, [long]$file.size, [string]$file.sha256) }
                    catch { throw "runtime_binding_host_file_refused: $(Get-RouterBindingMessage $_)" }
                }
                [pscustomobject]@{ path = [string]$file.path; full_path = $full; size = [long]$file.size; sha256 = [string]$file.sha256; file_identity = $identity }
            }
        )

        # 6. The process image is NOW named exactly the pinned entry file. While
        # pinned, that name cannot move to another file, so the process maps it.
        try { $image = $probe.ProcessImagePath() }
        catch { throw "runtime_binding_process_image_unreadable: $(Get-RouterBindingMessage $_)" }
        if (-not [string]::Equals($image, $entryPath, [StringComparison]::OrdinalIgnoreCase)) { throw 'runtime_binding_process_image_not_installation_host' }

        # 7. The PR10A startup gate of exactly this runtime directory identity is
        # held (only a Host holds it, for its whole lifetime).
        try { $gate = [CodexManager.Installation.RouterRuntimeBindingProbe]::StartupGatePresent($runtimeIdentity) }
        catch { throw "runtime_binding_gate_unverifiable: $(Get-RouterBindingMessage $_)" }
        if (-not $gate) { throw 'runtime_binding_runtime_gate_not_held' }

        if ($null -ne $script:TestHookBeforeFinalCheck) { & $script:TestHookBeforeFinalCheck }

        # 8. Final consistency: nothing observed above may have changed, and a
        # process that exited meanwhile is never trusted. The exit is decided
        # first: an exited process can no longer report its image, and that
        # must read as an exit, not as a lookup failure.
        try { $finalState = $probe.ProcessState() }
        catch { throw "runtime_binding_process_identity_unverifiable: $(Get-RouterBindingMessage $_)" }
        if ($finalState -cne 'running') { throw 'runtime_binding_process_exited_during_verification' }
        try { $finalTicks = $probe.ProcessCreationUtcTicks(); $finalImage = $probe.ProcessImagePath() }
        catch { throw "runtime_binding_process_identity_unverifiable: $(Get-RouterBindingMessage $_)" }
        if ($finalTicks -ne $ticks -or -not [string]::Equals($finalImage, $entryPath, [StringComparison]::OrdinalIgnoreCase)) { throw 'runtime_binding_process_identity_changed_during_verification' }
        try { $ownerAgain = [CodexManager.Installation.RouterRuntimeBindingProbe]::ReadRecord($ownerPath, 65536) }
        catch { throw 'runtime_binding_owner_record_changed_during_verification' }
        if ([Convert]::ToBase64String($ownerAgain) -cne [Convert]::ToBase64String($owner.bytes)) { throw 'runtime_binding_owner_record_changed_during_verification' }
        if (-not [CodexManager.Installation.RouterRuntimeBindingProbe]::StartupGatePresent($runtimeIdentity)) { throw 'runtime_binding_runtime_gate_released_during_verification' }
        try { $probe.VerifyPinsUnchanged() } catch { throw "runtime_binding_pinned_path_changed_during_verification: $(Get-RouterBindingMessage $_)" }
        if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($core.ownership_path)) -cne [Convert]::ToBase64String($core.ownership_bytes)) { throw 'runtime_binding_ownership_changed_during_verification' }
        $observedAt = [DateTimeOffset]::UtcNow.ToString('o')
    }
    finally { $probe.Dispose() }

    $sha = [Security.Cryptography.SHA256]::Create()
    try { $ownerSha256 = ([BitConverter]::ToString($sha.ComputeHash($owner.bytes))).Replace('-', '').ToLowerInvariant() } finally { $sha.Dispose() }
    return [pscustomobject]@{
        schema_version = 1
        kind = 'codex-multimodel-manager/runtime-binding'
        verified = $true
        observed_at_utc = $observedAt
        point_in_time = $true
        installation_id = $ExpectedInstallationId.ToString('D')
        install_root = $installRootPath
        composition_sha256 = $ExpectedCompositionSha256
        ownership_manifest_sha256 = $core.ownership_sha256
        version = [string]$core.composition.release.version
        source_commit = [string]$core.composition.release.source_commit
        host_entry = @($hostFiles | Where-Object { $_.path -ceq 'router-host/Router.Host.exe' })[0]
        host_files = $hostFiles
        host_file_check = 'shared_read_pinned_no_write_no_delete'
        runtime_directory = $runtimeDirectory
        runtime_directory_identity = $runtimeIdentity
        startup_gate_held = $true
        owner_record_sha256 = $ownerSha256
        process = [pscustomobject]@{ pid = $owner.pid; process_start_ticks = $ticks; process_fingerprint = $owner.fingerprint; image_path = $image; observed = 'running' }
        # Explicit non-authority: a binding is evidence of a moment only.
        stop_proof = $false
        lease_granted = $false
        uninstall_permitted = $false
        upgrade_permitted = $false
        rollback_permitted = $false
        execution_permitted = $false
    }
}

Export-ModuleMember -Function Get-RouterVerifiedRuntimeBinding
