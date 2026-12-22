param([string]$RepositoryRoot = (Get-Location).Path)
# LR15-COMPOSITION: release composition validation with real artifacts.
#
# Real artifacts only: exactly ONE actual PR9 win-x64 Host publish per run
# (reused by copying for every Host-bearing case), actual PR6 packages built by
# the real PR6 builder from the same temporary clone, and actual Windows file
# semantics (junctions, hard links, exclusive handles). No Host or PR6 verifier
# is mocked. The only injected faults are labelled FAULT-INJECTION and the only
# re-anchored fixtures are labelled TRUSTED-MALFORMED (the test acting as the
# trusted builder to prove semantic checks beyond the external digest).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$RepositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot).Path
$timer = [Diagnostics.Stopwatch]::StartNew()
$passes = 0; $failures = [Collections.Generic.List[string]]::new()
$script:FaultInjections = 0; $script:TrustedMalformed = 0; $script:LastFailureData = $null
function Assert-True([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:passes++; Write-Host "PASS  $Message" }
    else { $failures.Add($Message); Write-Host "FAIL  $Message" }
}
function Assert-Refused([scriptblock]$Action, [string]$Message, [string]$Reason = '') {
    $script:LastFailureData = $null
    try { & $Action | Out-Null; Assert-True $false "$Message (was accepted)" }
    catch {
        $text = [string]$_.Exception.Message
        $script:LastFailureData = $_.Exception.Data
        if ($text.Length -gt 160) { $text = $text.Substring(0, 160) + '...' }
        Assert-True (-not $Reason -or $_.Exception.Message -match $Reason) "$Message [$text]"
    }
}

if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [Runtime.InteropServices.Architecture]::X64) {
    Write-Host 'COMPOSITION_SUMMARY BLOCKED: release composition requires Windows x64 (D3); no composition case was run'
    exit 1
}

$scripts = [IO.Path]::GetFullPath((Join-Path $RepositoryRoot 'installer/scripts'))
$ownershipPath = Join-Path $scripts 'router-install-ownership.psm1'
$compositionPath = Join-Path $scripts 'router-release-composition.psm1'
$hostModulePath = Join-Path $scripts 'router-host-release.psm1'
$verifyPath = Join-Path $scripts 'router-composition-verify.ps1'
$cliPath = Join-Path $scripts 'build-router-release-composition.ps1'
$pr6Builder = Join-Path $scripts 'build-release-package.ps1'

# The counting guard never grants a lease: it only proves PR8 refuses before
# ever asking for one. It is compiled with the real PR8 interfaces BEFORE the
# module loads them, exactly as the PR8 validator does.
if (-not ('Lr15CompositionGuard' -as [type])) {
    Add-Type -TypeDefinition ((Get-Content -LiteralPath (Join-Path $scripts 'router-uninstall-safety.cs') -Raw) + "`n" + @'
public sealed class Lr15CompositionGuard : CodexManager.Installation.IRouterLifecycleGuard {
    public int Acquired;
    public CodexManager.Installation.IStoppedRouterLease AcquireStopped(string root, System.Guid id) {
        Acquired++;
        throw new System.InvalidOperationException("test guard never grants a lease");
    }
}
'@)
}

# --- S: static contract -------------------------------------------------------
foreach ($file in @($verifyPath, $compositionPath, $cliPath, $ownershipPath)) {
    $tokens = $null; $errors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
    Assert-True ($errors.Count -eq 0) "S parses: $([IO.Path]::GetFileName($file))"
}
$verifyAst = [Management.Automation.Language.Parser]::ParseFile($verifyPath, [ref]$null, [ref]$null)
Assert-True (@($verifyAst.EndBlock.Statements | Where-Object { $_ -isnot [Management.Automation.Language.FunctionDefinitionAst] }).Count -eq 0) 'S verify file defines functions only (no load-time statement)'
$compositionText = (Get-Content -LiteralPath $verifyPath -Raw) + (Get-Content -LiteralPath $compositionPath -Raw) + (Get-Content -LiteralPath $cliPath -Raw)
Assert-True ($compositionText -notmatch '(?i)Start-Process|Invoke-Expression|\biex\b|Add-Type|Remove-Item|CODEX_HOME|config\.toml|receipt\.json') 'S composition code never starts processes, deletes, compiles, reads receipts or touches Codex config'
Assert-True ($compositionText -notmatch '(?i)\.\s+\(Join-Path\s+\$(root|CompositionRoot|stage|final)|Import-Module\s+\(Join-Path\s+\$(root|CompositionRoot|stage|final)') 'S no dot-source/import from a package-derived path'
$ownershipText = Get-Content -LiteralPath $ownershipPath -Raw
Assert-True ($ownershipText -match 'LR15-COMPOSITION: verified install source dispatch' -and
    @([regex]::Matches($ownershipText, 'Get-RouterVerifiedInstallSource \$PackageRoot')).Count -eq 2) 'S PR7 changes only its two verifier call sites to the dispatcher'

Import-Module $ownershipPath -Force
Import-Module $compositionPath -Force
Import-Module $hostModulePath
$own = Get-Module router-install-ownership
Assert-True (((@($own.ExportedFunctions.Keys) | Sort-Object) -join ',') -ceq 'Get-RouterOwnedRemovalPlan,Install-RouterOwnedPackage,Uninstall-RouterOwnedPackage') 'X ownership export list unchanged (exactly 3 functions)'
Assert-True ((@((Get-Module router-release-composition).ExportedFunctions.Keys) -join ',') -ceq 'New-RouterReleaseComposition') 'X composition module exports only New-RouterReleaseComposition'
Assert-True (-not (Get-Command Get-RouterVerifiedComposition -ErrorAction SilentlyContinue) -and -not (Get-Command Get-RouterVerifiedInstallSource -ErrorAction SilentlyContinue)) 'X private verifier/dispatcher are not exported'

$temp = Join-Path ([IO.Path]::GetTempPath()) ('lr15c-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $temp
$links = [Collections.Generic.List[string]]::new()
$savedCodexHome = $env:CODEX_HOME
$hostPath = (Get-Process -Id $PID).Path
$script:Counter = 0
function New-Dir([string]$Prefix = 'o') { $script:Counter++; $p = Join-Path $temp ($Prefix + $script:Counter); $null = New-Item -ItemType Directory -Path $p; return $p }
function Copy-Tree([string]$Root) { $script:Counter++; $p = Join-Path $temp ('c' + $script:Counter); Copy-Item -LiteralPath $Root -Destination $p -Recurse; return $p }
function Get-Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
function Get-TreeHash([string]$Root) {
    @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force | Sort-Object FullName | ForEach-Object { $_.FullName.Substring($Root.Length) + '=' + (Get-Sha $_.FullName) }) -join '|'
}
function Test-Composition([string]$Root, [string]$Digest) {
    & $own { param($r, $d) Get-RouterVerifiedComposition -CompositionRoot $r -ExpectedCompositionSha256 $d } $Root $Digest
}
function Set-TrustedLedger([string]$Root, [scriptblock]$Mutate) {
    # TRUSTED-MALFORMED: re-anchor a deliberately malformed ledger as if the
    # trusted builder produced it, to prove the semantic checks behind the digest.
    $script:TrustedMalformed++
    $path = Join-Path $Root 'release-composition.json'
    $ledger = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    & $Mutate $ledger
    [IO.File]::WriteAllBytes($path, [Text.UTF8Encoding]::new($false).GetBytes(($ledger | ConvertTo-Json -Depth 8 -Compress)))
    return (Get-Sha $path)
}
function Invoke-Pr6Build([string]$Output, [string]$Version = '3.8.0', [string[]]$Include = @()) {
    $command = "& '$pr6Builder' -SourceRoot '$clone' -OutputRoot '$Output' -Version '$Version'"
    if ($Include.Count) { $command += " -Include @(" + (($Include | ForEach-Object { "'$_'" }) -join ',') + ") -EntryPoints @('installer/ONE_CLICK_SETUP.cmd')" }
    $null = & $hostPath -NoLogo -NoProfile -Command ($command + '; exit $LASTEXITCODE') 2>&1
    if ($LASTEXITCODE -ne 0) { throw "PR6 fixture build failed ($LASTEXITCODE)" }
    $root = (Get-ChildItem -LiteralPath $Output -Directory | Select-Object -First 1).FullName
    # The test is the trusted builder of these fixtures: it records the digests
    # of its own fresh build output, exactly as a release engineer would.
    $manifest = Get-Content -LiteralPath (Join-Path $root 'release-manifest.json') -Raw | ConvertFrom-Json
    return [pscustomobject]@{ root = $root; package = [string]$manifest.package_sha256; manifest = (Get-Sha (Join-Path $root 'release-manifest.json')); dirty = $manifest.source_dirty }
}
function New-Composition($Pr6, [string]$Output, [hashtable]$Override = @{}) {
    $arguments = @{
        SourcePackageRoot = $Pr6.root; ExpectedSourcePackageSha256 = $Pr6.package; ExpectedSourceManifestSha256 = $Pr6.manifest
        HostReleaseRoot = $hostRoot; ExpectedHostManifestSha256 = $hostReceipt.manifest_sha256; ExpectedHostPackageSha256 = $hostReceipt.package_sha256
        Version = '3.8.0'; SourceCommit = $commit; OutputRoot = $Output
    }
    foreach ($key in $Override.Keys) { $arguments[$key] = $Override[$key] }
    New-RouterReleaseComposition @arguments
}
function Get-Pr6Digest([object[]]$Files) {
    # Mirrors build-release-package.ps1 Get-PackageDigest for TRUSTED-MALFORMED re-signing.
    $lines = $Files | ForEach-Object { "$($_.path):$($_.sha256)" } | Sort-Object
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($lines -join "`n") + "`n")))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}
function Invoke-Child([string]$Body, [hashtable]$Environment = @{}) {
    $script:Counter++
    $file = Join-Path $temp ("child$($script:Counter).ps1")
    Set-Content -LiteralPath $file -Value ("`$ErrorActionPreference='Stop'`n" + $Body) -Encoding utf8NoBOM
    $previous = @{}
    foreach ($key in $Environment.Keys) { $previous[$key] = [Environment]::GetEnvironmentVariable($key); [Environment]::SetEnvironmentVariable($key, $Environment[$key]) }
    try { $output = @(& $hostPath -NoLogo -NoProfile -File $file 2>&1); $code = $LASTEXITCODE }
    finally { foreach ($key in $previous.Keys) { [Environment]::SetEnvironmentVariable($key, $previous[$key]) } }
    $json = @($output | Where-Object { "$_".StartsWith('RESULT ') } | Select-Object -Last 1)
    return [pscustomobject]@{ code = $code; result = $(if ($json.Count) { "$($json[0])".Substring(7) | ConvertFrom-Json } else { $null }); output = ($output -join "`n") }
}

