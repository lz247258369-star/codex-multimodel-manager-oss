param([string]$RepositoryRoot = (Get-Location).Path)
# LR15-BIND1: trusted installation identity validation with real artifacts.
#
# Exactly ONE real PR9 win-x64 Host publish per run, a real PR6 package from the
# same temporary clone, a real LR15 composition and real PR7 installations.
# Every case runs against actual Windows files (junctions, hard links, handles)
# and is tagged [REAL]; the only injected-fact case is tagged [UNIT]. Nothing is
# mocked. The identity result is never treated as a stop proof or a lease.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$RepositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot).Path
$timer = [Diagnostics.Stopwatch]::StartNew()
$passes = 0; $failures = [Collections.Generic.List[string]]::new(); $script:Real = 0; $script:Unit = 0
function Assert-True([bool]$Condition, [string]$Message) {
    if ($Message.StartsWith('[REAL]')) { $script:Real++ } elseif ($Message.StartsWith('[UNIT]')) { $script:Unit++ }
    if ($Condition) { $script:passes++; Write-Host "PASS  $Message" }
    else { $failures.Add($Message); Write-Host "FAIL  $Message" }
}
function Assert-Refused([scriptblock]$Action, [string]$Message, [string]$Reason = '') {
    try { & $Action | Out-Null; Assert-True $false "$Message (was accepted)" }
    catch {
        $text = [string]$_.Exception.Message
        if ($text.Length -gt 160) { $text = $text.Substring(0, 160) + '...' }
        Assert-True (-not $Reason -or $_.Exception.Message -match $Reason) "$Message [$text]"
    }
}
if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [Runtime.InteropServices.Architecture]::X64) {
    Write-Host 'INSTALL_IDENTITY_SUMMARY BLOCKED: install identity verification requires Windows x64; no case was run'
    exit 1
}

$scripts = [IO.Path]::GetFullPath((Join-Path $RepositoryRoot 'installer/scripts'))
$identityPath = Join-Path $scripts 'router-install-identity.psm1'
$ownershipPath = Join-Path $scripts 'router-install-ownership.psm1'
$compositionPath = Join-Path $scripts 'router-release-composition.psm1'
$hostModulePath = Join-Path $scripts 'router-host-release.psm1'
$pr6Builder = Join-Path $scripts 'build-release-package.ps1'

