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
$passes = 0
$timer = [Diagnostics.Stopwatch]::StartNew()
function Confirm-Check([bool]$Condition, [string]$Name) {
    if (-not $Condition) { throw "FAIL $Name" }
    $script:passes++
    Write-Host "PASS  $Name"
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

function Confirm-Result([string]$Label, [string]$Reason, [hashtable]$Changes = @{}) {
    $q = $request.Clone()
    foreach ($k in $Changes.Keys) { $q[$k] = $Changes[$k] }
    # Only the private core receives a synthetic default. The public API cannot override it.
    $value = & $module { param($argsTable,$profileDir) Get-PreflightObservation $argsTable $profileDir } $q $defaultDir
    $json = $value | ConvertTo-Json -Compress
    $ok = $value.reason -ceq $Reason -and $value.passed -eq ($Reason -ceq 'eligible') -and
        $value.revalidation_required -and -not $value.stop_proof -and -not $value.lease_granted -and
        -not ($value.install_permitted -or $value.uninstall_permitted -or $value.upgrade_permitted -or
              $value.rollback_permitted -or $value.execution_permitted) -and
        $json -notmatch '([a-z]:|[\\/]|[a-f0-9]{40}|sentinel)'
    Confirm-Check $ok "$Label expected=$Reason observed=$($value.reason)"
    return $value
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
    & git clone --no-hardlinks --quiet $RepositoryRoot $clone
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
    $baseline = @(Get-Inventory)
    $first = Confirm-Result 'numeric upgrade' eligible
    Confirm-Check ($first.current_version -ceq '1.9.0' -and $first.candidate_version -ceq '1.10.0' -and
        $first.current_identity_verified -and $first.candidate_identity_verified -and $first.isolation_verified) 'verified identities and isolation'
    $again = Confirm-Result 'repeat' eligible
    Confirm-Check (($first | ConvertTo-Json) -ceq ($again | ConvertTo-Json)) 'stable output'
    $null = Confirm-Result 'wrong rollback direction' wrong_direction @{ Mode = 'Rollback' }
    $null = Confirm-Result 'wrong installed digest' current_identity_unverified @{ ExpectedCompositionSha256 = ('0' * 64) }
    $null = Confirm-Result 'wrong installation id' current_identity_unverified @{ ExpectedInstallationId = [guid]::NewGuid().ToString('D') }
    $null = Confirm-Result 'wrong candidate digest' candidate_integrity_unverified @{ ExpectedCandidateSha256 = ('0' * 64) }
    $null = Confirm-Result 'wrong expected commit' candidate_identity_mismatch @{ ExpectedCandidateSourceCommit = ('0' * 40) }
    $null = Confirm-Result 'external digest missing' external_identity_required @{ ExpectedCandidateSha256 = '' }
    $null = Confirm-Result 'wrong source package for this installation' current_identity_unverified @{
        CompositionRoot = $new.composition_root; ExpectedCompositionSha256 = $new.composition_sha256
        CandidateRoot = $old.composition_root; ExpectedCandidateSha256 = $old.composition_sha256
    }
    $null = Confirm-Result 'missing store' digest_store_unavailable @{ TrustedDigestStore = (Join-Path $temp 'missing') }
    foreach ($bad in '01.1.0','1.1','1.0.0-beta','1.65535.0','999999999999999999999999.0.0') {
        $null = Confirm-Result 'invalid version' invalid_version @{ ExpectedCandidateVersion = $bad }
    }
    foreach ($path in $install,$old.composition_root,$new.composition_root,$store,$runtime,$defaultDir,$custom) {
        $null = Confirm-Result 'overlap' isolation_unverified @{ TargetRoot = (Join-Path $path 'next') }
    }
    $null = Confirm-Result 'overlapping explicit home' isolation_unverified @{ CodexHome = $install }
    try {
        $env:CODEX_HOME = $store
        $null = Confirm-Result 'inherited home overlaps store' isolation_unverified
    } finally { $env:CODEX_HOME = $custom }
    $null = Confirm-Result 'explicit empty home' isolation_unverified @{ CodexHome = '' }
    $null = Confirm-Result 'existing target' target_exists @{ TargetRoot = $targetParent }
    $null = Confirm-Result 'missing parent' target_parent_missing @{ TargetRoot = (Join-Path $temp 'absent\child') }
    foreach ($bad in 'relative',"$target.",($target + ':stream'),"$targetParent\..\other","$targetParent\CON.txt","$targetParent\OTHER~1") {
        $null = Confirm-Result 'illegal or alias spelling' isolation_unverified @{ TargetRoot = $bad }
    }
    Confirm-Check (-not (Compare-Object $baseline @(Get-Inventory))) 'all trees, ledgers, timestamps and synthetic configuration unchanged'

    $junction = Join-Path $temp 'alias'
    $null = New-Item -ItemType Junction -Path $junction -Target $custom
    try { $null = Confirm-Result 'junction parent' isolation_unverified @{ TargetRoot = (Join-Path $junction 'empty') } }
    finally { [IO.Directory]::Delete($junction) }

    $record = Join-Path $store "router-uninstall-$($receipt.installation_id).digest.json"
    $progress = Join-Path $install 'router-uninstall-progress.json'
    $owner = Join-Path $runtime 'router.pid.json'
    $endpoint = Join-Path $runtime 'router.control.json'
    $state = Join-Path $runtime 'router.state.json'
    foreach ($path in $record,"$record.orphan.tmp",$progress,$owner,$endpoint,$state) {
        $expected = if ($path -eq $progress) { 'uninstall_progress_present' }
            elseif ($path.StartsWith($store)) { 'uninstall_digest_present' } else { 'runtime_record_present' }
        [IO.File]::WriteAllText($path, '{"synthetic":true}')
        try {
            $before = @(Get-Inventory)
            $null = Confirm-Result 'retained transaction or runtime evidence' $expected
            Confirm-Check (-not (Compare-Object $before @(Get-Inventory))) 'refusal did not consume any record'
        } finally { [IO.File]::Delete($path) }
    }
    $probe = [CodexManager.Installation.RouterRuntimeBindingProbe]::new()
    try { $gateName = [CodexManager.Installation.RouterRuntimeBindingProbe]::StartupGateName($probe.PinDirectory($runtime)) }
    finally { $probe.Dispose() }
    $created = $false
    $gate = [Threading.Mutex]::new($true, $gateName, [ref]$created)
    try {
        if (-not $created) { throw 'Fixture gate collision' }
        $null = Confirm-Result 'owned runtime gate without PID file' runtime_gate_held
    } finally {
        if ($created) { $gate.ReleaseMutex() }
        $gate.Dispose()
    }

    $entry = Join-Path $install 'router-host\Router.Host.exe'
    $alias = Join-Path $temp 'linked-entry'
    $null = New-Item -ItemType HardLink -Path $alias -Target $entry
    try { $null = Confirm-Result 'hard-linked installed Host' current_identity_unverified }
    finally { [IO.File]::Delete($alias) }
    $held = [IO.File]::Open($entry, 'Open', 'Read', 'None')
    try {
        $null = Confirm-Result 'unavailable file fails closed' current_identity_unverified
    } finally { $held.Dispose() }
    $bytes = [IO.File]::ReadAllBytes($entry)
    try {
        [IO.File]::Delete($entry)
        $null = Confirm-Result 'missing installed Host' current_identity_unverified
        [IO.File]::WriteAllText($entry, 'tamper')
        $null = Confirm-Result 'damaged installed Host' current_identity_unverified
    } finally { [IO.File]::WriteAllBytes($entry, $bytes) }

    $ledger = Join-Path $new.composition_root 'release-composition.json'
    $original = [IO.File]::ReadAllText($ledger)
    foreach ($field in 'target_runtime','product','source_commit') {
        $bad = $original | ConvertFrom-Json
        $bad.$field = if ($field -eq 'source_commit') { '0' * 40 } else { 'unsupported' }
        try {
            [IO.File]::WriteAllText($ledger, ($bad | ConvertTo-Json -Depth 10 -Compress))
            # Deliberately pin these invalid bytes so the inner verifier must reject them.
            $null = Confirm-Result "inconsistent $field" candidate_integrity_unverified @{ ExpectedCandidateSha256 = Get-Digest $ledger }
        } finally { [IO.File]::WriteAllText($ledger, $original) }
    }
    $dll = Join-Path $new.composition_root 'router-host\Router.Host.dll'
    $bytes = [IO.File]::ReadAllBytes($dll)
    try {
        [IO.File]::WriteAllText($dll, 'tamper')
        $null = Confirm-Result 'damaged candidate' candidate_integrity_unverified
    } finally { [IO.File]::WriteAllBytes($dll, $bytes) }

    $same = Join-Path $temp 'same'
    Copy-Item -LiteralPath $old.composition_root -Destination $same -Recurse
    $null = Confirm-Result 'same version' same_version @{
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
    $null = Confirm-Result 'downgrade as upgrade' wrong_direction
    $request.Mode = 'Rollback'
    $null = Confirm-Result 'wrong rollback identity' candidate_identity_mismatch @{ ExpectedCandidateVersion = '1.8.0' }
    $null = Confirm-Result 'lower version is not approval' rollback_approval_unavailable
    Confirm-Check (-not (Compare-Object $baseline @(Get-Inventory))) 'rollback preflight left all bytes and timestamps unchanged'
    Confirm-Check ($env:CODEX_HOME -ceq $custom -and -not (Test-Path -LiteralPath $target)) 'environment preserved, target absent'
    Confirm-Check ((Get-RouterUpgradePreflight -Mode 'Invalid').reason -ceq 'invalid_mode') 'public API refuses invalid mode'
    $request.CodexHome = $secondRoot
    Confirm-Check ((Get-RouterUpgradePreflight @request).reason -ceq 'isolation_unverified') 'public API refuses unsafe home'
    $complete = $true
    Write-Host "UPGRADE_PREFLIGHT_SUMMARY PASS=$passes FAIL=0 publishes=2 switches=0 seconds=$([int]$timer.Elapsed.TotalSeconds)"
} finally {
    $env:CODEX_HOME = $savedHome
    if ($complete -and (Resolve-Path -LiteralPath $temp).ProviderPath -ceq $temp -and
        [IO.Path]::GetDirectoryName($temp) -ceq $base -and [IO.Path]::GetFileName($temp).StartsWith('lr15-up-') -and
        -not ((Get-Item -LiteralPath $temp -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $temp -Recurse -Force
    }
}