try {
    # Z: an isolated sentinel CODEX_HOME proves no Codex user state is touched.
    $codexHome = New-Dir 'codex'
    'user sentinel' | Set-Content -LiteralPath (Join-Path $codexHome 'config.toml')
    $codexBaseline = Get-TreeHash $codexHome
    $env:CODEX_HOME = $codexHome
    $routerHostsBefore = @(Get-Process -Name 'Router.Host' -ErrorAction SilentlyContinue).Count

    $clone = Join-Path $temp 'src'
    & git clone --no-hardlinks --quiet $RepositoryRoot $clone
    if ($LASTEXITCODE) { throw 'Temporary Git clone failed' }
    $commit = (& git -C $clone rev-parse HEAD).Trim()

    # One real PR9 publish for the whole run.
    $publishTimer = [Diagnostics.Stopwatch]::StartNew()
    $hostReceipt = New-RouterHostRelease -SourceRoot $clone -SourceCommit $commit -OutputRoot (New-Dir 'h') -Version '3.8.0'
    $publishTimer.Stop()
    $hostRoot = $hostReceipt.release_root
    $small = @('README.md', 'installer/ONE_CLICK_SETUP.cmd', 'installer/scripts/build-release-package.ps1')
    $full = Invoke-Pr6Build (New-Dir 'p')
    $pr6 = Invoke-Pr6Build (New-Dir 'p') -Include $small
    $pr6Rebuild = Invoke-Pr6Build (New-Dir 'p') -Include $small
    $pr6V381 = Invoke-Pr6Build (New-Dir 'p') -Version '3.8.1' -Include $small
    $untracked = Join-Path $clone 'lr15c-untracked.txt'; 'not committed' | Set-Content -LiteralPath $untracked
    $pr6Dirty = Invoke-Pr6Build (New-Dir 'p') -Include $small
    [IO.File]::Delete($untracked)
    & git -C $clone -c user.name=lr15c -c user.email=lr15c@local commit -q --allow-empty -m 'lr15c second commit'
    if ($LASTEXITCODE) { throw 'Second fixture commit failed' }
    $commit2 = (& git -C $clone rev-parse HEAD).Trim()
    $pr6Other = Invoke-Pr6Build (New-Dir 'p') -Include $small
    Assert-True ($pr6Dirty.dirty -eq $true -and $pr6.dirty -eq $false -and $commit2 -ne $commit) 'fixtures: real PR6 packages (clean, dirty, other commit) and one real Host release'

    # --- A: normal composition ------------------------------------------------
    $fullReceipt = New-Composition $full (New-Dir)
    $fullVerified = Test-Composition $fullReceipt.composition_root $fullReceipt.composition_sha256
    $fullLedger = Get-Content -LiteralPath (Join-Path $fullReceipt.composition_root 'release-composition.json') -Raw | ConvertFrom-Json
    Assert-True ($fullVerified.release.package_sha256 -ceq $fullReceipt.composition_sha256 -and $fullLedger.source_commit -ceq $commit -and
        $fullLedger.components.source.package_sha256 -ceq $full.package -and $fullLedger.components.source.manifest_sha256 -ceq $full.manifest -and
        $fullLedger.components.router_host.manifest_sha256 -ceq $hostReceipt.manifest_sha256 -and $fullLedger.components.router_host.package_sha256 -ceq $hostReceipt.package_sha256 -and
        $fullLedger.components.router_host.entry_sha256 -ceq (Get-Sha (Join-Path $hostRoot 'Router.Host.exe')) -and $fullReceipt.signature -ceq 'none') 'A full product PR6 package + real Host composes; ledger carries both component identities and the Host entry identity'
    Assert-True ($fullLedger.file_count -eq ($fullVerified.files.Count - 1) -and @(Get-ChildItem -LiteralPath $fullReceipt.composition_root -Force).Count -eq 3) 'A layout is exactly release-composition.json + source/ + router-host/'
    $receipt = New-Composition $pr6 (New-Dir)
    $composition = $receipt.composition_root; $digest = $receipt.composition_sha256
    $null = Test-Composition $composition $digest
    Assert-True $true 'A small real PR6 package + real Host composes and verifies independently'
    $null = & $hostPath -NoLogo -NoProfile -File $cliPath -Verify -VerifyTarget $composition -ExpectedCompositionSha256 $digest
    Assert-True ($LASTEXITCODE -eq 0) 'A CLI -Verify accepts the external digest'
    $null = & $hostPath -NoLogo -NoProfile -File $cliPath -Verify -VerifyTarget $composition -ExpectedCompositionSha256 ('0' * 64)
    Assert-True ($LASTEXITCODE -eq 6) 'A CLI -Verify refuses a wrong digest with exit 6'

    # --- T / U: determinism claims ------------------------------------------------
    $again = New-Composition $pr6 (New-Dir)
    $cliOut = New-Dir
    $cliJson = & $hostPath -NoLogo -NoProfile -File $cliPath -SourcePackageRoot $pr6.root -ExpectedSourcePackageSha256 $pr6.package -ExpectedSourceManifestSha256 $pr6.manifest `
        -HostReleaseRoot $hostRoot -ExpectedHostManifestSha256 $hostReceipt.manifest_sha256 -ExpectedHostPackageSha256 $hostReceipt.package_sha256 -Version '3.8.0' -SourceCommit $commit -OutputRoot $cliOut
    $cliExit = $LASTEXITCODE
    $cliReceipt = ($cliJson -join "`n") | ConvertFrom-Json
    $ledgerBytes = [IO.File]::ReadAllBytes((Join-Path $composition 'release-composition.json'))
    Assert-True ($again.composition_sha256 -ceq $digest -and $cliExit -eq 0 -and $cliReceipt.composition_sha256 -ceq $digest -and
        [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $again.composition_root 'release-composition.json'))) -ceq [Convert]::ToBase64String($ledgerBytes)) 'T same complete inputs give byte-identical ledgers (module x2 and CLI)'
    $rebuilt = New-Composition $pr6Rebuild (New-Dir)
    Assert-True ($pr6Rebuild.manifest -cne $pr6.manifest -and $rebuilt.composition_sha256 -cne $digest -and $pr6Rebuild.package -ceq $pr6.package) 'U a rebuilt PR6 package (new built_at_utc) yields a different composition digest; no rebuild reproducibility is claimed'
    Write-Host "COMPOSITION_REPRODUCIBILITY same_inputs_identical=True pr6_rebuild_identical=False"
    $identityDigest = Set-TrustedLedger (Copy-Tree $composition) { param($l) }
    Assert-True ($identityDigest -ceq $digest) 'T the ledger serializer is canonical (parse + re-serialize reproduces the exact bytes)'

    # --- B: source commit / clean source -----------------------------------------
    Assert-Refused { New-Composition $pr6Other (New-Dir) } 'B PR6 from another commit refused' 'composition_source_commit_mismatch'
    Assert-Refused { New-Composition $pr6Other (New-Dir) @{ SourceCommit = $commit2 } } 'B Host from another commit refused' 'composition_host_verification_failed'
    Assert-Refused { New-Composition $pr6Dirty (New-Dir) } 'B dirty-source PR6 package refused (D1)' 'composition_source_dirty'

    # --- C: versions ------------------------------------------------------------
    Assert-Refused { New-Composition $pr6V381 (New-Dir) } 'C PR6 version differs from requested version' 'composition_version_mismatch'
    Assert-Refused { New-Composition $pr6V381 (New-Dir) @{ Version = '3.8.1' } } 'C Host version differs' 'composition_host_verification_failed'
    foreach ($bad in @('3.8', '3.8.0.1', 'v3.8.0', '3.8.65535')) { Assert-Refused { New-Composition $pr6 (New-Dir) @{ Version = $bad } } "C invalid version $bad refused" 'composition_version_invalid' }
    $case = Copy-Tree $composition; $d = Set-TrustedLedger $case { param($l) $l.version = '3.8.1' }
    Assert-Refused { Test-Composition $case $d } 'C TRUSTED-MALFORMED ledger version refused' 'composition_version_mismatch'

    # --- D: RID / platform ------------------------------------------------------
    Assert-Refused { New-Composition $pr6 (New-Dir) @{ TargetRuntime = 'win-arm64' } } 'D non win-x64 composition refused' 'composition_target_runtime_unsupported'
    $case = Copy-Tree $composition; $d = Set-TrustedLedger $case { param($l) $l.target_runtime = 'win-arm64' }
    Assert-Refused { Test-Composition $case $d } 'D TRUSTED-MALFORMED ledger RID refused' 'composition_target_runtime_mismatch'
    $case = Copy-Tree $composition
    $hostManifest = Join-Path $case 'router-host/router-host-release-manifest.json'
    $m = Get-Content -LiteralPath $hostManifest -Raw | ConvertFrom-Json; $m.target_runtime = 'win-arm64'; $m | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $hostManifest
    $hostSha = Get-Sha $hostManifest
    $d = Set-TrustedLedger $case { param($l) $l.components.router_host.manifest_sha256 = $hostSha }
    Assert-Refused { Test-Composition $case $d } 'D TRUSTED-MALFORMED Host manifest RID refused by the independent PR9 verifier' 'composition_host_verification_failed'
    Assert-Refused { & $own { Assert-RouterCompositionPlatform -IsWindowsPlatform $true -Architecture ([Runtime.InteropServices.Architecture]::Arm64) } } 'D UNIT(injected platform facts) Windows ARM64 refused (D3)' 'composition_platform_unsupported'
    Assert-Refused { & $own { Assert-RouterCompositionPlatform -IsWindowsPlatform $false -Architecture ([Runtime.InteropServices.Architecture]::X64) } } 'D UNIT(injected platform facts) non-Windows x64 refused (D3)' 'composition_platform_unsupported'
    $null = & $own { Assert-RouterCompositionPlatform }
    Assert-True $true 'D real platform (Windows x64) accepted'

    # --- E: digests -------------------------------------------------------------
    foreach ($bad in @($digest.ToUpperInvariant(), $digest.Substring(1), '', ('0' * 64), $fullReceipt.composition_sha256, $pr6.package)) {
        Assert-Refused { Test-Composition $composition $bad } "E untrusted composition digest refused ($($bad.Length) chars)" 'expected_composition_digest_required|composition_ledger_digest_mismatch'
    }
    Assert-Refused { New-Composition $pr6 (New-Dir) @{ ExpectedSourceManifestSha256 = ('0' * 64) } } 'E wrong external PR6 manifest digest refused' 'composition_source_manifest_digest_mismatch'
    Assert-Refused { New-Composition $pr6 (New-Dir) @{ ExpectedSourcePackageSha256 = ('0' * 64) } } 'E wrong external PR6 package digest refused' 'Unexpected product or package digest'
    Assert-Refused { New-Composition $pr6 (New-Dir) @{ ExpectedHostManifestSha256 = ('0' * 64) } } 'E wrong external Host manifest digest refused' 'composition_host_verification_failed'
    Assert-Refused { New-Composition $pr6 (New-Dir) @{ ExpectedHostPackageSha256 = ('0' * 64) } } 'E wrong external Host payload digest refused' 'composition_host_verification_failed'
    Assert-Refused { New-Composition $pr6 (New-Dir) @{ ExpectedHostPackageSha256 = ('0' * 63) } } 'E malformed component digest refused' 'expected_component_digest_required'

    # --- F: manifest metadata ---------------------------------------------------
    $tamperedPr6 = Copy-Tree $pr6.root
    $tamperedManifest = Join-Path $tamperedPr6 'release-manifest.json'
    $m = Get-Content -LiteralPath $tamperedManifest -Raw | ConvertFrom-Json; $m.source_commit = $commit2
    $m | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $tamperedManifest -Encoding UTF8
    $pr6Alone = & $own { param($r, $d) Get-RouterVerifiedPackage $r $d } $tamperedPr6 $pr6.package
    Assert-True ($pr6Alone.release.source_commit -ceq $commit2) 'F documented PR6 gap: package digest alone does not bind manifest metadata'
    Assert-Refused { New-Composition ([pscustomobject]@{ root = $tamperedPr6; package = $pr6.package; manifest = $pr6.manifest }) (New-Dir) } 'F composition binds PR6 metadata through the external manifest digest' 'composition_source_manifest_digest_mismatch'
    $case = Copy-Tree $composition; $p = Join-Path $case 'source/release-manifest.json'
    $m = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json; $m.version = '3.8.1'; $m | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $p -Encoding UTF8
    Assert-Refused { Test-Composition $case $digest } 'F composed PR6 manifest metadata tampering refused' 'composition_ledger_digest_mismatch|composition_source_manifest_digest_mismatch'
    $case = Copy-Tree $composition; $p = Join-Path $case 'router-host/router-host-release-manifest.json'
    $m = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json; $m.version = '3.8.1'; $m | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $p
    Assert-Refused { Test-Composition $case $digest } 'F composed Host manifest metadata tampering refused' 'composition_host_verification_failed'
    $case = Copy-Tree $composition; $p = Join-Path $case 'release-composition.json'
    [IO.File]::WriteAllText($p, ([IO.File]::ReadAllText($p)).Replace('"version":"3.8.0"', '"version":"3.8.1"'))
    Assert-Refused { Test-Composition $case $digest } 'F ledger metadata tampering without the trusted digest refused' 'composition_ledger_digest_mismatch'
    $mutations = [ordered]@{
        'source_dirty' = { param($l) $l.components.source.source_dirty = $true }
        'unknown field' = { param($l) $l | Add-Member -NotePropertyName surprise -NotePropertyValue 'x' }
        'schema' = { param($l) $l.schema_version = 2 }
        'kind' = { param($l) $l.kind = 'other' }
        'entries digest' = { param($l) $l.entries_sha256 = ('0' * 64) }
        'file count' = { param($l) $l.file_count = 1 }
        'entry identity' = { param($l) $l.components.router_host.entry_sha256 = ('0' * 64) }
        'file hash' = { param($l) $l.files[0].sha256 = ('0' * 64) }
        'file size' = { param($l) $l.files[0].size = 1 }
    }
    foreach ($name in $mutations.Keys) {
        $case = Copy-Tree $composition; $d = Set-TrustedLedger $case $mutations[$name]
        Assert-Refused { Test-Composition $case $d } "F TRUSTED-MALFORMED ledger $name refused"
    }

    # --- G: file tampering ------------------------------------------------------
    $case = Copy-Tree $composition; 'tampered' | Set-Content -LiteralPath (Join-Path $case 'source/README.md')
    Assert-Refused { Test-Composition $case $digest } 'G tampered PR6 payload refused' 'PR6 package verification failed'
    $case = Copy-Tree $composition; 'tampered' | Set-Content -LiteralPath (Join-Path $case 'router-host/Router.Host.dll')
    Assert-Refused { Test-Composition $case $digest } 'G tampered Host payload refused' 'composition_host_verification_failed'

    # --- H: unregistered files and reserved names -------------------------------
    foreach ($extra in @('extra.txt', 'router-install-ownership.json', 'router-uninstall-progress.json', 'router-install-binding.json')) {
        $case = Copy-Tree $composition; 'x' | Set-Content -LiteralPath (Join-Path $case $extra)
        Assert-Refused { Test-Composition $case $digest } "H unregistered root file $extra refused" 'composition_unexpected_root_entry'
    }
    $case = Copy-Tree $composition; $null = New-Item -ItemType Directory -Path (Join-Path $case '.router-composition-stage-x')
    Assert-Refused { Test-Composition $case $digest } 'H stray root directory refused' 'composition_unexpected_root_entry'
    foreach ($extra in @('source/extra.txt', 'router-host/extra.txt', 'source/installer/release-manifest.json')) {
        $case = Copy-Tree $composition; 'x' | Set-Content -LiteralPath (Join-Path $case $extra)
        Assert-Refused { Test-Composition $case $digest } "H unregistered component file $extra refused" 'composition_unregistered_file'
    }
    $case = Copy-Tree $composition; 'x' | Set-Content -LiteralPath (Join-Path $case 'source/installer/release-manifest.json')
    $null = & $own { param($r, $d) Get-RouterVerifiedPackage $r $d } (Join-Path $case 'source') $pr6.package
    Assert-True $true 'H documented PR6 gap: PR6 alone ignores a nested release-manifest.json (composition refuses it above)'
    foreach ($extra in @('source/empty', 'router-host/obj')) {
        $case = Copy-Tree $composition; $null = New-Item -ItemType Directory -Path (Join-Path $case $extra)
        Assert-Refused { Test-Composition $case $digest } "H unregistered directory $extra refused" 'composition_unregistered_directory'
    }

    # --- I / J: path traversal and case collision (TRUSTED-MALFORMED) ------------
    foreach ($unsafe in @('../outside.txt', 'source/../README.md', 'source\README.md', 'source/README.md:ads', 'source/CON', 'source/config.toml', 'source/logs/x.txt', 'other/README.md', '/abs.txt', 'C:/abs.txt', 'source/README.md.')) {
        $case = Copy-Tree $composition
        $d = Set-TrustedLedger $case { param($l) ($l.files | Where-Object { $_.path -ceq 'source/README.md' }).path = $unsafe }
        Assert-Refused { Test-Composition $case $d } "I unsafe ledger path refused: $unsafe"
    }
    $case = Copy-Tree $composition
    $d = Set-TrustedLedger $case { param($l) $copy = ($l.files | Where-Object { $_.path -ceq 'source/README.md' }).PSObject.Copy(); $copy.path = 'source/readme.md'; $l.files += $copy }
    Assert-Refused { Test-Composition $case $d } 'J case-colliding ledger entry refused' 'composition_path_collision'
    $case = Copy-Tree $composition
    $d = Set-TrustedLedger $case { param($l) $l.files += $l.files[0] }
    Assert-Refused { Test-Composition $case $d } 'J duplicate ledger entry refused' 'composition_path_collision'

    # --- K: reparse points (junctions need no privilege) ------------------------
    $outside = New-Dir 'x'; 'outside user bytes' | Set-Content -LiteralPath (Join-Path $outside 'user.txt')
    $case = Copy-Tree $composition; $link = Join-Path $case 'source/linked'
    $null = New-Item -ItemType Junction -Path $link -Target $outside; $links.Add($link)
    Assert-Refused { Test-Composition $case $digest } 'K junction inside composition refused' 'Linked entry'
    $case = Copy-Tree $composition; $configDir = Join-Path $case 'router-host/config'
    Move-Item -LiteralPath $configDir -Destination (Join-Path $temp 'saved-config')
    $null = New-Item -ItemType Junction -Path $configDir -Target (Join-Path $temp 'saved-config'); $links.Add($configDir)
    Assert-Refused { Test-Composition $case $digest } 'K Host directory replaced by junction refused' 'Linked entry'
    $linkedRoot = Join-Path $temp 'linked-root'
    $null = New-Item -ItemType Junction -Path $linkedRoot -Target (Copy-Tree $composition); $links.Add($linkedRoot)
    Assert-Refused { Test-Composition $linkedRoot $digest } 'K junction composition root refused' 'Reparse point'
    $linkedOut = Join-Path $temp 'linked-out'
    $null = New-Item -ItemType Junction -Path $linkedOut -Target (New-Dir); $links.Add($linkedOut)
    Assert-Refused { New-Composition $pr6 $linkedOut } 'K junction output root refused' 'Reparse point'
    $linkedPr6 = Copy-Tree $pr6.root; $link = Join-Path $linkedPr6 'linked'
    $null = New-Item -ItemType Junction -Path $link -Target $outside; $links.Add($link)
    Assert-Refused { New-Composition ([pscustomobject]@{ root = $linkedPr6; package = $pr6.package; manifest = $pr6.manifest }) (New-Dir) } 'K junction inside PR6 input refused' 'Linked entry'
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot (Join-Path $linkedOut 'install') -ExpectedPackageSha256 $digest } 'K install below a junction ancestor refused' 'Reparse point'
    Assert-True ((Get-Content -LiteralPath (Join-Path $outside 'user.txt') -Raw).Trim() -eq 'outside user bytes' -and @(Get-ChildItem -LiteralPath $outside -Force).Count -eq 1) 'K link attacks leave the outside directory unchanged'

    # --- L: hard links ----------------------------------------------------------
    $case = Copy-Tree $composition
    $null = New-Item -ItemType HardLink -Path (Join-Path $outside 'alias.md') -Target (Join-Path $case 'source/README.md')
    Assert-Refused { Test-Composition $case $digest } 'L hard-linked composed file refused' 'composition_file_identity_refused'
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $case -InstallRoot (Join-Path $temp 'hardlink-install') -ExpectedPackageSha256 $digest } 'L install from a hard-linked composition refused' 'composition_file_identity_refused'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $temp 'hardlink-install'))) 'L refused install leaves no destination'
    [IO.File]::Delete((Join-Path $outside 'alias.md'))
    $linkedInput = Copy-Tree $pr6.root
    $null = New-Item -ItemType HardLink -Path (Join-Path $outside 'alias-input.md') -Target (Join-Path $linkedInput 'README.md')
    Assert-Refused { New-Composition ([pscustomobject]@{ root = $linkedInput; package = $pr6.package; manifest = $pr6.manifest }) (New-Dir) } 'L hard-linked PR6 input refused before copying' 'composition_file_identity_refused'
    [IO.File]::Delete((Join-Path $outside 'alias-input.md'))

    # --- M / N: interrupted build and leftover stage ----------------------------
    $faultOut = New-Dir
    $inputBaseline = (Get-TreeHash $pr6.root) + (Get-TreeHash $hostRoot)
    & (Get-Module router-release-composition) {
        # FAULT-INJECTION: the third copy fails, as an interrupted build would.
        $script:Lr15Copies = 0; $script:Lr15RealCopy = ${function:Copy-RouterCompositionFile}
        function script:Copy-RouterCompositionFile { param($s, $t, $z, $h) $script:Lr15Copies++; if ($script:Lr15Copies -eq 3) { throw 'FAULT-INJECTION interrupted copy' }; & $script:Lr15RealCopy $s $t $z $h }
    }
    $script:FaultInjections++
    try { Assert-Refused { New-Composition $pr6 $faultOut } 'M interrupted build refused' 'FAULT-INJECTION' }
    finally { Import-Module $compositionPath -Force }
    $stage = [string]$script:LastFailureData['composition_stage']
    $stages = @(Get-ChildItem -LiteralPath $faultOut -Directory -Force -Filter '.router-composition-stage-*')
    Assert-True ($stages.Count -eq 1 -and $stages[0].FullName -eq $stage -and @(Get-ChildItem -LiteralPath $faultOut -Force).Count -eq 1) 'M interrupted build publishes nothing and retains exactly one stage'
    Assert-True (((Get-TreeHash $pr6.root) + (Get-TreeHash $hostRoot)) -ceq $inputBaseline) 'M inputs unchanged after interruption'
    $stageBaseline = Get-TreeHash $stage
    $retry = New-Composition $pr6 $faultOut
    Assert-True ($retry.composition_sha256 -ceq $digest -and (Get-TreeHash $stage) -ceq $stageBaseline) 'N retry succeeds beside the retained stage, which is never adopted or cleaned'
    Assert-Refused { Test-Composition $stage $digest } 'N leftover stage never verifies as a composition'
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $stage -InstallRoot (Join-Path $temp 'stage-install') -ExpectedPackageSha256 $digest } 'N leftover stage cannot be installed'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $temp 'stage-install'))) 'N refused stage install leaves no destination'
    $faultParent = New-Dir 'i'
    $faultPackage = Test-Composition $composition $digest
    $faultPackage.files[0].sha256 = ('0' * 64)
    & $own {
        # FAULT-INJECTION: post-verification copy mismatch during composition install.
        param($fake)
        $script:Lr15Fault = $fake; $script:Lr15RealVerify = ${function:Get-RouterVerifiedComposition}
        function script:Get-RouterVerifiedComposition { param($CompositionRoot, $ExpectedCompositionSha256) return $script:Lr15Fault }
    } $faultPackage
    $script:FaultInjections++
    try { Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot (Join-Path $faultParent 'install') -ExpectedPackageSha256 $digest } 'N interrupted composition install refused' 'changed during copy' }
    finally { & $own { Set-Item -Path function:script:Get-RouterVerifiedComposition -Value $script:Lr15RealVerify } }
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $faultParent 'install')) -and @(Get-ChildItem -LiteralPath $faultParent -Directory -Force -Filter '.router-install-stage-*').Count -eq 1) 'N interrupted install publishes nothing and retains its stage'

    # --- W / V: installation ownership and removal plans ------------------------
    $installRoot = Join-Path (New-Dir 'i') 'install'
    $install = Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot $installRoot -ExpectedPackageSha256 $digest
    $ownershipJson = Get-Content -LiteralPath (Join-Path $installRoot 'router-install-ownership.json') -Raw | ConvertFrom-Json
    $verified = Test-Composition $composition $digest
    Assert-True ((($ownershipJson.PSObject.Properties.Name | Sort-Object) -join ',') -ceq 'files,install_root,installation_id,managed_config,package_sha256,product,schema_version,source_commit,version' -and
        $ownershipJson.schema_version -eq 1 -and $ownershipJson.package_sha256 -ceq $digest -and $ownershipJson.source_commit -ceq $commit -and $ownershipJson.version -ceq '3.8.0' -and
        @($ownershipJson.managed_config).Count -eq 0 -and (($ownershipJson.files.path | Sort-Object) -join '|') -ceq (($verified.files.path | Sort-Object) -join '|')) 'W composition installs only after full verification with the unchanged 9-field ownership record'
    $planArgs = @{ PackageRoot = $composition; InstallRoot = $installRoot; ExpectedPackageSha256 = $digest; ExpectedInstallationId = [guid]$install.installation_id }
    $plan = Get-RouterOwnedRemovalPlan @planArgs
    Assert-True ($plan.delete_files.Count -eq ($verified.files.Count + 1) -and $plan.preserve_files.Count -eq 0 -and $plan.delete_directories.Count -eq 0 -and -not $plan.execution_permitted) 'W composition removal plan lists exactly the owned files; nothing executes'
    'user sentinel' | Set-Content -LiteralPath (Join-Path $installRoot 'config.toml')
    $null = New-Item -ItemType Directory -Path (Join-Path $installRoot 'logs'); 'log' | Set-Content -LiteralPath (Join-Path $installRoot 'logs/run.log')
    $plan = Get-RouterOwnedRemovalPlan @planArgs
    Assert-True ($plan.preserve_files.Count -eq 2 -and (Join-Path $installRoot 'config.toml') -notin $plan.delete_files) 'W user files added later are preserved, never owned'
    $installedHost = Get-VerifiedRouterHostRelease -ReleaseRoot (Join-Path $installRoot 'router-host') -ExpectedManifestSha256 $hostReceipt.manifest_sha256 -ExpectedPackageSha256 $hostReceipt.package_sha256 -ExpectedVersion '3.8.0' -ExpectedSourceCommit $commit
    Assert-True (-not $installedHost.installation_permitted) 'W installed router-host/ still verifies as the exact PR9 release (reserved for later identity binding)'
    $defaults = Get-Content -LiteralPath (Join-Path $installRoot 'router-host/config/router.defaults.json') -Raw | ConvertFrom-Json
    Assert-True ($defaults.mode -ceq 'direct' -and $defaults.local_router.enabled -eq $false) 'Z installed Host defaults remain Direct Mode / Router disabled'
    $wrong = $planArgs.Clone(); $wrong.ExpectedInstallationId = [guid]::NewGuid()
    Assert-Refused { Get-RouterOwnedRemovalPlan @wrong } 'W wrong installation identity refused'
    $wrong = $planArgs.Clone(); $wrong.ExpectedPackageSha256 = $pr6.package
    Assert-Refused { Get-RouterOwnedRemovalPlan @wrong } 'W composition plan with a PR6 digest refused'
    $fullInstall = Join-Path (New-Dir 'i') 'install'
    $fullInstalled = Install-RouterOwnedPackage -PackageRoot $fullReceipt.composition_root -InstallRoot $fullInstall -ExpectedPackageSha256 $fullReceipt.composition_sha256
    $fullPlan = Get-RouterOwnedRemovalPlan -PackageRoot $fullReceipt.composition_root -InstallRoot $fullInstall -ExpectedPackageSha256 $fullReceipt.composition_sha256 -ExpectedInstallationId $fullInstalled.installation_id
    Assert-True ($fullPlan.delete_files.Count -eq ($fullVerified.files.Count + 1) -and $fullPlan.preserve_files.Count -eq 0) 'W full product composition installs and plans exactly its owned files'

    $pr6Install = Join-Path (New-Dir 'i') 'install'
    $pr6Receipt = Install-RouterOwnedPackage -PackageRoot $pr6.root -InstallRoot $pr6Install -ExpectedPackageSha256 $pr6.package
    $pr6Ownership = Get-Content -LiteralPath (Join-Path $pr6Install 'router-install-ownership.json') -Raw | ConvertFrom-Json
    $pr6Plan = Get-RouterOwnedRemovalPlan -PackageRoot $pr6.root -InstallRoot $pr6Install -ExpectedPackageSha256 $pr6.package -ExpectedInstallationId $pr6Receipt.installation_id
    Assert-True ($pr6Ownership.package_sha256 -ceq $pr6.package -and @($pr6Ownership.files).Count -eq ($small.Count + 1) -and $pr6Plan.delete_files.Count -eq ($small.Count + 2)) 'V original PR6 installation and removal plan still work'
    Assert-Refused { Get-RouterOwnedRemovalPlan -PackageRoot $composition -InstallRoot $pr6Install -ExpectedPackageSha256 $digest -ExpectedInstallationId $pr6Receipt.installation_id } 'V PR6 installation cannot be planned against a composition'
    Assert-Refused { Get-RouterOwnedRemovalPlan -PackageRoot $pr6.root -InstallRoot $installRoot -ExpectedPackageSha256 $pr6.package -ExpectedInstallationId $install.installation_id } 'V composition installation cannot be planned against a PR6 package'

    # --- O / P: destinations and disjoint paths (D4) ----------------------------
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot $installRoot -ExpectedPackageSha256 $digest } 'O repeat install refuses the existing destination' 'already exists'
    $existing = New-Dir 'e'; 'keep' | Set-Content -LiteralPath (Join-Path $existing 'user.txt')
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot $existing -ExpectedPackageSha256 $digest } 'O existing user directory is never adopted' 'already exists'
    Assert-True ((Get-Content -LiteralPath (Join-Path $existing 'user.txt') -Raw).Trim() -eq 'keep' -and @(Get-ChildItem -LiteralPath $existing -Force).Count -eq 1) 'O existing user directory untouched'
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot (New-Dir 'e') -ExpectedPackageSha256 $digest } 'O existing empty directory is never adopted' 'already exists'
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot (Join-Path $composition 'nested-install') -ExpectedPackageSha256 $digest } 'P install target inside the package refused' 'install_target_overlaps_package'
    $null = Test-Composition $composition $digest
    Assert-True $true 'P refused nested install left the composition intact'
    Assert-Refused { New-Composition $pr6 $pr6.root } 'P output equal to PR6 input refused' 'composition_paths_overlap'
    Assert-Refused { New-Composition $pr6 $hostRoot } 'P output equal to Host input refused' 'composition_paths_overlap'
    Assert-Refused { New-Composition $pr6 (Split-Path -Parent $pr6.root) } 'P output containing an input refused' 'composition_paths_overlap'
    Assert-Refused { New-Composition $pr6 (New-Dir) @{ HostReleaseRoot = $pr6.root } } 'P overlapping inputs refused' 'composition_paths_overlap'
    $insideExecutor = Join-Path $scripts 'lr15c-must-not-exist'
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot $insideExecutor -ExpectedPackageSha256 $digest } 'P install target inside the trusted executor refused' 'verifier_inside_untrusted_tree'
    Assert-True (-not (Test-Path -LiteralPath $insideExecutor) -and @(Get-ChildItem -LiteralPath $scripts -Force -Filter '.router-*').Count -eq 0) 'P nothing was written into the executor directory'

    # --- Q / R / S: trusted verifier bootstrap ---------------------------------
    Assert-Refused { & $own { param($c) Assert-RouterTrustedExecutor @($c) -ExecutorRoot (Join-Path $c 'source/installer/scripts') } $fullReceipt.composition_root } 'Q UNIT(injected executor path) executor inside the package refused' 'verifier_inside_untrusted_tree'
    Assert-Refused { & $own { param($c) Assert-RouterTrustedExecutor @($c) -HostProcessPath (Join-Path $c 'source/pwsh.exe') } $fullReceipt.composition_root } 'Q UNIT(injected host path) PowerShell host inside the package refused' 'verifier_host_inside_untrusted_tree'
    $selfTarget = Join-Path (New-Dir 'i') 'install'
    $selfModule = Join-Path $fullReceipt.composition_root 'source/installer/scripts/router-install-ownership.psm1'
    $q = Invoke-Child @"