# The guard never grants a lease; it only proves PR8 refuses first.
if (-not ('Bind1Guard' -as [type])) {
    Add-Type -TypeDefinition ((Get-Content -LiteralPath (Join-Path $scripts 'router-uninstall-safety.cs') -Raw) + "`n" + @'
public sealed class Bind1Guard : CodexManager.Installation.IRouterLifecycleGuard {
    public int Acquired;
    public CodexManager.Installation.IStoppedRouterLease AcquireStopped(string root, System.Guid id) {
        Acquired++;
        throw new System.InvalidOperationException("test guard never grants a lease");
    }
}
'@)
}

# --- static contract ---------------------------------------------------------
$tokens = $null; $errors = $null
$null = [Management.Automation.Language.Parser]::ParseFile($identityPath, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0) '[UNIT] identity module parses'
$identityText = Get-Content -LiteralPath $identityPath -Raw
Assert-True ($identityText -notmatch '(?i)Set-Content|Out-File|WriteAll|\.Write\(|Copy-Item|\[IO\.File\]::(Copy|Move|Delete)|Move-Item|Remove-Item|New-Item|Rename-Item|Start-Process|Stop-Process|Invoke-Expression|Add-Type|CODEX_HOME|config\.toml|auth\.json|AcquireStopped|Uninstall-RouterOwnedPackage') '[UNIT] identity module has no write, process, compile, lease, uninstall or Codex-config primitive'
Import-Module $ownershipPath -Force
Import-Module $compositionPath -Force
Import-Module $hostModulePath
Import-Module $identityPath -Force
$own = Get-Module router-install-ownership
Assert-True ((@((Get-Module router-install-identity).ExportedFunctions.Keys) -join ',') -ceq 'Get-RouterVerifiedInstallIdentity') '[UNIT] identity module exports only Get-RouterVerifiedInstallIdentity'
Assert-True (((@($own.ExportedFunctions.Keys) | Sort-Object) -join ',') -ceq 'Get-RouterOwnedRemovalPlan,Install-RouterOwnedPackage,Uninstall-RouterOwnedPackage') '[UNIT] PR7 public export list unchanged'

$temp = Join-Path ([IO.Path]::GetTempPath()) ('lr15b-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $temp
$links = [Collections.Generic.List[string]]::new()
$savedCodexHome = $env:CODEX_HOME
$hostPath = (Get-Process -Id $PID).Path
$script:Counter = 0
function New-Dir([string]$Prefix = 'o') { $script:Counter++; $p = Join-Path $temp ($Prefix + $script:Counter); $null = New-Item -ItemType Directory -Path $p; return $p }
function Get-Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
function Get-TreeHash([string]$Root) {
    @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force | Sort-Object FullName | ForEach-Object { $_.FullName.Substring($Root.Length) + '=' + (Get-Sha $_.FullName) }) -join '|'
}
function New-Install([string]$Composition, [string]$Digest) {
    $root = Join-Path (New-Dir 'i') 'install'
    $receipt = Install-RouterOwnedPackage -PackageRoot $Composition -InstallRoot $root -ExpectedPackageSha256 $Digest
    return [pscustomobject]@{ root = $root; id = [guid]$receipt.installation_id }
}
function Test-Identity([string]$Composition, [string]$Root, [string]$Digest, $Id) {
    Get-RouterVerifiedInstallIdentity -CompositionRoot $Composition -InstallRoot $Root -ExpectedCompositionSha256 $Digest -ExpectedInstallationId $Id
}
function Set-Ownership([string]$Root, [scriptblock]$Mutate) {
    $path = Join-Path $Root 'router-install-ownership.json'
    $m = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    & $Mutate $m
    $m | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding utf8NoBOM
}

try {
    $codexHome = New-Dir 'codex'
    'user sentinel' | Set-Content -LiteralPath (Join-Path $codexHome 'config.toml')
    $codexBaseline = Get-TreeHash $codexHome
    $env:CODEX_HOME = $codexHome
    $routerHostsBefore = @(Get-Process -Name 'Router.Host' -ErrorAction SilentlyContinue).Count

    $clone = Join-Path $temp 'src'
    & git clone --no-hardlinks --quiet $RepositoryRoot $clone
    if ($LASTEXITCODE) { throw 'Temporary Git clone failed' }
    $commit = (& git -C $clone rev-parse HEAD).Trim()
    $publishTimer = [Diagnostics.Stopwatch]::StartNew()
    $hostReceipt = New-RouterHostRelease -SourceRoot $clone -SourceCommit $commit -OutputRoot (New-Dir 'h') -Version '3.8.0'
    $publishTimer.Stop()
    $pr6Out = New-Dir 'p'
    $command = "& '$pr6Builder' -SourceRoot '$clone' -OutputRoot '$pr6Out' -Version '3.8.0' -Include @('README.md','installer/ONE_CLICK_SETUP.cmd') -EntryPoints @('installer/ONE_CLICK_SETUP.cmd'); exit `$LASTEXITCODE"
    $null = & $hostPath -NoLogo -NoProfile -Command $command 2>&1
    if ($LASTEXITCODE -ne 0) { throw 'PR6 fixture build failed' }
    $pr6Root = (Get-ChildItem -LiteralPath $pr6Out -Directory | Select-Object -First 1).FullName
    $pr6Manifest = Get-Content -LiteralPath (Join-Path $pr6Root 'release-manifest.json') -Raw | ConvertFrom-Json
    # The test is the trusted builder of these fixtures and records its own digests.
    $composed = New-RouterReleaseComposition -SourcePackageRoot $pr6Root -ExpectedSourcePackageSha256 $pr6Manifest.package_sha256 `
        -ExpectedSourceManifestSha256 (Get-Sha (Join-Path $pr6Root 'release-manifest.json')) -HostReleaseRoot $hostReceipt.release_root `
        -ExpectedHostManifestSha256 $hostReceipt.manifest_sha256 -ExpectedHostPackageSha256 $hostReceipt.package_sha256 -Version '3.8.0' -SourceCommit $commit -OutputRoot (New-Dir)
    $composition = $composed.composition_root; $digest = $composed.composition_sha256

    # --- correct identity -------------------------------------------------------
    $install = New-Install $composition $digest
    $compositionBaseline = Get-TreeHash $composition; $installBaseline = Get-TreeHash $install.root
    $result = Test-Identity $composition $install.root $digest $install.id
    $exe = Join-Path $install.root 'router-host/Router.Host.exe'
    Assert-True ($result.verified -and $result.installation_id -ceq $install.id.ToString('D') -and $result.install_root -ceq $install.root -and
        $result.composition_sha256 -ceq $digest -and $result.source_commit -ceq $commit -and $result.version -ceq '3.8.0' -and
        $result.host_entry.path -ceq 'router-host/Router.Host.exe' -and $result.host_entry.sha256 -ceq (Get-Sha $exe) -and
        $result.host_entry.sha256 -ceq $composed.host_entry_sha256 -and $result.host_entry.file_identity -match '^[0-9a-f]{8}:[0-9a-f]{16}$' -and
        $result.ownership_manifest_sha256 -ceq (Get-Sha (Join-Path $install.root 'router-install-ownership.json'))) '[REAL] InstallationId -> InstallRoot -> ownership -> composition digest -> Router.Host.exe identity verified as one set'
    Assert-True (@($result.host_files).Count -eq @(Get-ChildItem -LiteralPath (Join-Path $install.root 'router-host') -Recurse -File).Count -and
        @($result.host_files | Where-Object { $_.file_identity -notmatch '^[0-9a-f]{8}:[0-9a-f]{16}$' }).Count -eq 0) '[REAL] every installed Host file carries a native Windows file identity'
    Assert-True (-not $result.stop_proof -and -not $result.lease_granted -and -not $result.uninstall_permitted -and -not $result.execution_permitted) '[REAL] result is explicitly not a stop proof, lease, uninstall or execution authority'
    Assert-True ((Get-TreeHash $composition) -ceq $compositionBaseline -and (Get-TreeHash $install.root) -ceq $installBaseline) '[REAL] verification is read-only (composition and installation bytes unchanged)'

    # --- wrong external identities ---------------------------------------------
    Assert-Refused { Test-Identity $composition $install.root $digest ([guid]::NewGuid()) } '[REAL] wrong InstallationId refused' 'install_identity_refused'
    Assert-Refused { Test-Identity $composition $install.root $digest ([guid]::Empty) } '[REAL] empty InstallationId refused' 'install_identity_expected_installation_id_required'
    $second = New-Install $composition $digest
    Assert-Refused { Test-Identity $composition $second.root $digest $install.id } '[REAL] another installation of the same composition cannot borrow this InstallationId' 'install_identity_refused'
    Assert-Refused { Test-Identity $composition $install.root.ToUpperInvariant() $digest $install.id } '[REAL] case-aliased InstallRoot refused (exact root only)' 'install_identity_refused'
    $linkedParent = Join-Path $temp 'linked-parent'
    $null = New-Item -ItemType Junction -Path $linkedParent -Target (Split-Path -Parent $install.root); $links.Add($linkedParent)
    Assert-Refused { Test-Identity $composition (Join-Path $linkedParent 'install') $digest $install.id } '[REAL] InstallRoot reached through a junction refused' 'Reparse point'
    $shortPath = (& cmd /c "for %I in (`"$($install.root)`") do @echo %~sI").Trim()
    if ($shortPath -and $shortPath -ne $install.root) {
        Assert-Refused { Test-Identity $composition $shortPath $digest $install.id } '[REAL] 8.3 short-name InstallRoot alias refused' 'install_identity_install_root_not_canonical'
    }
    else { Write-Host 'NOT RUN  [REAL] 8.3 short-name alias: the volume provides no short name for this path' }
    foreach ($alias in @(($install.root + '\'), (Join-Path $install.root '..\install'))) {
        Assert-Refused { Test-Identity $composition $alias $digest $install.id } "[REAL] non-canonical InstallRoot spelling refused: $([IO.Path]::GetFileName($alias.TrimEnd('\')))$(if ($alias.EndsWith('\')) { '\' })" 'install_identity_install_root_not_canonical'
    }
    foreach ($bad in @($digest.ToUpperInvariant(), $digest.Substring(1), ('0' * 64))) {
        Assert-Refused { Test-Identity $composition $install.root $bad $install.id } "[REAL] wrong composition digest refused ($($bad.Length) chars)" 'install_identity_expected_digest_required|install_identity_refused'
    }
    $other = New-RouterReleaseComposition -SourcePackageRoot $pr6Root -ExpectedSourcePackageSha256 $pr6Manifest.package_sha256 `
        -ExpectedSourceManifestSha256 (Get-Sha (Join-Path $pr6Root 'release-manifest.json')) -HostReleaseRoot $hostReceipt.release_root `
        -ExpectedHostManifestSha256 $hostReceipt.manifest_sha256 -ExpectedHostPackageSha256 $hostReceipt.package_sha256 -Version '3.8.0' -SourceCommit $commit -OutputRoot (New-Dir)
    $elsewhere = Test-Identity $other.composition_root $install.root $other.composition_sha256 $install.id
    Assert-True ($other.composition_sha256 -ceq $digest -and $elsewhere.verified -and $elsewhere.host_entry.file_identity -ceq $result.host_entry.file_identity) '[REAL] a byte-identical composition elsewhere verifies: identity is content-addressed by the external digest, not by package path'
    Assert-Refused { Test-Identity $pr6Root $install.root $pr6Manifest.package_sha256 $install.id } '[REAL] PR6-only package is not Host installation evidence' 'install_identity_composition_required'

    # --- ownership record --------------------------------------------------------
    $ownershipFile = Join-Path $install.root 'router-install-ownership.json'
    $original = [IO.File]::ReadAllBytes($ownershipFile)
    $mutations = [ordered]@{
        'installation_id' = { param($m) $m.installation_id = [guid]::NewGuid().ToString('D') }
        'install_root' = { param($m) $m.install_root = $second.root }
        'package_sha256' = { param($m) $m.package_sha256 = ('1' * 64) }
        'unregistered Host entry' = { param($m) $m.files = @($m.files | Where-Object { $_.path -cne 'router-host/Router.Host.exe' }) }
        'forged Host hash' = { param($m) ($m.files | Where-Object { $_.path -ceq 'router-host/Router.Host.exe' }).sha256 = ('0' * 64) }
        'case-aliased Host path' = { param($m) ($m.files | Where-Object { $_.path -ceq 'router-host/Router.Host.exe' }).path = 'Router-Host/Router.Host.exe' }
        'path traversal' = { param($m) ($m.files | Where-Object { $_.path -ceq 'router-host/Router.Host.exe' }).path = 'router-host/../Router.Host.exe' }
        'extra field' = { param($m) $m | Add-Member -NotePropertyName binding -NotePropertyValue 'x' }
    }
    foreach ($name in $mutations.Keys) {
        Set-Ownership $install.root $mutations[$name]
        Assert-Refused { Test-Identity $composition $install.root $digest $install.id } "[REAL] ownership record $name refused" 'install_identity_refused'
        [IO.File]::WriteAllBytes($ownershipFile, $original)
    }
    [IO.File]::Delete($ownershipFile)
    Assert-Refused { Test-Identity $composition $install.root $digest $install.id } '[REAL] missing ownership record refused (no inferred identity)' 'install_identity_ownership_missing'
    [IO.File]::WriteAllBytes($ownershipFile, $original)
    $null = Test-Identity $composition $install.root $digest $install.id
    Assert-True $true '[REAL] restored ownership record verifies again'

    # --- installed Host files ------------------------------------------------------
    $exeBytes = [IO.File]::ReadAllBytes($exe)
    $changed = [byte[]]$exeBytes.Clone(); $changed[$changed.Length - 1] = $changed[$changed.Length - 1] -bxor 0xff
    [IO.File]::WriteAllBytes($exe, $changed)
    Assert-Refused { Test-Identity $composition $install.root $digest $install.id } '[REAL] modified Router.Host.exe (same size) refused' 'install_identity_refused'
    [IO.File]::Copy((Join-Path $install.root 'router-host/Router.Core.dll'), $exe, $true)
    Assert-Refused { Test-Identity $composition $install.root $digest $install.id } '[REAL] Router.Host.exe replaced by another binary refused' 'install_identity_refused'
    [IO.File]::Delete($exe)
    Assert-Refused { Test-Identity $composition $install.root $digest $install.id } '[REAL] missing Router.Host.exe refused' 'install_identity_refused'
    [IO.File]::WriteAllBytes($exe, $exeBytes)
    $replaced = Test-Identity $composition $install.root $digest $install.id
    Assert-True ($replaced.host_entry.sha256 -ceq $result.host_entry.sha256 -and $replaced.host_entry.file_identity -cne $result.host_entry.file_identity) '[REAL] byte-identical replacement verifies by content but reports a NEW file identity (pin for a later binding)'
    $dll = Join-Path $install.root 'router-host/Router.Host.dll'; $dllBytes = [IO.File]::ReadAllBytes($dll)
    'tampered' | Set-Content -LiteralPath $dll
    Assert-Refused { Test-Identity $composition $install.root $digest $install.id } '[REAL] modified Host assembly refused' 'install_identity_refused'
    [IO.File]::WriteAllBytes($dll, $dllBytes)
    foreach ($extra in @('router-host/Router.Evil.dll', 'router-host/config/extra.json')) {
        'x' | Set-Content -LiteralPath (Join-Path $install.root $extra)
        Assert-Refused { Test-Identity $composition $install.root $digest $install.id } "[REAL] unregistered Host file $extra refused" 'install_identity_installed_host_refused'
        [IO.File]::Delete((Join-Path $install.root $extra))
    }
    $null = New-Item -ItemType Directory -Path (Join-Path $install.root 'router-host/plugins')
    Assert-Refused { Test-Identity $composition $install.root $digest $install.id } '[REAL] unregistered Host directory refused' 'install_identity_installed_host_refused'
    [IO.Directory]::Delete((Join-Path $install.root 'router-host/plugins'))

    # --- reparse points, hard links, handles ----------------------------------------
    $outside = New-Dir 'x'; 'outside user bytes' | Set-Content -LiteralPath (Join-Path $outside 'user.txt')
    $configDir = Join-Path $install.root 'router-host/config'; $savedConfig = Join-Path $temp 'saved-config'
    Move-Item -LiteralPath $configDir -Destination $savedConfig
    $null = New-Item -ItemType Junction -Path $configDir -Target $savedConfig; $links.Add($configDir)
    Assert-Refused { Test-Identity $composition $install.root $digest $install.id } '[REAL] Host directory replaced by a junction refused' 'Linked entry|Reparse point'
    (Get-Item -LiteralPath $configDir -Force).Delete(); $null = $links.Remove($configDir)
    Move-Item -LiteralPath $savedConfig -Destination $configDir
    $link = Join-Path $install.root 'linked'
    $null = New-Item -ItemType Junction -Path $link -Target $outside; $links.Add($link)
    Assert-Refused { Test-Identity $composition $install.root $digest $install.id } '[REAL] junction anywhere in the installation refused' 'Linked entry'
    (Get-Item -LiteralPath $link -Force).Delete(); $null = $links.Remove($link)
    $alias = Join-Path $outside 'alias.exe'
    $null = New-Item -ItemType HardLink -Path $alias -Target $exe
    Assert-Refused { Test-Identity $composition $install.root $digest $install.id } '[REAL] hard-linked Router.Host.exe refused' 'composition_file_identity_refused'
    [IO.File]::Delete($alias)
    $null = New-Item -ItemType HardLink -Path (Join-Path $outside 'alias.json') -Target $ownershipFile
    Assert-Refused { Test-Identity $composition $install.root $digest $install.id } '[REAL] hard-linked ownership record refused' 'composition_file_identity_refused'
    [IO.File]::Delete((Join-Path $outside 'alias.json'))
    $handle = [IO.FileStream]::new($exe, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try { Assert-Refused { Test-Identity $composition $install.root $digest $install.id } '[REAL] a competing open handle on Router.Host.exe fails closed (no identity under contention)' 'composition_file_identity_refused' }
    finally { $handle.Dispose() }
    Assert-True ((Get-Content -LiteralPath (Join-Path $outside 'user.txt') -Raw).Trim() -eq 'outside user bytes') '[REAL] link attacks leave the outside directory unchanged'
    Assert-Refused { & $own { Assert-RouterCompositionPlatform -IsWindowsPlatform $true -Architecture ([Runtime.InteropServices.Architecture]::Arm64) } } '[UNIT] (injected platform facts) Windows ARM64 refused (D3)' 'composition_platform_unsupported'

    # --- user files, PR7 and PR8 regressions ---------------------------------------
    'user sentinel' | Set-Content -LiteralPath (Join-Path $install.root 'config.toml')
    $null = New-Item -ItemType Directory -Path (Join-Path $install.root 'logs'); 'log' | Set-Content -LiteralPath (Join-Path $install.root 'logs/run.log')
    $withUser = Test-Identity $composition $install.root $digest $install.id
    Assert-True ($withUser.verified -and ((@($withUser.preserved_files) | Sort-Object) -join ',') -ceq 'config.toml,logs/run.log' -and
        (Get-Content -LiteralPath (Join-Path $install.root 'config.toml') -Raw).Trim() -eq 'user sentinel') '[REAL] user files outside router-host/ are reported as preserved and left untouched'
    $plan = Get-RouterOwnedRemovalPlan -PackageRoot $composition -InstallRoot $install.root -ExpectedPackageSha256 $digest -ExpectedInstallationId $install.id
    Assert-True ($plan.preserve_files.Count -eq 2 -and -not $plan.execution_permitted -and (Join-Path $install.root 'config.toml') -notin $plan.delete_files) '[REAL] PR7 removal plan behaviour unchanged (user files preserved, nothing executes)'
    $before = Get-TreeHash $install.root
    $guard = [Bind1Guard]::new()
    $case = @{ PackageRoot = $composition; InstallRoot = $install.root; ExpectedPackageSha256 = $digest; ExpectedInstallationId = $install.id }
    Assert-Refused { Uninstall-RouterOwnedPackage @case -Execute -Confirm:$false -LifecycleGuard $guard } '[REAL] PR8 refuses composition uninstall in a session without the uninstall transaction runtime (no lease or PR6 fallback)' 'composition_uninstall_runtime_unavailable'
    Assert-Refused { Uninstall-RouterOwnedPackage @case -Execute -Confirm:$false -LifecycleGuard $withUser } '[REAL] a verified identity is not accepted as a lifecycle lease' 'composition_uninstall_runtime_unavailable|lease'
    Assert-True ($guard.Acquired -eq 0 -and (Get-TreeHash $install.root) -ceq $before -and -not (Test-Path -LiteralPath (Join-Path $install.root 'router-uninstall-progress.json'))) '[REAL] no lease requested and no installed byte changed'
    # A PR6 installation reaches PR8's guard check, so the type refusal is real.
    $pr6Install = Join-Path (New-Dir 'i') 'install'
    $pr6Receipt = Install-RouterOwnedPackage -PackageRoot $pr6Root -InstallRoot $pr6Install -ExpectedPackageSha256 $pr6Manifest.package_sha256
    $pr6Before = Get-TreeHash $pr6Install
    Assert-Refused { Uninstall-RouterOwnedPackage -PackageRoot $pr6Root -InstallRoot $pr6Install -ExpectedPackageSha256 $pr6Manifest.package_sha256 -ExpectedInstallationId $pr6Receipt.installation_id -Execute -Confirm:$false -LifecycleGuard $withUser } '[REAL] PR8 guard check refuses an identity result as a lifecycle lease' 'Host stopped lease unavailable'
    Assert-True ((Get-TreeHash $pr6Install) -ceq $pr6Before -and -not (Test-Path -LiteralPath (Join-Path $pr6Install 'router-uninstall-progress.json'))) '[REAL] refused lease leaves the PR6 installation untouched'

    # --- module load side effects and Direct Mode ----------------------------------
    function Invoke-Child([string]$Body, [string]$TempDir = '') {
        $script:Counter++
        $file = Join-Path $temp "child$($script:Counter).ps1"
        Set-Content -LiteralPath $file -Encoding utf8NoBOM -Value ("`$ErrorActionPreference = 'Stop'`n" + $Body)
        $previousTemp = $env:TEMP; $previousTmp = $env:TMP
        if ($TempDir) { $env:TEMP = $TempDir; $env:TMP = $TempDir }
        try { $out = @(& $hostPath -NoLogo -NoProfile -File $file 2>&1) }
        finally { $env:TEMP = $previousTemp; $env:TMP = $previousTmp }
        $line = @($out | Where-Object { "$_".StartsWith('RESULT ') } | Select-Object -Last 1)
        if (-not $line.Count) { Write-Host ($out -join "`n") ; return $null }
        return ("$($line[0])".Substring(7) | ConvertFrom-Json)
    }
    $emptyTemp = New-Dir 't'
    $sideEffectBody = @"
Import-Module '$identityPath'
`$children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=`$PID" | Where-Object Name -ne 'conhost.exe').Count
Write-Output ('RESULT ' + (@{ files = @(Get-ChildItem -LiteralPath '$emptyTemp' -Force -Recurse).Count; host = @(Get-Module router-host-release).Count; children = `$children } | ConvertTo-Json -Compress))
"@
    $r = Invoke-Child $sideEffectBody $emptyTemp
    Assert-True ($null -ne $r -and $r.files -eq 0 -and $r.host -eq 0 -and $r.children -eq 0) '[REAL] importing the identity module has no file, module or process side effect'
    $r = Invoke-Child @"
Import-Module '$identityPath'
`$v = Get-RouterVerifiedInstallIdentity -CompositionRoot '$composition' -InstallRoot '$($install.root)' -ExpectedCompositionSha256 '$digest' -ExpectedInstallationId '$($install.id)'
`$owners = @(Get-Module router-install-ownership -All)
`$bound = & `$owners[0] { @(Get-Module router-host-release | ForEach-Object Path) }
Write-Output ('RESULT ' + (@{ ok = `$v.verified; bound = `$bound; instances = `$owners.Count } | ConvertTo-Json -Compress))
"@
    Assert-True ($null -ne $r -and $r.ok -and $r.instances -eq 1 -and @($r.bound) -contains $hostModulePath) '[REAL] fresh process: verifies, binds the trusted PR9 verifier path, one ownership instance'
    $defaults = Get-Content -LiteralPath (Join-Path $install.root 'router-host/config/router.defaults.json') -Raw | ConvertFrom-Json
    Assert-True ($defaults.mode -ceq 'direct' -and $defaults.local_router.enabled -eq $false) '[REAL] installed Host defaults remain Direct Mode / Router disabled'
    Assert-True ((Get-TreeHash $codexHome) -ceq $codexBaseline -and @(Get-ChildItem -LiteralPath $codexHome -Recurse -Force).Count -eq 1) '[REAL] isolated CODEX_HOME sentinel untouched'
    Assert-True (@(Get-Process -Name 'Router.Host' -ErrorAction SilentlyContinue).Count -eq $routerHostsBefore) '[REAL] no Router Host process was started'

    $timer.Stop()
    Write-Host 'INSTALL_IDENTITY_CLAIMS stop_proof=false lease=not-implemented uninstall=fail-closed signature=none'
    Write-Host "INSTALL_IDENTITY_SUMMARY PASS=$passes FAIL=$($failures.Count) real_cases=$($script:Real) unit_cases=$($script:Unit) WindowsNative=True real_host_publishes=1 publish_seconds=$([int]$publishTimer.Elapsed.TotalSeconds) elapsed_seconds=$([int]$timer.Elapsed.TotalSeconds) mocks=0"
    if ($failures.Count) { exit 1 }
    Write-Host 'Router install identity validation PASSED'
}
finally {
    $env:CODEX_HOME = $savedCodexHome
    foreach ($link in $links) { if (Test-Path -LiteralPath $link) { (Get-Item -LiteralPath $link -Force).Delete() } }
    # Only the generated test sandbox is removed; the module under test never writes.
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
