param([string]$RepositoryRoot = (Get-Location).Path)
# LR15-UPGRADE-PREFLIGHT-01: two real win-x64 releases, no Host execution.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64') {
    throw 'Upgrade preflight validation requires Windows x64'
}
$scripts = Join-Path (Resolve-Path -LiteralPath $RepositoryRoot).Path 'installer/scripts'
$module = Import-Module (Join-Path $scripts 'router-upgrade-preflight.psm1') -PassThru
Import-Module (Join-Path $scripts 'router-install-ownership.psm1')
Import-Module (Join-Path $scripts 'router-host-release.psm1')
Import-Module (Join-Path $scripts 'router-release-composition.psm1')
$pwsh = (Get-Process -Id $PID).Path
Import-Module (Join-Path $PSScriptRoot 'upgrade-preflight/UpgradePreflightGate.psm1')
$records = [Collections.Generic.List[string]]::new()
$timer = [Diagnostics.Stopwatch]::StartNew()
function Confirm-Check([string]$Id, [bool]$Condition, [string]$Actual = 'check', [string]$Reason = '-', [int]$Line = 0) {
    if (!$Line) { $Line = $MyInvocation.ScriptLineNumber }
    if (!$Condition) { throw "FAIL $Id at line $Line" }
    $row = "PASS  $Id`t$Actual`t$Reason`t$Line"
    $script:records.Add($row)
    Write-Host $row
}
function Invoke-WithHome([AllowNull()]$Value, [scriptblock]$Body) {
    $prior = $env:CODEX_HOME
    try {
        if ($null -eq $Value) { Remove-Item Env:CODEX_HOME -ErrorAction SilentlyContinue }
        else { $env:CODEX_HOME = $Value }
        & $Body
    } finally { $env:CODEX_HOME = $prior }
}
function New-FixtureDirectory([string]$Name) {
    return (New-Item -ItemType Directory -Path (Join-Path $temp $Name)).FullName
}
function Get-Digest([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
function New-VersionFixture([string]$Version) {
    $hostPackage = New-RouterHostRelease -SourceRoot $clone -SourceCommit $commit -OutputRoot (New-FixtureDirectory "h$Version") -Version $Version
    $output = New-FixtureDirectory "s$Version"
    $builder = Join-Path $scripts 'build-release-package.ps1'
    $null = & $pwsh -NoLogo -NoProfile -NonInteractive -File $builder -SourceRoot $clone -OutputRoot $output -Version $Version -Include 'installer/ONE_CLICK_SETUP.cmd'
    if ($LASTEXITCODE) { throw 'PR6 source build failed' }
    $source = (Get-ChildItem -LiteralPath $output -Directory | Select-Object -First 1).FullName
    $manifest = Join-Path $source 'release-manifest.json'
    $params = @{
        SourcePackageRoot = $source
        ExpectedSourcePackageSha256 = (Get-Content -Raw -LiteralPath $manifest | ConvertFrom-Json).package_sha256
        ExpectedSourceManifestSha256 = Get-Digest $manifest
        HostReleaseRoot = $hostPackage.release_root
        ExpectedHostManifestSha256 = $hostPackage.manifest_sha256
        ExpectedHostPackageSha256 = $hostPackage.package_sha256
        Version = $Version; SourceCommit = $commit; OutputRoot = New-FixtureDirectory "c$Version"
    }
    return New-RouterReleaseComposition @params
}
function Get-Inventory {
    foreach ($dir in $watched) {
        foreach ($item in @(Get-Item -Force -LiteralPath $dir) + @(Get-ChildItem -Force -LiteralPath $dir -Recurse | Sort-Object FullName)) {
            # Query live timestamps. Parent enumeration can cache a stale directory timestamp on NTFS.
            $hash = if ($item.PSIsContainer) { '-' } else { Get-Digest $item.FullName }
            "$($item.FullName)|$($item.Attributes)|$([IO.File]::GetLastWriteTimeUtc($item.FullName).Ticks)|$hash"
        }
    }
}

function Confirm-Observation($Id, $value, $Reason, $Line) {
    $json = $value | ConvertTo-Json -Compress
    $ok = [string]::Equals($value.reason, $Reason, [StringComparison]::Ordinal) -and $value.passed -eq ($Reason -ceq 'eligible') -and
        $value.passed -is [bool] -and $value.revalidation_required -eq $true -and -not $value.stop_proof -and -not $value.lease_granted -and
        -not ($value.install_permitted -or $value.uninstall_permitted -or $value.upgrade_permitted -or
              $value.rollback_permitted -or $value.execution_permitted) -and
        $json -notmatch '([a-z]:|[\\/]|[a-f0-9]{40}|sentinel)'
    $actual = if ($value.passed) { 'allow' } else { 'deny' }
    foreach ($key in 'stop_proof','lease_granted','install_permitted','uninstall_permitted','upgrade_permitted','rollback_permitted','execution_permitted') {
        $ok = $ok -and $value.$key -is [bool] -and !$value.$key
    }
    Confirm-Check $Id $ok $actual $value.reason $Line
}
function Confirm-Result([string]$Id, [string]$Reason, [hashtable]$Changes = @{}, [int]$Line = 0) {
    if (!$Line) { $Line = $MyInvocation.ScriptLineNumber }
    $q = $request.Clone()
    foreach ($k in $Changes.Keys) { $q[$k] = $Changes[$k] }
    # Only the private observer receives a synthetic default home.
    $value = & $module { param($argsTable,$profileDir) Get-PreflightObservation $argsTable $profileDir } $q $defaultDir
    Confirm-Observation $Id $value $Reason $Line
    return $value
}
function Confirm-Public([string]$Id, [string]$Reason, [hashtable]$Arguments) {
    Confirm-Observation $Id (Get-RouterUpgradePreflight @Arguments) $Reason $MyInvocation.ScriptLineNumber
}

$base = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())
for ($part = [IO.DirectoryInfo]::new($base); $part; $part = $part.Parent) {
    if (-not $part.Exists -or ($part.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unsafe fixture ancestor' }
}
$temp = [IO.Directory]::CreateTempSubdirectory('lr15-up-').FullName
$savedHome = $env:CODEX_HOME
$complete = $false
try {
    $defaultDir = New-FixtureDirectory '.codex'
    $custom = New-FixtureDirectory 'custom user'
    $env:CODEX_HOME = $custom
    $store = New-FixtureDirectory 'trusted'
    $targetParent = New-FixtureDirectory 'next'
    $target = Join-Path $targetParent 'install'
    foreach ($dir in $defaultDir,$custom) {
        [IO.File]::WriteAllText((Join-Path $dir 'config.toml'), '# synthetic sentinel')
    }
    $runtime = [IO.Directory]::CreateDirectory((Join-Path $custom 'multimodel-manager\local-router\runtime')).FullName
    $clone = Join-Path $temp 'src'
    & git -c advice.detachedHead=false clone --no-hardlinks --quiet $RepositoryRoot $clone
    if ($LASTEXITCODE) { throw 'Temporary clone failed' }
    $commit = (& git -C $clone rev-parse HEAD).Trim()
    $old = New-VersionFixture '1.9.0'
    $new = New-VersionFixture '1.10.0'
    $install = Join-Path $temp 'installed'
    $receipt = Install-RouterOwnedPackage -PackageRoot $old.composition_root -InstallRoot $install -ExpectedPackageSha256 $old.composition_sha256
    $request = @{
        Mode = 'Upgrade'; InstallRoot = $install; TargetRoot = $target; ExpectedInstallationId = $receipt.installation_id
        CompositionRoot = $old.composition_root; ExpectedCompositionSha256 = $old.composition_sha256
        CandidateRoot = $new.composition_root; ExpectedCandidateSha256 = $new.composition_sha256
        ExpectedCandidateVersion = '1.10.0'; ExpectedCandidateSourceCommit = $commit
        CodexHome = $custom; TrustedDigestStore = $store
    }
    $watched = @($install,$old.composition_root,$new.composition_root,$custom,$defaultDir,$store,$targetParent)
    $upgradeRequest = $request.Clone()
    $baseline = @(Get-Inventory)
    $first = Confirm-Result 'upgrade' eligible
    Confirm-Check 'identities' ($first.current_version -ceq '1.9.0' -and $first.candidate_version -ceq '1.10.0' -and
        $first.current_identity_verified -and $first.candidate_identity_verified -and $first.isolation_verified)
    $again = Confirm-Result 'repeat' eligible
    Confirm-Check 'stable' (($first | ConvertTo-Json) -ceq ($again | ConvertTo-Json))
    $null = Confirm-Result 'rollback-up' wrong_direction @{ Mode = 'Rollback' }
    $null = Confirm-Result 'current-digest' current_identity_unverified @{ ExpectedCompositionSha256 = ('0' * 64) }
    $null = Confirm-Result 'current-id' current_identity_unverified @{ ExpectedInstallationId = [guid]::NewGuid().ToString('D') }
    $null = Confirm-Result 'candidate-digest' candidate_integrity_unverified @{ ExpectedCandidateSha256 = ('0' * 64) }
    $null = Confirm-Result 'candidate-commit' candidate_identity_mismatch @{ ExpectedCandidateSourceCommit = ('0' * 40) }
    $null = Confirm-Result 'pin-missing' external_identity_required @{ ExpectedCandidateSha256 = '' }
    $null = Confirm-Result 'original-swapped' current_identity_unverified @{
        CompositionRoot = $new.composition_root; ExpectedCompositionSha256 = $new.composition_sha256
        CandidateRoot = $old.composition_root; ExpectedCandidateSha256 = $old.composition_sha256
    }
    $null = Confirm-Result 'store-absent' digest_store_unavailable @{ TrustedDigestStore = (Join-Path $temp 'missing') }
    $null = Confirm-Result 'version-zero' invalid_version @{ ExpectedCandidateVersion = '01.1.0' }
    $null = Confirm-Result 'version-short' invalid_version @{ ExpectedCandidateVersion = '1.1' }
    $null = Confirm-Result 'version-suffix' invalid_version @{ ExpectedCandidateVersion = '1.0.0-beta' }
    $null = Confirm-Result 'version-limit' invalid_version @{ ExpectedCandidateVersion = '1.65535.0' }
    $null = Confirm-Result 'version-overflow' invalid_version @{ ExpectedCandidateVersion = '999999999999999999999999.0.0' }
    $null = Confirm-Result 'overlap-install' isolation_unverified @{ TargetRoot = (Join-Path $install 'next') }
    $null = Confirm-Result 'overlap-original' isolation_unverified @{ TargetRoot = (Join-Path $old.composition_root 'next') }
    $null = Confirm-Result 'overlap-candidate' isolation_unverified @{ TargetRoot = (Join-Path $new.composition_root 'next') }
    $null = Confirm-Result 'overlap-store' isolation_unverified @{ TargetRoot = (Join-Path $store 'next') }
    $null = Confirm-Result 'overlap-runtime' isolation_unverified @{ TargetRoot = (Join-Path $runtime 'next') }
    $null = Confirm-Result 'overlap-default' isolation_unverified @{ TargetRoot = (Join-Path $defaultDir 'next') }
    $null = Confirm-Result 'overlap-custom' isolation_unverified @{ TargetRoot = (Join-Path $custom 'next') }
    $null = Confirm-Result 'explicit-install' isolation_unverified @{ CodexHome = $install }
    try {
        $env:CODEX_HOME = $store
        $null = Confirm-Result 'inherited-store' isolation_unverified
    } finally { $env:CODEX_HOME = $custom }
    $null = Confirm-Result 'explicit-empty' isolation_unverified @{ CodexHome = '' }
    $null = Confirm-Result 'target-exists' target_exists @{ TargetRoot = $targetParent }
    $null = Confirm-Result 'target-parent' target_parent_missing @{ TargetRoot = (Join-Path $temp 'absent\child') }
    $null = Confirm-Result 'path-relative' isolation_unverified @{ TargetRoot = 'relative' }
    $null = Confirm-Result 'path-dot' isolation_unverified @{ TargetRoot = "$target." }
    $null = Confirm-Result 'path-stream' isolation_unverified @{ TargetRoot = ($target + ':stream') }
    $null = Confirm-Result 'path-traversal' isolation_unverified @{ TargetRoot = "$targetParent\..\other" }
    $null = Confirm-Result 'path-device' isolation_unverified @{ TargetRoot = "$targetParent\CON.txt" }
    $null = Confirm-Result 'path-short' isolation_unverified @{ TargetRoot = "$targetParent\OTHER~1" }
    Confirm-Check 'inventory' (-not (Compare-Object $baseline @(Get-Inventory)))

    $junction = Join-Path $temp 'alias'
    $null = New-Item -ItemType Junction -Path $junction -Target $custom
    try { $null = Confirm-Result 'junction' isolation_unverified @{ TargetRoot = (Join-Path $junction 'empty') } }
    finally { [IO.Directory]::Delete($junction) }

    $record = Join-Path $store "router-uninstall-$($receipt.installation_id).digest.json"
    $progress = Join-Path $install 'router-uninstall-progress.json'
    $owner = Join-Path $runtime 'router.pid.json'
    $endpoint = Join-Path $runtime 'router.control.json'
    $state = Join-Path $runtime 'router.state.json'
    function Invoke-WithRecord($Path, [scriptblock]$Checks) {
        [IO.File]::WriteAllText($Path, '{"synthetic":true}')
        try {
            $before = @(Get-Inventory)
            & $Checks
        } finally { [IO.File]::Delete($Path) }
    }
    Invoke-WithRecord $record {
        $null = Confirm-Result 'record-digest' uninstall_digest_present
        Confirm-Check 'keep-digest' (-not (Compare-Object $before @(Get-Inventory)))
    }
    Invoke-WithRecord "$record.orphan.tmp" {
        $null = Confirm-Result 'record-orphan' uninstall_digest_present
        Confirm-Check 'keep-orphan' (-not (Compare-Object $before @(Get-Inventory)))
    }
    Invoke-WithRecord $progress {
        $null = Confirm-Result 'record-progress' uninstall_progress_present
        Confirm-Check 'keep-progress' (-not (Compare-Object $before @(Get-Inventory)))
    }
    Invoke-WithRecord $owner {
        $null = Confirm-Result 'record-owner' runtime_record_present
        Confirm-Check 'keep-owner' (-not (Compare-Object $before @(Get-Inventory)))
    }
    Invoke-WithRecord $endpoint {
        $null = Confirm-Result 'record-control' runtime_record_present
        Confirm-Check 'keep-control' (-not (Compare-Object $before @(Get-Inventory)))
    }
    Invoke-WithRecord $state {
        $null = Confirm-Result 'record-state' runtime_record_present
        Confirm-Check 'keep-state' (-not (Compare-Object $before @(Get-Inventory)))
    }
    $probe = [CodexManager.Installation.RouterRuntimeBindingProbe]::new()
    try { $gateName = [CodexManager.Installation.RouterRuntimeBindingProbe]::StartupGateName($probe.PinDirectory($runtime)) }
    finally { $probe.Dispose() }
    $created = $false
    $gate = [Threading.Mutex]::new($true, $gateName, [ref]$created)
    try {
        if (-not $created) { throw 'Fixture gate collision' }
        $null = Confirm-Result 'owned-gate' runtime_gate_held
    } finally {
        if ($created) { $gate.ReleaseMutex() }
        $gate.Dispose()
    }

    $entry = Join-Path $install 'router-host\Router.Host.exe'
    $alias = Join-Path $temp 'linked-entry'
    $null = New-Item -ItemType HardLink -Path $alias -Target $entry
    try { $null = Confirm-Result 'hardlink' current_identity_unverified }
    finally { [IO.File]::Delete($alias) }
    $held = [IO.File]::Open($entry, 'Open', 'Read', 'None')
    try {
        $null = Confirm-Result 'locked' current_identity_unverified
    } finally { $held.Dispose() }
    $bytes = [IO.File]::ReadAllBytes($entry)
    try {
        [IO.File]::Delete($entry)
        $null = Confirm-Result 'host-missing' current_identity_unverified
        [IO.File]::WriteAllText($entry, 'tamper')
        $null = Confirm-Result 'host-tamper' current_identity_unverified
    } finally { [IO.File]::WriteAllBytes($entry, $bytes) }

    $ledger = Join-Path $new.composition_root 'release-composition.json'
    $original = [IO.File]::ReadAllText($ledger)
    function Confirm-AlteredLedger($Id, $field) {
        $bad = $original | ConvertFrom-Json
        $bad.$field = if ($field -eq 'source_commit') { '0' * 40 } else { 'unsupported' }
        try {
            [IO.File]::WriteAllText($ledger, ($bad | ConvertTo-Json -Depth 10 -Compress))
            # Deliberately pin these invalid bytes so the inner verifier must reject them.
            $null = Confirm-Result $Id candidate_integrity_unverified @{ ExpectedCandidateSha256 = Get-Digest $ledger } $MyInvocation.ScriptLineNumber
        } finally { [IO.File]::WriteAllText($ledger, $original) }
    }
    Confirm-AlteredLedger 'platform' 'target_runtime'
    Confirm-AlteredLedger 'product' 'product'
    Confirm-AlteredLedger 'source' 'source_commit'
    $dll = Join-Path $new.composition_root 'router-host\Router.Host.dll'
    $bytes = [IO.File]::ReadAllBytes($dll)
    try {
        [IO.File]::WriteAllText($dll, 'tamper')
        $null = Confirm-Result 'candidate-tamper' candidate_integrity_unverified
    } finally { [IO.File]::WriteAllBytes($dll, $bytes) }

    $same = Join-Path $temp 'same'
    Copy-Item -LiteralPath $old.composition_root -Destination $same -Recurse
    $null = Confirm-Result 'equal' same_version @{
        CandidateRoot = $same; ExpectedCandidateSha256 = $old.composition_sha256; ExpectedCandidateVersion = '1.9.0'
    }
    $secondRoot = Join-Path $temp 'installed-new'
    $second = Install-RouterOwnedPackage -PackageRoot $new.composition_root -InstallRoot $secondRoot -ExpectedPackageSha256 $new.composition_sha256
    $request.InstallRoot = $secondRoot
    $request.ExpectedInstallationId = $second.installation_id
    $request.CompositionRoot = $new.composition_root
    $request.ExpectedCompositionSha256 = $new.composition_sha256
    $request.CandidateRoot = $old.composition_root
    $request.ExpectedCandidateSha256 = $old.composition_sha256
    $request.ExpectedCandidateVersion = '1.9.0'
    $watched += $secondRoot
    $baseline = @(Get-Inventory)
    $null = Confirm-Result 'upgrade-down' wrong_direction
    $request.Mode = 'Rollback'
    $null = Confirm-Result 'rollback-version' candidate_identity_mismatch @{ ExpectedCandidateVersion = '1.8.0' }
    $null = Confirm-Result 'rollback-no-proof' rollback_approval_unavailable
    Confirm-Check 'rollback-unchanged' (-not (Compare-Object $baseline @(Get-Inventory)))
    Confirm-Check 'target-absent' ($env:CODEX_HOME -ceq $custom -and -not (Test-Path -LiteralPath $target))
    Confirm-Public 'public-mode' invalid_mode @{ Mode = 'Invalid' }
    $request.CodexHome = $secondRoot
    Confirm-Public 'public-home' isolation_unverified $request

    $request = $upgradeRequest
    $shy = [char]0xAD
    $null = Confirm-Result 'mode-empty' invalid_mode @{ Mode = '' }
    $null = Confirm-Result 'mode-case' invalid_mode @{ Mode = 'upgrade' }
    $null = Confirm-Result 'mode-mixed' invalid_mode @{ Mode = 'RollBack' }
    $null = Confirm-Result 'mode-space' invalid_mode @{ Mode = 'Upgrade ' }
    $null = Confirm-Result 'mode-soft-up' invalid_mode @{ Mode = "Up${shy}grade" }
    $null = Confirm-Result 'mode-soft-back' invalid_mode @{ Mode = "Roll${shy}back" }

    $guid = $request.ExpectedInstallationId.ToString()
    $null = Confirm-Result 'id-blank' external_identity_required @{ ExpectedInstallationId = '' }
    $null = Confirm-Result 'id-zero' external_identity_required @{ ExpectedInstallationId = [guid]::Empty.ToString('D') }
    $null = Confirm-Result 'id-braces' external_identity_required @{ ExpectedInstallationId = "{$guid}" }
    $null = Confirm-Result 'id-compact' external_identity_required @{ ExpectedInstallationId = $guid.Replace('-','') }
    $null = Confirm-Result 'id-padded' external_identity_required @{ ExpectedInstallationId = " $guid " }
    $null = Confirm-Result 'id-nonhex' external_identity_required @{ ExpectedInstallationId = 'z' + $guid.Substring(1) }

    $null = Confirm-Result 'id-hex-prefix' external_identity_required @{ ExpectedInstallationId = '0x345678-1234-1234-1234-123456789abc' }
    $null = Confirm-Result 'id-leading-plus' external_identity_required @{ ExpectedInstallationId = '+2345678-1234-1234-1234-123456789abc' }
    Invoke-WithHome $defaultDir {
        $null = Confirm-Result 'homes-same' eligible @{ CodexHome = $defaultDir.ToUpperInvariant(); ExpectedInstallationId = $guid.ToUpperInvariant() }
    }
    Invoke-WithHome $install {
        $null = Confirm-Result 'homes-distinct' isolation_unverified @{ CodexHome = (Join-Path $temp "instal${shy}led") }
    }
    $null = Confirm-Result 'home-parent' isolation_unverified @{ CodexHome = (Join-Path $defaultDir 'extra') }
    $request.Remove('CodexHome')
    try {
        Invoke-WithHome $new.composition_root {
            $null = Confirm-Result 'home-inherited-only' isolation_unverified
        }
        Invoke-WithHome $null {
            $null = Confirm-Result 'home-absent' eligible
        }
        Invoke-WithHome 'relative' {
            $null = Confirm-Result 'home-relative' isolation_unverified
        }
    } finally { $request.CodexHome = $custom }
    $null = New-Item -ItemType Junction -Path $junction -Target $custom
    try {
        $null = Confirm-Result 'ancestor-junction' isolation_unverified @{ TargetRoot = (Join-Path $junction 'missing\next') }
        $null = Confirm-Result 'ancestor-plain' target_parent_missing @{ TargetRoot = (Join-Path $targetParent 'missing\deeper\next') }
        Invoke-WithHome (Join-Path $junction 'missing') {
            $null = Confirm-Result 'home-junction' isolation_unverified
        }
    } finally { [IO.Directory]::Delete($junction) }
    $occupied = Join-Path $temp 'occupied'
    [IO.File]::WriteAllText($occupied, 'sentinel')
    $null = Confirm-Result 'target-file' isolation_unverified @{ TargetRoot = $occupied }
    $unowned = [Threading.Mutex]::new($false, $gateName, [ref]$created)
    try {
        if (!$created) { throw 'Fixture gate collision' }
        $null = Confirm-Result 'gate-unowned' runtime_gate_unowned
    } finally { $unowned.Dispose() }

    # Cause a real file-open exception. Verify the stable response and release of directory pins.
    $held = [IO.File]::Open($entry, 'Open', 'Read', 'None')
    try {
        $observations = @(1..2 | ForEach-Object {
            & $module { param($argsTable,$profileDir) Get-PreflightObservation $argsTable $profileDir } $request $defaultDir
        })
        $json = $observations[0] | ConvertTo-Json -Compress
        Confirm-Check 'error-redaction' ($observations.Count -eq 2 -and !$observations[0].passed -and
            $observations[0].reason -ceq 'current_identity_unverified' -and
            $json -ceq ($observations[1] | ConvertTo-Json -Compress) -and
            $json -notmatch '([a-z]:|[\\/]|[a-f0-9]{40}|sentinel|exception|Router.Host)' -and !$json.Contains($guid))
    } finally { $held.Dispose() }
    $moved = Join-Path $temp 'renamed-store'
    if ((Resolve-Path -LiteralPath $store).ProviderPath -cne (Join-Path $temp 'trusted') -or
        (Get-Item -LiteralPath $store).LinkType -or [IO.Path]::GetDirectoryName($moved) -cne $temp) { throw 'Fixture path drift' }
    [IO.Directory]::Move($store, $moved)
    try { Confirm-Check 'error-unpin' ([IO.Directory]::Exists($moved) -and ![IO.Directory]::Exists($store)) }
    finally { [IO.Directory]::Move($moved, $store) }
    $caught = $false
    try { Invoke-WithHome $defaultDir { [IO.File]::OpenRead((Join-Path $temp 'absent-input')) } }
    catch [IO.FileNotFoundException] { $caught = $true }
    Confirm-Check 'environment-error' ($caught -and $env:CODEX_HOME -ceq $custom)
    $complete = $true
} finally {
    $env:CODEX_HOME = $savedHome
    if ($complete -and (Resolve-Path -LiteralPath $temp).ProviderPath -ceq $temp -and
        [IO.Path]::GetDirectoryName($temp) -ceq $base -and [IO.Path]::GetFileName($temp).StartsWith('lr15-up-') -and
        -not ((Get-Item -LiteralPath $temp -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $temp -Recurse -Force
    }
}

Confirm-Check 'environment-normal' ([string]::Equals($env:CODEX_HOME, $savedHome, [StringComparison]::Ordinal))
$summary = "UPGRADE_PREFLIGHT_SUMMARY PASS=$($records.Count) FAIL=0 publishes=2 switches=0 seconds=$([int]$timer.Elapsed.TotalSeconds)"
$null = Assert-UpgradePreflightRecords (($records -join "`n") + "`n$summary`n")
Write-Host $summary