try {
    Import-Module '$selfModule'
    Install-RouterOwnedPackage -PackageRoot '$($fullReceipt.composition_root)' -InstallRoot '$selfTarget' -ExpectedPackageSha256 '$($fullReceipt.composition_sha256)' | Out-Null
    Write-Output ('RESULT ' + (@{ refused = `$false; message = '' } | ConvertTo-Json -Compress))
}
catch { Write-Output ('RESULT ' + (@{ refused = `$true; message = `$_.Exception.Message } | ConvertTo-Json -Compress)) }
"@
    Assert-True ($null -ne $q.result -and $q.result.refused -and $q.result.message -match 'verifier_inside_untrusted_tree' -and -not (Test-Path -LiteralPath $selfTarget)) "Q REAL the package's own verifier copy refuses to authenticate its own package [$(if ($q.result) { $q.result.message })]"

    $decoyDir = New-Dir 'd'; $decoySentinel = Join-Path $temp 'decoy-used.txt'
    Set-Content -LiteralPath (Join-Path $decoyDir 'router-host-release.psm1') -Value @"
function Get-VerifiedRouterHostRelease { [IO.File]::WriteAllText('$decoySentinel', 'decoy'); throw 'decoy' }
Export-ModuleMember -Function Get-VerifiedRouterHostRelease
"@
    $r = Invoke-Child @"
Import-Module '$(Join-Path $decoyDir 'router-host-release.psm1')'
Import-Module '$ownershipPath'
`$own = Get-Module router-install-ownership
`$v = & `$own { param(`$r, `$d) Get-RouterVerifiedComposition -CompositionRoot `$r -ExpectedCompositionSha256 `$d } '$composition' '$digest'
`$bound = & `$own { @(Get-Module router-host-release -All | ForEach-Object Path) }
Write-Output ('RESULT ' + (@{ ok = (`$v.release.package_sha256 -ceq '$digest'); bound = `$bound } | ConvertTo-Json -Compress))
"@
    Assert-True ($null -ne $r.result -and $r.result.ok -and -not (Test-Path -LiteralPath $decoySentinel) -and (@($r.result.bound) -contains $hostModulePath)) 'R a same-named decoy module is never used; the PR9 verifier binds to the trusted absolute path'

    $evilPr6 = Copy-Tree $pr6.root; $evilSentinel = Join-Path $temp 'package-script-executed.txt'
    $evilScript = Join-Path $evilPr6 'installer/scripts/build-release-package.ps1'
    Set-Content -LiteralPath $evilScript -Value "[IO.File]::WriteAllText('$evilSentinel', 'executed'); exit 0"
    # TRUSTED-MALFORMED: re-sign the PR6 package as its builder so that only the
    # "never execute package scripts" property decides the outcome.
    $script:TrustedMalformed++
    $evilManifestPath = Join-Path $evilPr6 'release-manifest.json'
    $evilManifest = Get-Content -LiteralPath $evilManifestPath -Raw | ConvertFrom-Json
    $evilEntry = $evilManifest.files | Where-Object { $_.path -ceq 'installer/scripts/build-release-package.ps1' }
    $evilEntry.size = (Get-Item -LiteralPath $evilScript).Length; $evilEntry.sha256 = Get-Sha $evilScript
    $evilManifest.package_sha256 = Get-Pr6Digest $evilManifest.files
    $evilManifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $evilManifestPath -Encoding UTF8
    $evilReceipt = New-Composition ([pscustomobject]@{ root = $evilPr6; package = $evilManifest.package_sha256; manifest = (Get-Sha $evilManifestPath) }) (New-Dir)
    $null = Test-Composition $evilReceipt.composition_root $evilReceipt.composition_sha256
    $null = Install-RouterOwnedPackage -PackageRoot $evilReceipt.composition_root -InstallRoot (Join-Path (New-Dir 'i') 'install') -ExpectedPackageSha256 $evilReceipt.composition_sha256
    Assert-Refused { New-Composition ([pscustomobject]@{ root = $evilPr6; package = $pr6.package; manifest = $pr6.manifest }) (New-Dir) } 'S the replaced in-package verifier is refused under the original trusted digests'
    Assert-True (-not (Test-Path -LiteralPath $evilSentinel)) 'S the in-package verifier script is never executed (build, verify and install use the executor copy)'

    # --- X: repeated import and load order (fresh child processes) --------------
    $emptyTemp = New-Dir 't'
    $xBody = @"
Import-Module '$ownershipPath'
`$files = @(Get-ChildItem -LiteralPath '$emptyTemp' -Force -Recurse).Count
`$hostLoaded = @(Get-Module router-host-release).Count
`$children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=`$PID" | Where-Object Name -ne 'conhost.exe').Count
Write-Output ('RESULT ' + (@{ files = `$files; host = `$hostLoaded; children = `$children } | ConvertTo-Json -Compress))
"@
    $x = Invoke-Child $xBody @{ TEMP = $emptyTemp; TMP = $emptyTemp }
    Assert-True ($null -ne $x.result -and $x.result.files -eq 0 -and $x.result.host -eq 0 -and $x.result.children -eq 0) 'X importing the ownership module has no file, module or process side effect'
    $orders = [ordered]@{
        'ownership only' = "Import-Module '$ownershipPath'"
        'host release first' = "Import-Module '$hostModulePath'; Import-Module '$ownershipPath'"
        'composition then ownership -Force' = "Import-Module '$compositionPath'; Import-Module '$ownershipPath' -Force"
        'lifecycle style host -Force' = "Import-Module '$hostModulePath' -Force; Import-Module '$ownershipPath'"
        'ownership -Force twice' = "Import-Module '$ownershipPath' -Force; Import-Module '$ownershipPath' -Force"
    }
    foreach ($name in $orders.Keys) {
        $o = Invoke-Child @"
$($orders[$name])
`$own = @(Get-Module router-install-ownership)
`$v = & `$own[0] { param(`$r, `$d) Get-RouterVerifiedComposition -CompositionRoot `$r -ExpectedCompositionSha256 `$d } '$composition' '$digest'
`$p = & `$own[0] { param(`$r, `$d) Get-RouterVerifiedInstallSource `$r `$d } '$($pr6.root)' '$($pr6.package)'
`$bound = & `$own[0] { @(Get-Module router-host-release | ForEach-Object Path) }
Write-Output ('RESULT ' + (@{ instances = `$own.Count; ok = (`$v.release.package_sha256 -ceq '$digest' -and `$p.release.package_sha256 -ceq '$($pr6.package)'); exports = ((@(`$own[0].ExportedFunctions.Keys) | Sort-Object) -join ','); bound = `$bound; private = [bool](Get-Command Get-RouterVerifiedComposition -ErrorAction SilentlyContinue) } | ConvertTo-Json -Compress))
"@
        Assert-True ($null -ne $o.result -and $o.result.instances -eq 1 -and $o.result.ok -and -not $o.result.private -and
            $o.result.exports -ceq 'Get-RouterOwnedRemovalPlan,Install-RouterOwnedPackage,Uninstall-RouterOwnedPackage' -and @($o.result.bound) -contains $hostModulePath) "X load order '$name' is safe and binds the trusted verifier"
    }

    # --- C4: wrong source kinds -------------------------------------------------
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $hostRoot -InstallRoot (Join-Path $temp 'host-install') -ExpectedPackageSha256 $hostReceipt.package_sha256 } 'C4 bare PR9 Host release is not installable' 'PR6 package verification failed'
    $ambiguous = Copy-Tree $pr6.root; Copy-Item -LiteralPath (Join-Path $composition 'release-composition.json') -Destination $ambiguous
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $ambiguous -InstallRoot (Join-Path $temp 'ambiguous-install') -ExpectedPackageSha256 $pr6.package } 'C4 package carrying both ledgers refused' 'install_source_kind_ambiguous'
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $pr6.root -InstallRoot (Join-Path $temp 'kind-1') -ExpectedPackageSha256 $digest } 'C4 PR6 package with a composition digest refused'
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot (Join-Path $temp 'kind-2') -ExpectedPackageSha256 $pr6.package } 'C4 composition with a PR6 digest refused' 'composition_ledger_digest_mismatch'
    Assert-Refused { Install-RouterOwnedPackage -PackageRoot (Join-Path $composition 'source') -InstallRoot (Join-Path $temp 'kind-3') -ExpectedPackageSha256 $digest } 'C4 composed source/ subtree with the composition digest refused'
    Assert-True (@(@('host-install', 'ambiguous-install', 'kind-1', 'kind-2', 'kind-3') | Where-Object { Test-Path -LiteralPath (Join-Path $temp $_) }).Count -eq 0) 'C4 refusals leave no destination'

    # --- Y: PR8 uninstall stays fail-closed for compositions --------------------
    $before = Get-TreeHash $installRoot
    $guard = [Lr15CompositionGuard]::new()
    $case = @{ PackageRoot = $composition; InstallRoot = $installRoot; ExpectedPackageSha256 = $digest; ExpectedInstallationId = [guid]$install.installation_id }
    Assert-Refused { Uninstall-RouterOwnedPackage @case } 'Y composition uninstall dry run refused without the uninstall transaction runtime (never the PR6 path)' 'composition_uninstall_runtime_unavailable'
    Assert-Refused { Uninstall-RouterOwnedPackage @case -Execute -WhatIf } 'Y composition uninstall -WhatIf refused without the transaction runtime' 'composition_uninstall_runtime_unavailable'
    Assert-Refused { Uninstall-RouterOwnedPackage @case -Execute -Confirm:$false -LifecycleGuard $guard } 'Y composition uninstall execution refused without the transaction runtime' 'composition_uninstall_runtime_unavailable'
    Assert-True ($guard.Acquired -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $installRoot 'router-uninstall-progress.json')) -and (Get-TreeHash $installRoot) -ceq $before) 'Y no lease requested, no progress receipt, every installed byte intact'

    # --- Z: Direct Mode and user state ------------------------------------------
    Assert-True ((Get-TreeHash $codexHome) -ceq $codexBaseline -and @(Get-ChildItem -LiteralPath $codexHome -Recurse -Force).Count -eq 1) 'Z isolated CODEX_HOME sentinel untouched by build, verify, install and plan'
    Assert-True (@(Get-Process -Name 'Router.Host' -ErrorAction SilentlyContinue).Count -eq $routerHostsBefore) 'Z no Router Host process was started'

    $timer.Stop()
    Write-Host "COMPOSITION_CLAIMS signature=none publisher_identity=none reproducibility=same-complete-inputs-only stopped_lease=not-implemented uninstall=fail-closed"
    Write-Host "COMPOSITION_SUMMARY PASS=$passes FAIL=$($failures.Count) WindowsNative=True real_host_publishes=1 publish_seconds=$([int]$publishTimer.Elapsed.TotalSeconds) elapsed_seconds=$([int]$timer.Elapsed.TotalSeconds) full_package_files=$($fullVerified.files.Count) fault_injections=$($script:FaultInjections) trusted_malformed_fixtures=$($script:TrustedMalformed) host_mocks=0"
    if ($failures.Count) { exit 1 }
    Write-Host 'Router release composition validation PASSED'
}
finally {
    $env:CODEX_HOME = $savedCodexHome
    foreach ($link in $links) { if (Test-Path -LiteralPath $link) { (Get-Item -LiteralPath $link -Force).Delete() } }
    # Only the generated test sandbox is removed; production code never deletes.
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
