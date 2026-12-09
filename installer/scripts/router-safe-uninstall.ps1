# LR15-PR8: loaded privately by the ownership module; no automatic invocation.
if (-not ('CodexManager.Installation.WindowsOwnedFile' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot 'router-uninstall-safety.cs')
}

function Get-RouterRemovalIdentity([string]$Path, [long]$Size, [string]$Hash) {
    [CodexManager.Installation.WindowsOwnedFile]::Snapshot($Path, $Size, $Hash)
}
function Remove-RouterVerifiedFile([string]$Path, [long]$Size, [string]$Hash, [string]$Identity, $Lease) {
    [CodexManager.Installation.WindowsOwnedFile]::Delete($Path, $Size, $Hash, $Identity, $Lease)
}
function Get-RouterTextDigest([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}
function Read-RouterProgressText([IO.FileStream]$Stream) {
    $Stream.Position = 0
    $reader = [IO.StreamReader]::new($Stream, [Text.UTF8Encoding]::new($false, $true), $true, 4096, $true)
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}
function Write-RouterProgress([IO.FileStream]$Stream, $Progress) {
    $text = $Progress | ConvertTo-Json -Depth 12 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($text)
    $Stream.Position = 0
    $Stream.SetLength(0)
    $Stream.Write($bytes, 0, $bytes.Length)
    $Stream.Flush($true)
    return Get-RouterTextDigest $text
}
function Test-RouterContainedPath([string]$Root, [string]$Other) {
    # Containment is used ONLY to refuse self-hosted execution/source deletion,
    # never to grant deletion authority. Authority remains the exact ledger.
    $relative = [IO.Path]::GetRelativePath($Root, [IO.Path]::GetFullPath($Other))
    return ($relative -eq '.' -or (-not [IO.Path]::IsPathRooted($relative) -and
        $relative -ne '..' -and -not $relative.StartsWith('../') -and -not $relative.StartsWith('..\')))
}

function Uninstall-RouterOwnedPackage {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)][string]$PackageRoot,
        [Parameter(Mandatory)][string]$InstallRoot,
        [Parameter(Mandatory)][string]$ExpectedPackageSha256,
        [Parameter(Mandatory)][guid]$ExpectedInstallationId,
        [switch]$Execute,
        # Trusted lifecycle integration must hold a stop lease, not merely
        # assert a boolean or remember a PID. No default observer guesses safety.
        [object]$LifecycleGuard,
        # A retry/completed run requires the last externally retained digest.
        [string]$ExpectedProgressSha256 = '',
        # LR15-PR8-COMPOSITION-UNINSTALL: caller-owned directory OUTSIDE the installation
        # where the trusted progress digests of a composition uninstall are persisted.
        [string]$TrustedDigestStore = ''
    )
    $root = Assert-RouterPlainPath $InstallRoot
    if ($root -eq [IO.Path]::GetPathRoot($root) -or $root.StartsWith('\\') -or
        $root -match '(?i)(^|[\\/])\.codex([\\/]|$)') { throw 'Unsafe uninstall root' }
    # A composed release is uninstalled only through the explicit uninstall transaction;
    # the PR6 path below is unchanged and never sees a composition.
    if (Test-Path -LiteralPath (Join-Path (Assert-RouterPlainPath $PackageRoot) 'release-composition.json')) {
        return Invoke-RouterCompositionUninstall -Cmdlet $PSCmdlet -PackageRoot $PackageRoot -Root $root -ExpectedPackageSha256 $ExpectedPackageSha256 `
            -ExpectedInstallationId $ExpectedInstallationId -Execute ([bool]$Execute) -DryRunOnly ([bool]$WhatIfPreference) -LifecycleGuard $LifecycleGuard `
            -TrustedDigestStore $TrustedDigestStore -ExpectedProgressSha256 $ExpectedProgressSha256
    }
    if ($TrustedDigestStore) { throw 'TrustedDigestStore applies only to a composition uninstall' }
    $package = Get-RouterVerifiedPackage $PackageRoot $ExpectedPackageSha256
    if ((Test-RouterContainedPath $root $package.root) -or (Test-RouterContainedPath $root $PSScriptRoot)) {
        throw 'Trusted package and executor must remain outside the uninstall tree for recovery'
    }
    if (@($package.files | Where-Object { $_.path -ieq 'router-uninstall-progress.json' }).Count) { throw 'Package collides with reserved progress receipt' }
    $manifestPath = Join-Path $root $script:OwnershipFile
    $progressPath = Join-Path $root 'router-uninstall-progress.json'
    $null = Assert-RouterPlainPath $progressPath
    $stream = $null; $lease = $null; $progress = $null; $digest = ''
    try {
        $hasProgress = Test-Path -LiteralPath $progressPath
        if ($hasProgress) {
            if ($ExpectedProgressSha256 -cnotmatch '^[0-9a-f]{64}$') { throw 'Trusted progress digest required for recovery; no guessing' }
            $access = if ($Execute -and -not $WhatIfPreference) { [IO.FileAccess]::ReadWrite } else { [IO.FileAccess]::Read }
            $stream = [IO.FileStream]::new($progressPath, [IO.FileMode]::Open, $access, [IO.FileShare]::None)
            $text = Read-RouterProgressText $stream
            $digest = Get-RouterTextDigest $text
            if ($digest -cne $ExpectedProgressSha256) { throw 'Progress receipt changed or corrupted' }
            $progress = $text | ConvertFrom-Json
            Assert-RouterObjectFields $progress @('schema_version', 'install_root', 'installation_id', 'package_sha256', 'ownership_json', 'ownership_sha256', 'entries')
            foreach ($field in @('install_root', 'installation_id', 'package_sha256', 'ownership_json', 'ownership_sha256')) {
                if ($progress.$field -isnot [string]) { throw 'Invalid progress identity type' }
            }
            if ($progress.schema_version -ne 1 -or $progress.schema_version -isnot [long] -and $progress.schema_version -isnot [int] -or
                $progress.install_root -cne $root -or $progress.installation_id -cne $ExpectedInstallationId.ToString('D') -or
                $progress.package_sha256 -cne $ExpectedPackageSha256 -or
                (Get-RouterTextDigest $progress.ownership_json) -cne $progress.ownership_sha256) { throw 'Progress identity or ownership record mismatch' }
        }
        elseif ($ExpectedProgressSha256) { throw 'Expected recovery receipt missing' }
        else {
            $plan = Get-RouterOwnedRemovalPlan -PackageRoot $PackageRoot -InstallRoot $root -ExpectedPackageSha256 $ExpectedPackageSha256 -ExpectedInstallationId $ExpectedInstallationId
            $ownership = [IO.File]::ReadAllText($manifestPath)
            $progress = [pscustomobject]@{
                schema_version = 1; install_root = $root; installation_id = $ExpectedInstallationId.ToString('D')
                package_sha256 = $ExpectedPackageSha256; ownership_json = $ownership
                ownership_sha256 = Get-RouterTextDigest $ownership
                entries = @($package.files | ForEach-Object { [pscustomobject]@{ path = $_.path; state = 'ready'; identity = '' } }) + @([pscustomobject]@{ path = $script:OwnershipFile; state = 'ready'; identity = '' })
            }
        }

        $expectedPaths = @($package.files.path) + @($script:OwnershipFile)
        if ($progress.entries -isnot [array] -or $progress.entries.Count -ne $expectedPaths.Count) { throw 'Invalid progress ledger' }
        $missing = [Collections.Generic.List[string]]::new()
        $started = $false; $pendingSeen = $false
        for ($i = 0; $i -lt $expectedPaths.Count; $i++) {
            $entry = $progress.entries[$i]
            Assert-RouterObjectFields $entry @('path', 'state', 'identity')
            if ($entry.path -isnot [string] -or $entry.state -isnot [string] -or
                $entry.path -cne $expectedPaths[$i] -or $entry.state -cnotin @('ready', 'pending', 'done') -or $entry.identity -isnot [string]) { throw 'Invalid progress entry' }
            if ($hasProgress -and [string]::IsNullOrWhiteSpace($entry.identity)) { throw 'Missing original file identity' }
            if ($entry.state -eq 'done' -and $started) { throw 'Out-of-order progress' }
            if ($entry.state -eq 'pending') { if ($started -or $pendingSeen) { throw 'Multiple or misplaced pending entries' }; $pendingSeen = $true }
            if ($entry.state -ne 'done') { $started = $true }
            $file = Assert-RouterPlainPath (Join-Path $root $entry.path)
            $exists = Test-Path -LiteralPath $file
            if ($entry.state -eq 'done' -and $exists) { throw 'Deleted path reappeared; preserve and refuse' }
            if ($entry.state -in @('pending', 'done') -and -not $exists) { $missing.Add($entry.path) }
        }
        if (Test-Path -LiteralPath $manifestPath) {
            if ((Get-RouterTextDigest ([IO.File]::ReadAllText($manifestPath))) -cne $progress.ownership_sha256) { throw 'Ownership manifest changed' }
        }
        elseif ($script:OwnershipFile -cnotin $missing) { throw 'Ownership manifest unexpectedly missing' }
        # The schema-v1 manifest and verified package are checked anew, including
        # on recovery. Journal states allow only recorded absent paths, never
        # authorize deletion of a new/unowned path.
        $plan = Get-RouterOwnedRemovalPlanCore -PackageRoot $PackageRoot -InstallRoot $root -ExpectedPackageSha256 $ExpectedPackageSha256 -ExpectedInstallationId $ExpectedInstallationId -OwnershipJson $progress.ownership_json -MissingOwnedPaths @($missing)
        if (-not $Execute -or $WhatIfPreference) {
            return [pscustomobject]@{ status = 'DryRun'; execution_permitted = $false; plan = $plan; progress_sha256 = $digest }
        }
        if (-not ($LifecycleGuard -is [CodexManager.Installation.IRouterLifecycleGuard])) { throw 'Host stopped lease unavailable; lifecycle unknown' }
        $lease = $LifecycleGuard.AcquireStopped($root, $ExpectedInstallationId)
        if (-not ($lease -is [CodexManager.Installation.IStoppedRouterLease])) { throw 'Host stopped lease could not be verified' }
        $lease.AssertStopped()
        if (-not $PSCmdlet.ShouldProcess($root, 'Delete only verified owned files; preserve directories and user files')) {
            return [pscustomobject]@{ status = 'Declined'; execution_permitted = $false; plan = $plan; progress_sha256 = $digest }
        }
        if (-not $hasProgress) {
            foreach ($entry in $progress.entries) {
                $baseline = if ($entry.path -ceq $script:OwnershipFile) { [pscustomobject]@{ size = [Text.Encoding]::UTF8.GetByteCount($progress.ownership_json); sha256 = $progress.ownership_sha256 } } else { $package.files | Where-Object { $_.path -ceq $entry.path } }
                $entry.identity = Get-RouterRemovalIdentity (Join-Path $root $entry.path) $baseline.size $baseline.sha256
            }
            $null = Assert-RouterPlainPath $progressPath
            $stream = [IO.FileStream]::new($progressPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            $digest = Write-RouterProgress $stream $progress
        }
        foreach ($entry in $progress.entries) {
            if ($entry.state -eq 'done') { continue }
            $lease.AssertStopped()
            $null = @(Get-RouterTreeFiles $root)
            if ($digest -cne (Get-RouterTextDigest (Read-RouterProgressText $stream))) { throw 'Progress changed during execution' }
            if (Test-Path -LiteralPath $manifestPath) {
                if ((Get-RouterTextDigest ([IO.File]::ReadAllText($manifestPath))) -cne $progress.ownership_sha256) { throw 'Ownership changed during execution' }
            }
            elseif ($entry.path -cne $script:OwnershipFile) { throw 'Ownership lost before payload completion' }
            $file = Assert-RouterPlainPath (Join-Path $root $entry.path)
            if ($entry.state -eq 'pending' -and -not (Test-Path -LiteralPath $file)) {
                $entry.state = 'done'; $digest = Write-RouterProgress $stream $progress
                continue
            }
            $baseline = if ($entry.path -ceq $script:OwnershipFile) { [pscustomobject]@{ size = [Text.Encoding]::UTF8.GetByteCount($progress.ownership_json); sha256 = $progress.ownership_sha256 } } else { $package.files | Where-Object { $_.path -ceq $entry.path } }
            # Persist the intention BEFORE deleting; a crash between deletion and
            # completion leaves exactly one recoverable pending entry.
            $entry.state = 'pending'; $digest = Write-RouterProgress $stream $progress
            $lease.AssertStopped()
            $null = Assert-RouterPlainPath $file
            Remove-RouterVerifiedFile $file $baseline.size $baseline.sha256 $entry.identity $lease
            if (Test-Path -LiteralPath $file) { throw 'Deletion did not complete' }
            $entry.state = 'done'; $digest = Write-RouterProgress $stream $progress
        }
        return [pscustomobject]@{ status = 'Completed'; deleted_files = @($progress.entries.path); progress_path = $progressPath; progress_sha256 = $digest; preserved_directories = $true }
    }
    catch {
        # Corrupt/torn state fails closed. The caller must retain this digest
        # externally for a retry; reading an arbitrary journal and trusting its
        # own hash is not recovery authorization.
        if ($stream -and $progress) {
            try { $_.Exception.Data['progress_sha256'] = Get-RouterTextDigest (Read-RouterProgressText $stream); $_.Exception.Data['progress_path'] = $progressPath } catch { }
        }
        throw
    }
    finally {
        if ($stream) { $stream.Dispose() }
        if ($lease) { $lease.Dispose() }
    }
}

# LR15-PR8-COMPOSITION-UNINSTALL: composition uninstall through the explicit transaction.
# Authority comes only from the trusted guard's transaction (fresh BIND1 or the PR7/composition
# recovery chain, native exclusive handles, anchor-last order, per-entry authorization) and the
# trusted external digest store. Nothing in the package is executed; no directory is deleted.
function Invoke-RouterCompositionUninstall {
    param(
        $Cmdlet, [string]$PackageRoot, [string]$Root, [string]$ExpectedPackageSha256, [guid]$ExpectedInstallationId,
        [bool]$Execute, [bool]$DryRunOnly, $LifecycleGuard, [string]$TrustedDigestStore, [string]$ExpectedProgressSha256
    )
    $package = Get-RouterVerifiedComposition -CompositionRoot $PackageRoot -ExpectedCompositionSha256 $ExpectedPackageSha256
    if ((Test-RouterPathsOverlap $Root $package.root) -or (Test-RouterContainedPath $Root $PSScriptRoot)) {
        throw 'Trusted package and executor must remain outside the uninstall tree for recovery'
    }
    Assert-RouterTrustedExecutor @($Root)
    if (@($package.files | Where-Object { $_.path -ieq 'router-uninstall-progress.json' }).Count) { throw 'Package collides with reserved progress receipt' }
    $transactionType = 'CodexManager.Installation.WindowsUninstallTransaction' -as [type]
    if (-not $transactionType) { throw 'composition_uninstall_runtime_unavailable: import router-stopped-lease.psm1 first in a new session' }
    # The trusted digest store is the only source of progress authority: a bare digest
    # argument or the receipt's own hash is never accepted for a composition.
    if ($ExpectedProgressSha256) { throw 'composition_uninstall_digest_argument_refused: progress is authenticated only through the trusted digest store' }
    if (-not $TrustedDigestStore) { throw 'composition_uninstall_digest_store_required' }
    $store = Assert-RouterPlainPath $TrustedDigestStore
    if ($store -cne $TrustedDigestStore.TrimEnd([char[]]@('\', '/')) -or -not (Test-Path -LiteralPath $store -PathType Container)) { throw 'composition_uninstall_digest_store_invalid: an existing canonical directory is required' }
    if ((Test-RouterPathsOverlap $store $Root) -or (Test-RouterPathsOverlap $store $package.root) -or (Test-RouterPathsOverlap $store $PSScriptRoot)) {
        throw 'composition_uninstall_digest_store_inside_untrusted_tree'
    }
    $inspection = $transactionType::Inspect($Root, $ExpectedInstallationId, $ExpectedPackageSha256, $store)
    $plan = if ($inspection.Mode -ceq 'Fresh') {
        Get-RouterOwnedRemovalPlan -PackageRoot $PackageRoot -InstallRoot $Root -ExpectedPackageSha256 $ExpectedPackageSha256 -ExpectedInstallationId $ExpectedInstallationId
    }
    else {
        Get-RouterOwnedRemovalPlanCore -PackageRoot $PackageRoot -InstallRoot $Root -ExpectedPackageSha256 $ExpectedPackageSha256 -ExpectedInstallationId $ExpectedInstallationId `
            -OwnershipJson $inspection.OwnershipJson -MissingOwnedPaths @($inspection.MissingPaths)
    }
    if (-not $Execute -or $DryRunOnly) {
        return [pscustomobject]@{ status = 'DryRun'; execution_permitted = $false; plan = $plan; mode = $inspection.Mode; progress_sha256 = $inspection.ProgressSha256 }
    }
    if (-not ($LifecycleGuard -is [CodexManager.Installation.IRouterUninstallTransactionGuard])) { throw 'composition_uninstall_transaction_guard_required: a trusted uninstall transaction guard is required; a stopped lease alone cannot authorize continuous deletion' }
    $transaction = $LifecycleGuard.BeginUninstall($Root, $ExpectedInstallationId, $ExpectedPackageSha256, $store)
    try {
        if (-not ($transaction -is $transactionType) -or $transaction.State -cne 'Active') { throw 'composition_uninstall_transaction_unverified' }
        if (-not $Cmdlet.ShouldProcess($Root, 'Delete only verified owned files through the uninstall transaction; preserve directories and user files')) {
            return [pscustomobject]@{ status = 'Declined'; execution_permitted = $false; plan = $plan; mode = $transaction.Mode }
        }
        $result = $transaction.Execute()
        return [pscustomobject]@{
            status = $result.Status; mode = $transaction.Mode; deleted_files = @($result.DeletedFiles); recovered_absent_files = @($result.RecoveredAbsentFiles)
            reappeared_paths = @($result.ReappearedPaths); progress_path = $result.ProgressPath; progress_sha256 = $result.ProgressSha256
            transaction_id = $result.TransactionId; digest_record_path = $result.DigestRecordPath; final_sequence = $result.FinalSequence
            acquire_ms = $result.AcquireMilliseconds; execute_ms = $result.ExecuteMilliseconds; max_delete_ms = $result.MaxDeleteMilliseconds
            average_delete_ms = $result.AverageDeleteMilliseconds; start_exclusion = $result.StartExclusion; preserved_directories = $true
        }
    }
    finally { $transaction.Dispose() }
}
