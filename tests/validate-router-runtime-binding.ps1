param([string]$RepositoryRoot = (Get-Location).Path)
# LR15-BIND2: runtime and process identity binding validation with real artifacts.
#
# Exactly ONE real PR9 win-x64 Host publish per run, a real PR6 package, a real
# LR15 composition and real PR7 installations. Real Router Hosts are started
# ONLY from this run's isolated installations and isolated private CODEX_HOMEs
# through the PR10B lifecycle Start, and are stopped ONLY through the PR10B
# graceful Stop. No process is ever killed. [REAL] cases run against actual
# Windows processes, handles, junctions and kernel objects; [UNIT] cases are
# static or input-validation checks. Nothing is mocked.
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
    Write-Host 'RUNTIME_BINDING_SUMMARY BLOCKED: runtime binding verification requires Windows x64; no case was run'
    exit 1
}

$scripts = [IO.Path]::GetFullPath((Join-Path $RepositoryRoot 'installer/scripts'))
$bindingPath = Join-Path $scripts 'router-runtime-binding.psm1'
$bindingNativePath = Join-Path $scripts 'router-runtime-binding.cs'
$identityPath = Join-Path $scripts 'router-install-identity.psm1'
$ownershipPath = Join-Path $scripts 'router-install-ownership.psm1'
$compositionPath = Join-Path $scripts 'router-release-composition.psm1'
$hostModulePath = Join-Path $scripts 'router-host-release.psm1'
$lifecycleScript = Join-Path $scripts 'router-lifecycle.ps1'
$pr6Builder = Join-Path $scripts 'build-release-package.ps1'
$pwsh = (Get-Process -Id $PID).Path

# Test-only token helper. .NET enables SeDebugPrivilege on its own whenever the
# token holds it (ProcessManager static constructor), so an elevated verifier
# bypasses a process DACL. Case I therefore measures the verifier token and runs
# its fail-closed check in a child that removes the privilege from ITS OWN token.
$tokenHelperSource = @'
public static class Bind2TestToken {
    [System.Runtime.InteropServices.DllImport("kernel32.dll")] private static extern System.IntPtr GetCurrentProcess();
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] private static extern bool CloseHandle(System.IntPtr h);
    [System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(System.IntPtr process, uint access, out System.IntPtr token);
    [System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError = true)] private static extern bool GetTokenInformation(System.IntPtr token, int cls, System.IntPtr buffer, int length, out int returned);
    [System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Unicode)] private static extern bool LookupPrivilegeValueW(string system, string name, out long luid);
    [System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError = true)] private static extern bool AdjustTokenPrivileges(System.IntPtr token, bool disableAll, byte[] state, int length, System.IntPtr previous, System.IntPtr returned);
    [System.Runtime.InteropServices.DllImport("advapi32.dll")] private static extern System.IntPtr GetSidSubAuthority(System.IntPtr sid, uint index);
    [System.Runtime.InteropServices.DllImport("advapi32.dll")] private static extern System.IntPtr GetSidSubAuthorityCount(System.IntPtr sid);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] private static extern System.IntPtr OpenProcess(uint access, bool inherit, int pid);

    private const uint TokenQuery = 0x0008, TokenAdjustPrivileges = 0x0020;
    private const int TokenPrivileges = 3, TokenElevation = 20, TokenIntegrityLevel = 25, TokenElevationType = 18;

    private static byte[] Query(System.IntPtr token, int cls) {
        int needed; GetTokenInformation(token, cls, System.IntPtr.Zero, 0, out needed);
        if (needed <= 0) throw new System.ComponentModel.Win32Exception(System.Runtime.InteropServices.Marshal.GetLastWin32Error());
        System.IntPtr buffer = System.Runtime.InteropServices.Marshal.AllocHGlobal(needed);
        try {
            if (!GetTokenInformation(token, cls, buffer, needed, out needed)) throw new System.ComponentModel.Win32Exception(System.Runtime.InteropServices.Marshal.GetLastWin32Error());
            if (cls == TokenIntegrityLevel) {
                System.IntPtr sid = System.Runtime.InteropServices.Marshal.ReadIntPtr(buffer);
                byte count = System.Runtime.InteropServices.Marshal.ReadByte(GetSidSubAuthorityCount(sid));
                return System.BitConverter.GetBytes(System.Runtime.InteropServices.Marshal.ReadInt32(GetSidSubAuthority(sid, (uint)(count - 1))));
            }
            byte[] copy = new byte[needed]; System.Runtime.InteropServices.Marshal.Copy(buffer, copy, 0, needed); return copy;
        } finally { System.Runtime.InteropServices.Marshal.FreeHGlobal(buffer); }
    }

    // "absent", "present-disabled" or "enabled", for this process's own primary token.
    public static string DebugPrivilegeState() {
        long luid; if (!LookupPrivilegeValueW(null, "SeDebugPrivilege", out luid)) throw new System.ComponentModel.Win32Exception(System.Runtime.InteropServices.Marshal.GetLastWin32Error());
        System.IntPtr token; if (!OpenProcessToken(GetCurrentProcess(), TokenQuery, out token)) throw new System.ComponentModel.Win32Exception(System.Runtime.InteropServices.Marshal.GetLastWin32Error());
        try {
            byte[] p = Query(token, TokenPrivileges);
            int count = System.BitConverter.ToInt32(p, 0);
            for (int i = 0; i < count; i++) {
                int at = 4 + i * 12;
                if (System.BitConverter.ToInt64(p, at) != luid) continue;
                uint attributes = System.BitConverter.ToUInt32(p, at + 8);
                return (attributes & 0x2u) != 0 ? "enabled" : "present-disabled";
            }
            return "absent";
        } finally { CloseHandle(token); }
    }

    public static string Describe() {
        System.IntPtr token; if (!OpenProcessToken(GetCurrentProcess(), TokenQuery, out token)) throw new System.ComponentModel.Win32Exception(System.Runtime.InteropServices.Marshal.GetLastWin32Error());
        try {
            int elevated = System.BitConverter.ToInt32(Query(token, TokenElevation), 0);
            int elevationType = System.BitConverter.ToInt32(Query(token, TokenElevationType), 0);
            int integrity = System.BitConverter.ToInt32(Query(token, TokenIntegrityLevel), 0);
            return "elevated=" + (elevated != 0) + " elevation_type=" + elevationType + " integrity=0x" + integrity.ToString("x4") + " se_debug=" + DebugPrivilegeState();
        } finally { CloseHandle(token); }
    }

    // Test-only and process-local: removes SeDebugPrivilege from THIS process's own token
    // (SE_PRIVILEGE_REMOVED, irreversible for this process only). No other process, account,
    // policy or system setting changes. Returns the resulting state, which must be "absent".
    public static string RemoveDebugPrivilegeFromThisProcess() {
        long luid; if (!LookupPrivilegeValueW(null, "SeDebugPrivilege", out luid)) throw new System.ComponentModel.Win32Exception(System.Runtime.InteropServices.Marshal.GetLastWin32Error());
        if (DebugPrivilegeState() == "absent") return "absent";
        System.IntPtr token; if (!OpenProcessToken(GetCurrentProcess(), TokenQuery | TokenAdjustPrivileges, out token)) throw new System.ComponentModel.Win32Exception(System.Runtime.InteropServices.Marshal.GetLastWin32Error());
        try {
            byte[] state = new byte[16];
            System.BitConverter.GetBytes(1).CopyTo(state, 0);
            System.BitConverter.GetBytes(luid).CopyTo(state, 4);
            System.BitConverter.GetBytes(0x4u).CopyTo(state, 12);
            if (!AdjustTokenPrivileges(token, false, state, state.Length, System.IntPtr.Zero, System.IntPtr.Zero)) throw new System.ComponentModel.Win32Exception(System.Runtime.InteropServices.Marshal.GetLastWin32Error());
            int error = System.Runtime.InteropServices.Marshal.GetLastWin32Error();
            if (error != 0) throw new System.ComponentModel.Win32Exception(error);
        } finally { CloseHandle(token); }
        return DebugPrivilegeState();
    }

    // Test-only: tries to ENABLE SeDebugPrivilege in this process (what the .NET
    // ProcessManager static constructor does). After SE_PRIVILEGE_REMOVED this must
    // fail with ERROR_NOT_ALL_ASSIGNED (1300). Returns the Win32 result (0 = enabled).
    public static int TryEnableDebugPrivilege() {
        long luid; if (!LookupPrivilegeValueW(null, "SeDebugPrivilege", out luid)) return System.Runtime.InteropServices.Marshal.GetLastWin32Error();
        System.IntPtr token; if (!OpenProcessToken(GetCurrentProcess(), TokenQuery | TokenAdjustPrivileges, out token)) return System.Runtime.InteropServices.Marshal.GetLastWin32Error();
        try {
            byte[] state = new byte[16];
            System.BitConverter.GetBytes(1).CopyTo(state, 0);
            System.BitConverter.GetBytes(luid).CopyTo(state, 4);
            System.BitConverter.GetBytes(0x2u).CopyTo(state, 12);
            if (!AdjustTokenPrivileges(token, false, state, state.Length, System.IntPtr.Zero, System.IntPtr.Zero)) return System.Runtime.InteropServices.Marshal.GetLastWin32Error();
            return System.Runtime.InteropServices.Marshal.GetLastWin32Error();
        } finally { CloseHandle(token); }
    }

    // Diagnostic only: the Win32 error of the same limited open the verifier uses (0 = opened).
    public static int ProbeLimitedOpen(int processId) {
        System.IntPtr h = OpenProcess(0x1000u | 0x00100000u, false, processId);
        if (h == System.IntPtr.Zero) return System.Runtime.InteropServices.Marshal.GetLastWin32Error();
        CloseHandle(h); return 0;
    }
}
'@
if (-not ('Bind2TestToken' -as [type])) { Add-Type -TypeDefinition $tokenHelperSource }
if (-not ('Bind2Guard' -as [type])) {
    Add-Type -TypeDefinition ((Get-Content -LiteralPath (Join-Path $scripts 'router-uninstall-safety.cs') -Raw) + "`n" + @'
public sealed class Bind2Guard : CodexManager.Installation.IRouterLifecycleGuard {
    public int Acquired;
    public CodexManager.Installation.IStoppedRouterLease AcquireStopped(string root, System.Guid id) {
        Acquired++;
        throw new System.InvalidOperationException("test guard never grants a lease");
    }
}
public static class Bind2TestProcessAcl {
    [System.Runtime.InteropServices.DllImport("advapi32.dll", SetLastError = true)]
    private static extern uint SetSecurityInfo(System.IntPtr handle, int objectType, uint information,
        System.IntPtr owner, System.IntPtr group, byte[] dacl, System.IntPtr sacl);
    // Test-only: gives a process THIS run started an empty DACL, so a normal
    // (non-debug) open of it is denied. Used only on this run's own child.
    public static uint DenyAll(System.IntPtr process) {
        byte[] emptyAcl = new byte[] { 2, 0, 8, 0, 0, 0, 0, 0 };
        return SetSecurityInfo(process, 6, 0x80000004u, System.IntPtr.Zero, System.IntPtr.Zero, emptyAcl, System.IntPtr.Zero);
    }
}
'@)
}

# --- static contract ---------------------------------------------------------
$tokens = $null; $errors = $null
$null = [Management.Automation.Language.Parser]::ParseFile($bindingPath, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0 -and (Test-Path -LiteralPath $bindingNativePath -PathType Leaf)) '[UNIT] binding module parses and its native helper exists'
$bindingText = Get-Content -LiteralPath $bindingPath -Raw
Assert-True ($bindingText -notmatch '(?i)Set-Content|Out-File|WriteAll|Copy-Item|\[IO\.File\]::(Copy|Move|Delete|Write)|Move-Item|Remove-Item|New-Item|Rename-Item|Start-Process|Stop-Process|\.Kill\(|taskkill|Invoke-Expression|\$env:|config\.toml|auth\.json|AcquireStopped|Uninstall-RouterOwnedPackage|router-lifecycle') '[UNIT] binding module has no write, process-control, environment, lease, uninstall or Codex-config primitive'
$nativeText = Get-Content -LiteralPath $bindingNativePath -Raw
Assert-True ($nativeText -notmatch '(?i)TerminateProcess|SetFileInformationByHandle|DeleteFile|MoveFile|WriteFile|CreateMutex|ReleaseMutex|SetSecurityInfo|SetKernelObjectSecurity|DuplicateHandle|SuspendThread|NtSuspendProcess|CreateProcess|AdjustTokenPrivileges|0x40000000') '[UNIT] native helper has no terminate, write, delete, mutex-create/release, security-change, privilege-adjust or handle-duplication primitive'
Assert-True (([regex]::Matches($nativeText, 'WaitForSingleObject\(')).Count -eq 2 -and $nativeText -match 'WaitForSingleObject\(RequireProcess\(\), 0\)') '[UNIT] the process handle is only ever polled with a zero timeout (never waited on)'
$finalBlock = $bindingText.Substring($bindingText.IndexOf('# 8. Final consistency'))
$lastState = $finalBlock.IndexOf('$finalState = $probe.ProcessState()'); $observed = $finalBlock.IndexOf('$observedAt = [DateTimeOffset]::UtcNow')
Assert-True ($lastState -gt $finalBlock.IndexOf('ownershipAgain') -and $lastState -gt $finalBlock.IndexOf('$finalImage = $probe.ProcessImagePath()') -and $lastState -gt $finalBlock.IndexOf('VerifyPinsUnchanged') -and
    $lastState -lt $observed -and $bindingText.Contains('atomic_snapshot = $false')) '[UNIT] FC: process liveness is confirmed after every other final check and immediately before the observation time; no atomic snapshot is claimed'
Assert-True ($nativeText -match 'NtQueryMutant\(handle, 1,' -and $nativeText -notmatch 'StartupGatePresent' -and $bindingText -match "gateOwner -ne \`$owner\.pid") '[UNIT] gate evidence is the kernel owner of the gate (not existence) and must equal the bound PID'
$gateSource = Get-Content -LiteralPath (Join-Path $RepositoryRoot 'local-router/src/Router.State/Ownership/WindowsRouterStartupGate.cs') -Raw
Assert-True ($gateSource.Contains('"Global\\CodexManager.Router.Startup.v1."') -and $gateSource.Contains('{sid.Value}:{info.VolumeSerialNumber:x8}:{info.FileIndexHigh:x8}:{info.FileIndexLow:x8}') -and
    $nativeText.Contains('"Global\\CodexManager.Router.Startup.v1."')) '[UNIT] gate name material matches the PR10A source (SID:volume:indexHigh:indexLow)'
$defaults = Get-Content -LiteralPath (Join-Path $RepositoryRoot 'local-router/config/router.defaults.json') -Raw | ConvertFrom-Json
Assert-True ($defaults.mode -ceq 'direct' -and $defaults.local_router.enabled -eq $false) '[UNIT] M: checked-in defaults remain Direct Mode / Router disabled'

Import-Module $ownershipPath -Force
Import-Module $compositionPath -Force
Import-Module $hostModulePath
Import-Module $identityPath -Force
Import-Module $bindingPath -Force
$bindingModule = Get-Module router-runtime-binding
$own = Get-Module router-install-ownership
Assert-True ((@($bindingModule.ExportedFunctions.Keys) -join ',') -ceq 'Get-RouterVerifiedRuntimeBinding') '[UNIT] binding module exports only Get-RouterVerifiedRuntimeBinding'
Assert-True ((@((Get-Module router-install-identity).ExportedFunctions.Keys) -join ',') -ceq 'Get-RouterVerifiedInstallIdentity') '[UNIT] O: BIND1 export list unchanged'
Assert-True (((@($own.ExportedFunctions.Keys) | Sort-Object) -join ',') -ceq 'Get-RouterOwnedRemovalPlan,Install-RouterOwnedPackage,Uninstall-RouterOwnedPackage') '[UNIT] PR7 public export list unchanged'
Assert-True ($null -eq (& $bindingModule { $script:TestHookBeforeFinalCheck })) '[UNIT] the race test seam is unset by default'

$temp = Join-Path ([IO.Path]::GetTempPath()) ('lr15-bind2-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $temp
$links = [Collections.Generic.List[string]]::new()
$startedHomes = [Collections.Generic.List[string]]::new()
$sleepers = [Collections.Generic.List[object]]::new()
$savedCodexHome = $env:CODEX_HOME
$savedToken = [Environment]::GetEnvironmentVariable('CODEX_LOCAL_ROUTER_TOKEN', 'Process')
$script:Counter = 0
function New-Dir([string]$Prefix = 'o') { $script:Counter++; $p = Join-Path $temp ($Prefix + $script:Counter); $null = New-Item -ItemType Directory -Path $p; return $p }
function Get-Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
function Get-TreeHash([string]$Root) {
    @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force | Sort-Object FullName | ForEach-Object { $_.FullName.Substring($Root.Length) + '=' + (Get-Sha $_.FullName) }) -join '|'
}
function Get-Fingerprint([int]$ProcessId, [long]$Ticks) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$ProcessId`:$Ticks")))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}
function Get-FreePort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $listener.Start()
    try { return ([Net.IPEndPoint]$listener.LocalEndpoint).Port } finally { $listener.Stop() }
}
# The PR10A gate refuses an inheritance-unsafe runtime parent; like the PR10B
# validator, each Host home lives under an owner-only private sandbox.
function New-PrivateHome([switch]$Enabled, [switch]$WithRuntime) {
    $root = New-Dir 'private'
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetOwner($sid); $security.SetAccessRuleProtection($true, $false)
    $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    Set-Acl -LiteralPath $root -AclObject $security
    $codexHome = Join-Path $root 'codex-home'
    $manager = Join-Path $codexHome 'multimodel-manager\local-router'
    $null = New-Item -ItemType Directory -Force -Path $manager
    if ($WithRuntime) { $null = New-Item -ItemType Directory -Force -Path (Join-Path $manager 'runtime') }
    if ($Enabled) {
        ([ordered]@{
                schema_version = 1; version = 1; mode = 'router'
                local_router = [ordered]@{ enabled = $true; port = (Get-FreePort); client_auth = [ordered]@{ mode = 'bearer_env_ref'; token_ref = 'CODEX_LOCAL_ROUTER_TOKEN' } }
                clients = @([ordered]@{ client_id = 'client.local_test'; adapter_id = 'adapter.client.local_test.responses.v1'; enabled = $true; auth_scope = 'responses:invoke'; capabilities = @('text', 'streaming', 'responses'); version = 1 })
            } | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath (Join-Path $manager 'router.config.json') -Encoding UTF8
    }
    return $codexHome
}
function Get-RuntimeDir([string]$CodexHome) { Join-Path $CodexHome 'multimodel-manager\local-router\runtime' }
function Write-OwnerRecord([string]$CodexHome, [int]$ProcessId, [long]$Ticks, [string]$Fingerprint = '') {
    if (-not $Fingerprint) { $Fingerprint = Get-Fingerprint $ProcessId $Ticks }
    $runtime = Get-RuntimeDir $CodexHome
    if (-not (Test-Path -LiteralPath $runtime)) { $null = New-Item -ItemType Directory -Force -Path $runtime }
    ([ordered]@{ schema_version = 1; pid = $ProcessId; process_fingerprint = $Fingerprint; process_start_ticks = $Ticks; host = '127.0.0.1'; port = 47821; created_at = '2026-12-02T00:00:00+00:00'; version = 1 } |
        ConvertTo-Json -Compress) | Set-Content -LiteralPath (Join-Path $runtime 'router.pid.json') -Encoding utf8NoBOM
}
# PR10B controller, file-redirected: a started Host must never inherit a pipe.
function Invoke-Lifecycle([string]$CodexHome, [string]$Action, [string[]]$Extra = @()) {
    $script:Counter++
    $out = Join-Path $temp "lifecycle$($script:Counter).out"; $err = Join-Path $temp "lifecycle$($script:Counter).err"
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $lifecycleScript, '-Action', $Action, '-CodexHome', $CodexHome, '-AsJson') + $Extra
    $process = Start-Process -FilePath $pwsh -ArgumentList $arguments -PassThru -NoNewWindow -RedirectStandardOutput $out -RedirectStandardError $err
    if (-not $process.WaitForExit(300000)) { throw "lifecycle controller did not exit: $Action" }
    $code = $process.ExitCode; $process.Dispose()
    $stdout = [string](Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue)
    $json = @(($stdout -split "`r?`n") | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1)
    $result = if ($json.Count) { $json[0] | ConvertFrom-Json } else { $null }
    return [pscustomobject]@{ ExitCode = $code; Result = $result; Error = [string](Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue) }
}
function Start-InstalledHost([string]$CodexHome, [string]$ReleaseRoot) {
    $startedHomes.Add($CodexHome)
    return Invoke-Lifecycle $CodexHome 'Start' @('-ReleaseRoot', $ReleaseRoot, '-ExpectedManifestSha256', $hostReceipt.manifest_sha256,
        '-ExpectedPackageSha256', $hostReceipt.package_sha256, '-ExpectedVersion', '3.8.0', '-ExpectedSourceCommit', $commit)
}
function Stop-InstalledHost([string]$CodexHome) { Invoke-Lifecycle $CodexHome 'Stop' @('-StopTimeoutSeconds', '60') }
function Get-TestHostProcesses {
    @(Get-CimInstance Win32_Process -Filter "Name = 'Router.Host.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase) })
}
# Parameter names must not collide case-insensitively with script variables.
function Test-Binding($Target, [string]$Identity, [string]$CodexHome, [string]$RootOverride = '', [string]$DigestOverride = '') {
    $root = if ($RootOverride) { $RootOverride } else { $Target.root }
    $expectedDigest = if ($DigestOverride) { $DigestOverride } else { $digest }
    Get-RouterVerifiedRuntimeBinding -CompositionRoot $composition -InstallRoot $root -ExpectedCompositionSha256 $expectedDigest `
        -ExpectedInstallationId $Target.id -ExpectedHostEntryIdentity $Identity -CodexHome $CodexHome
}
function Start-Sleeper([int]$Seconds) {
    $info = [Diagnostics.ProcessStartInfo]::new($pwsh, "-NoProfile -NonInteractive -Command Start-Sleep -Seconds $Seconds")
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $process = [Diagnostics.Process]::Start($info)
    $sleepers.Add($process)
    return [pscustomobject]@{ process = $process; pid = $process.Id; ticks = $process.StartTime.ToUniversalTime().Ticks }
}
function Set-BindingHook([scriptblock]$Hook) { & $bindingModule { param($h) $script:TestHookBeforeFinalCheck = $h } $Hook }

$userCodexConfig = Join-Path $HOME '.codex\config.toml'
function Get-UserConfigStamp {
    # Metadata only: the real user configuration is never read or written.
    if (Test-Path -LiteralPath $userCodexConfig -PathType Leaf) { $i = Get-Item -LiteralPath $userCodexConfig -Force; return "$($i.Length):$($i.LastWriteTimeUtc.Ticks)" }
    return 'absent'
}
$userConfigBefore = Get-UserConfigStamp
$userRuntimeBefore = Test-Path -LiteralPath (Join-Path $HOME '.codex\multimodel-manager\local-router\runtime\router.pid.json')

try {
    $env:CODEX_HOME = New-Dir 'codex-env'
    [Environment]::SetEnvironmentVariable('CODEX_LOCAL_ROUTER_TOKEN', 'lr15-bind2-validator-token', 'Process')
    $hostsBefore = @(Get-TestHostProcesses).Count

    $clone = Join-Path $temp 'src'
    & git clone --no-hardlinks --quiet $RepositoryRoot $clone
    if ($LASTEXITCODE) { throw 'Temporary Git clone failed' }
    $commit = (& git -C $clone rev-parse HEAD).Trim()
    $publishTimer = [Diagnostics.Stopwatch]::StartNew()
    $hostReceipt = New-RouterHostRelease -SourceRoot $clone -SourceCommit $commit -OutputRoot (New-Dir 'h') -Version '3.8.0'
    $publishTimer.Stop()
    $pr6Out = New-Dir 'p'
    $command = "& '$pr6Builder' -SourceRoot '$clone' -OutputRoot '$pr6Out' -Version '3.8.0' -Include @('README.md','installer/ONE_CLICK_SETUP.cmd') -EntryPoints @('installer/ONE_CLICK_SETUP.cmd'); exit `$LASTEXITCODE"
    $null = & $pwsh -NoLogo -NoProfile -Command $command 2>&1
    if ($LASTEXITCODE -ne 0) { throw 'PR6 fixture build failed' }
    $pr6Root = (Get-ChildItem -LiteralPath $pr6Out -Directory | Select-Object -First 1).FullName
    $pr6Manifest = Get-Content -LiteralPath (Join-Path $pr6Root 'release-manifest.json') -Raw | ConvertFrom-Json
    $composed = New-RouterReleaseComposition -SourcePackageRoot $pr6Root -ExpectedSourcePackageSha256 $pr6Manifest.package_sha256 `
        -ExpectedSourceManifestSha256 (Get-Sha (Join-Path $pr6Root 'release-manifest.json')) -HostReleaseRoot $hostReceipt.release_root `
        -ExpectedHostManifestSha256 $hostReceipt.manifest_sha256 -ExpectedHostPackageSha256 $hostReceipt.package_sha256 -Version '3.8.0' -SourceCommit $commit -OutputRoot (New-Dir)
    $composition = $composed.composition_root; $digest = $composed.composition_sha256
    function New-Install {
        $root = Join-Path (New-Dir 'i') 'install'
        $receipt = Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot $root -ExpectedPackageSha256 $digest
        return [pscustomobject]@{ root = $root; id = [guid]$receipt.installation_id; hostRoot = (Join-Path $root 'router-host'); entry = (Join-Path $root 'router-host\Router.Host.exe') }
    }
    $install = New-Install
    $second = New-Install

    # --- input validation (no Host needed) ----------------------------------------
    $idle = New-PrivateHome -WithRuntime
    Assert-Refused { Test-Binding $install 'not-an-identity' $idle } '[UNIT] malformed expected Host identity refused' 'runtime_binding_expected_host_identity_required'
    Assert-Refused { Test-Binding $install '0123abcd:0123456789abcdef' 'relative\codex-home' } '[UNIT] relative CodexHome refused' 'runtime_binding_codex_home_not_canonical'
    Assert-Refused { Test-Binding $install '0123abcd:0123456789abcdef' ($idle + '\') } '[UNIT] non-canonical CodexHome (trailing separator) refused' 'runtime_binding_codex_home_not_canonical'
    Assert-Refused { Test-Binding $install '0123abcd:0123456789abcdef' (Join-Path $install.root 'home') } '[UNIT] CodexHome inside the installation refused' 'runtime_binding_codex_home_overlaps_installation'

    # --- pre-start anchor (BIND1, Host stopped) -----------------------------------
    $pre = Get-RouterVerifiedInstallIdentity -CompositionRoot $composition -InstallRoot $install.root -ExpectedCompositionSha256 $digest -ExpectedInstallationId $install.id
    $x0 = $pre.host_entry.file_identity
    $secondX0 = (Get-RouterVerifiedInstallIdentity -CompositionRoot $composition -InstallRoot $second.root -ExpectedCompositionSha256 $digest -ExpectedInstallationId $second.id).host_entry.file_identity
    Assert-True ($pre.verified -and $x0 -cmatch '^[0-9a-f]{8}:[0-9a-f]{16}$') '[REAL] BIND1 proves the stopped installation and its Host entry identity (startup anchor)'
    Assert-Refused { Test-Binding $install $x0 (Join-Path (New-Dir 'nohome') 'codex-home') } '[REAL] E: a CodexHome without a runtime directory is refused' 'runtime_binding_runtime_directory_refused'
    Assert-Refused { Test-Binding $install $x0 $idle } '[REAL] E: a runtime directory without a live owner is refused' 'runtime_binding_owner_record_missing'

    # --- A: a correct installation and Host ---------------------------------------
    $homeA = New-PrivateHome -Enabled
    $installBaseline = Get-TreeHash $install.root
    $start = Start-InstalledHost $homeA $install.hostRoot
    Assert-True ($start.ExitCode -eq 0 -and $start.Result.state -eq 'READY') "[REAL] PR10B Start launches the Host from the verified installation (exit $($start.ExitCode))"
    $hostPid = [int]$start.Result.evidence.pid; $hostTicks = [long]$start.Result.evidence.process_start_ticks
    $bound = Test-Binding $install $x0 $homeA
    Assert-True ($bound.verified -and $bound.installation_id -ceq $install.id.ToString('D') -and $bound.install_root -ceq $install.root -and $bound.composition_sha256 -ceq $digest) '[REAL] A: the running Host binds to the exact InstallationId, InstallRoot and composition digest'
    Assert-True ($bound.process.pid -eq $hostPid -and $bound.process.process_start_ticks -eq $hostTicks -and $bound.process.process_fingerprint -ceq (Get-Fingerprint $hostPid $hostTicks)) '[REAL] A: the bound process is exactly the process PR10B started (PID, start time, fingerprint)'
    Assert-True ($bound.host_entry.file_identity -ceq $x0 -and [string]::Equals($bound.process.image_path, $install.entry, [StringComparison]::OrdinalIgnoreCase)) '[REAL] A: startup->READY continuity: the process image is the pinned entry with the pre-start BIND1 identity'
    Assert-True ($bound.startup_gate_held -and $bound.startup_gate_owner_pid -eq $hostPid -and $bound.startup_gate_evidence -ceq 'kernel_mutant_owner_is_bound_process' -and $bound.runtime_directory -ceq (Get-RuntimeDir $homeA) -and $bound.runtime_directory_identity -cmatch '^[0-9a-f]{8}:[0-9a-f]{16}$') '[REAL] A: the runtime directory kernel identity is bound and its PR10A startup gate is OWNED by the bound process (kernel owner = Host PID)'
    Assert-True ($bound.atomic_snapshot -eq $false -and [DateTimeOffset]::Parse($bound.verification_started_at_utc) -le [DateTimeOffset]::Parse($bound.observed_at_utc)) '[REAL] A: the result states its verification interval and does not claim an atomic snapshot'
    Assert-True (@($bound.host_files).Count -eq @(Get-ChildItem -LiteralPath $install.hostRoot -Recurse -File).Count -and $bound.host_file_check -ceq 'shared_read_pinned_no_write_no_delete') '[REAL] A: every Host file is content-verified under a no-write/no-delete pin while the Host runs'
    Assert-True ($bound.point_in_time -and -not $bound.stop_proof -and -not $bound.lease_granted -and -not $bound.uninstall_permitted -and -not $bound.upgrade_permitted -and -not $bound.rollback_permitted -and -not $bound.execution_permitted) '[REAL] A: the binding is a point-in-time observation, never a stop proof, lease, uninstall, upgrade, rollback or execution authority'
    Assert-True ((Get-TreeHash $install.root) -ceq $installBaseline -and (Test-Path -LiteralPath (Join-Path (Get-RuntimeDir $homeA) 'router.pid.json'))) '[REAL] A: verification is read-only (installation bytes and owner record untouched)'


    # --- X: two live Hosts of the same installation (cross-directory confusion) -----
    # Host A (CodexHome A) and Host B (CodexHome B) run at the same time from the
    # same verified installation, each with its own runtime directory, port and
    # PR10A gate. Owner records are swapped only temporarily and always restored.
    $homeB = New-PrivateHome -Enabled
    $startB = Start-InstalledHost $homeB $install.hostRoot
    Assert-True ($startB.ExitCode -eq 0 -and $startB.Result.state -eq 'READY') "[REAL] X: a second Host B starts from the same installation in its own CodexHome (exit $($startB.ExitCode))"
    $pidB = [int]$startB.Result.evidence.pid
    $ownerPathA = Join-Path (Get-RuntimeDir $homeA) 'router.pid.json'; $ownerPathB = Join-Path (Get-RuntimeDir $homeB) 'router.pid.json'
    $ownerBytesA = [IO.File]::ReadAllBytes($ownerPathA); $ownerBytesB = [IO.File]::ReadAllBytes($ownerPathB)
    $portA = ([Text.Encoding]::UTF8.GetString($ownerBytesA) | ConvertFrom-Json).port; $portB = ([Text.Encoding]::UTF8.GetString($ownerBytesB) | ConvertFrom-Json).port
    $xa = Test-Binding $install $x0 $homeA; $xb = Test-Binding $install $x0 $homeB
    Assert-True ($pidB -ne $hostPid -and $portA -ne $portB -and $xa.runtime_directory_identity -cne $xb.runtime_directory_identity) "[REAL] X: two live Hosts with distinct PIDs, ports and runtime directory identities (A=$hostPid/$portA, B=$pidB/$portB)"
    Assert-True ($xa.verified -and $xa.process.pid -eq $hostPid -and $xa.startup_gate_owner_pid -eq $hostPid -and $xa.runtime_directory -ceq (Get-RuntimeDir $homeA)) '[REAL] X: directory A + process A binds (gate A owned by A)'
    Assert-True ($xb.verified -and $xb.process.pid -eq $pidB -and $xb.startup_gate_owner_pid -eq $pidB -and $xb.runtime_directory -ceq (Get-RuntimeDir $homeB)) '[REAL] X: directory B + process B binds (gate B owned by B)'
    try {
        [IO.File]::WriteAllBytes($ownerPathB, $ownerBytesA)
        Assert-Refused { Test-Binding $install $x0 $homeB } '[REAL] X: directory B whose owner record names live Host A is refused by the process-to-directory gate link' '^runtime_binding_runtime_gate_held_by_other_process$'
    }
    finally { [IO.File]::WriteAllBytes($ownerPathB, $ownerBytesB) }
    try {
        [IO.File]::WriteAllBytes($ownerPathA, $ownerBytesB)
        Assert-Refused { Test-Binding $install $x0 $homeA } '[REAL] X: (reverse) directory A whose owner record names live Host B is refused by the process-to-directory gate link' '^runtime_binding_runtime_gate_held_by_other_process$'
    }
    finally { [IO.File]::WriteAllBytes($ownerPathA, $ownerBytesA) }
    $xa2 = Test-Binding $install $x0 $homeA; $xb2 = Test-Binding $install $x0 $homeB
    Assert-True ($xa2.process.pid -eq $hostPid -and $xb2.process.pid -eq $pidB -and
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($ownerPathA)) -ceq [Convert]::ToBase64String($ownerBytesA) -and
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($ownerPathB)) -ceq [Convert]::ToBase64String($ownerBytesB)) '[REAL] X: both owner records restored byte-for-byte and both Hosts bind again'

    # --- X: a gate object that exists is not a held gate --------------------------------
    $gx = New-PrivateHome -WithRuntime
    [IO.File]::WriteAllBytes((Join-Path (Get-RuntimeDir $gx) 'router.pid.json'), $ownerBytesA)
    $gxProbe = [CodexManager.Installation.RouterRuntimeBindingProbe]::new()
    try { $gxName = [CodexManager.Installation.RouterRuntimeBindingProbe]::StartupGateName($gxProbe.PinDirectory((Get-RuntimeDir $gx))) } finally { $gxProbe.Dispose() }
    $createdNew = $false
    $gxMutex = [Threading.Mutex]::new($false, $gxName, [ref]$createdNew)
    try {
        Assert-True $createdNew '[REAL] X: this run created an UNOWNED object with the exact gate name of an idle runtime directory'
        Assert-Refused { Test-Binding $install $x0 $gx } '[REAL] X: an existing but unowned gate object is not accepted as a held gate' '^runtime_binding_runtime_gate_not_held$'
        $null = $gxMutex.WaitOne(0)
        try { Assert-Refused { Test-Binding $install $x0 $gx } '[REAL] X: a gate object owned by a process other than the bound Host is refused' '^runtime_binding_runtime_gate_held_by_other_process$' }
        finally { $gxMutex.ReleaseMutex() }
    }
    finally { $gxMutex.Dispose() }

    $stopB = Stop-InstalledHost $homeB
    Assert-True ($stopB.ExitCode -eq 0 -and -not (Get-Process -Id $pidB -ErrorAction SilentlyContinue)) "[REAL] X: Host B stopped through the graceful PR10B Stop after its records were restored (exit $($stopB.ExitCode))"

    # --- FC: final consistency over the verification interval --------------------------
    $fcOwner = [IO.File]::ReadAllBytes($ownerPathA)
    Set-BindingHook { [IO.File]::WriteAllBytes($ownerPathA, $fcOwner + [byte]0x20) }
    try { Assert-Refused { Test-Binding $install $x0 $homeA } '[REAL] FC: an owner record rewritten during verification is refused' '^runtime_binding_owner_record_changed_during_verification$' }
    finally { Set-BindingHook $null; [IO.File]::WriteAllBytes($ownerPathA, $fcOwner) }
    $ownershipFile = Join-Path $install.root 'router-install-ownership.json'
    $fcOwnership = [IO.File]::ReadAllBytes($ownershipFile)
    Set-BindingHook { [IO.File]::WriteAllBytes($ownershipFile, $fcOwnership + [byte]0x20) }
    try { Assert-Refused { Test-Binding $install $x0 $homeA } '[REAL] FC: an installation ownership record changed during verification is refused' '^runtime_binding_ownership_changed_during_verification$' }
    finally { Set-BindingHook $null; [IO.File]::WriteAllBytes($ownershipFile, $fcOwnership) }
    $fcAgain = Test-Binding $install $x0 $homeA
    Assert-True ($fcAgain.verified -and (Get-TreeHash $install.root) -ceq $installBaseline) '[REAL] FC: after restoring both records the Host binds again and the installation bytes are unchanged'

    # --- O: BIND1 is not weakened -------------------------------------------------
    Assert-Refused { Get-RouterVerifiedInstallIdentity -CompositionRoot $composition -InstallRoot $install.root -ExpectedCompositionSha256 $digest -ExpectedInstallationId $install.id } '[REAL] O: BIND1 keeps its exclusive check and still refuses a running Host (no silent downgrade)' 'composition_file_identity_refused'

    # --- F: pins hold during verification -------------------------------------------
    # A running image can normally be renamed (only write/delete are refused),
    # so a refused rename here is the verifier's own pin.
    $script:pinProbe = $null
    Set-BindingHook {
        $entryMoved = $true
        try { [IO.File]::Move($install.entry, $install.entry + '.moved') } catch { $entryMoved = $false }
        $script:pinProbe = $entryMoved
    }
    try { $pinned = Test-Binding $install $x0 $homeA } finally { Set-BindingHook $null }
    Assert-True ($pinned.verified -and $false -eq $script:pinProbe) '[REAL] F: while verifying, the running Host entry cannot be renamed away (verifier pin)'
    # The runtime directory is also pinned by the Host itself (PR10A), so the
    # verifier's own directory pin is proven on a directory no Host holds.
    $pinHome = New-PrivateHome -WithRuntime
    $probe = [CodexManager.Installation.RouterRuntimeBindingProbe]::new()
    $renamedWhilePinned = $true
    try { $null = $probe.PinDirectory((Get-RuntimeDir $pinHome)); try { [IO.Directory]::Move((Get-RuntimeDir $pinHome), (Get-RuntimeDir $pinHome) + '-moved') } catch { $renamedWhilePinned = $false } }
    finally { $probe.Dispose() }
    [IO.Directory]::Move((Get-RuntimeDir $pinHome), (Get-RuntimeDir $pinHome) + '-moved')
    Assert-True (-not $renamedWhilePinned -and (Test-Path -LiteralPath ((Get-RuntimeDir $pinHome) + '-moved'))) '[REAL] F: a pinned runtime directory cannot be renamed; after release it can (the pin is the verifier''s)'

    # --- B / C: other installations, digests and binaries ------------------------------
    Assert-Refused { Test-Binding $second $secondX0 $homeA } '[REAL] B: another installation of the same composition cannot borrow the running Host' 'runtime_binding_process_image_not_installation_host'
    Assert-Refused { Test-Binding $second $x0 $homeA -RootOverride $install.root } '[REAL] B: another InstallationId cannot borrow this InstallRoot' 'runtime_binding_install_refused'
    Assert-Refused { Test-Binding $install $x0 $homeA -DigestOverride ('0' * 64) } '[REAL] C: a different composition digest is refused' 'runtime_binding_install_refused'
    Assert-Refused { Test-Binding $install $secondX0 $homeA } '[REAL] D: an identity proven for another file is refused' 'runtime_binding_host_entry_identity_changed'

    # --- E / F / G / H / I: wrong, replaced, forged or unreadable runtime facts -------
    $liveOwner = [IO.File]::ReadAllBytes((Join-Path (Get-RuntimeDir $homeA) 'router.pid.json'))
    $copyHome = New-PrivateHome -WithRuntime
    [IO.File]::WriteAllBytes((Join-Path (Get-RuntimeDir $copyHome) 'router.pid.json'), $liveOwner)
    Assert-Refused { Test-Binding $install $x0 $copyHome } '[REAL] H/E: the live owner record copied into another runtime directory is refused (gate not held there)' 'runtime_binding_runtime_gate_not_held'

    $junctionHome = New-PrivateHome
    $null = New-Item -ItemType Junction -Path (Get-RuntimeDir $junctionHome) -Target (Get-RuntimeDir $homeA); $links.Add((Get-RuntimeDir $junctionHome))
    Assert-Refused { Test-Binding $install $x0 $junctionHome } '[REAL] F: a runtime directory that is a junction to the live one is refused' 'runtime_binding_runtime_directory_refused'
    $linkedParent = Join-Path (New-Dir 'jp') 'linked'
    $null = New-Item -ItemType Junction -Path $linkedParent -Target (Split-Path -Parent $homeA); $links.Add($linkedParent)
    Assert-Refused { Test-Binding $install $x0 (Join-Path $linkedParent 'codex-home') } '[REAL] F: a CodexHome reached through a junction is refused' 'runtime_binding_runtime_directory_refused'

    $g = New-PrivateHome -WithRuntime
    Write-OwnerRecord $g $hostPid ($hostTicks + 1)
    Assert-Refused { Test-Binding $install $x0 $g } '[REAL] G: the live Host PID with a wrong start time is refused' 'runtime_binding_process_identity_mismatch'
    Write-OwnerRecord $g $hostPid $hostTicks ('0' * 64)
    Assert-Refused { Test-Binding $install $x0 $g } '[REAL] G/H: a forged (inconsistent) fingerprint is refused' 'runtime_binding_owner_record_fingerprint_inconsistent'
    $exited = Start-Sleeper 0
    $exited.process.WaitForExit(); $exitedPid = $exited.pid; $exitedTicks = $exited.ticks
    Write-OwnerRecord $g $exitedPid $exitedTicks
    Assert-Refused { Test-Binding $install $x0 $g } '[REAL] G: an exited process whose object still exists is refused' 'runtime_binding_process_exited'
    $exited.process.Dispose(); $null = $sleepers.Remove($exited.process)
    Assert-Refused { Test-Binding $install $x0 $g } '[REAL] G: an exited process that is gone (or whose PID was reused) is refused' 'runtime_binding_process_absent|runtime_binding_process_identity_mismatch'
    $other = Start-Sleeper 45
    Write-OwnerRecord $g $other.pid $other.ticks
    Assert-Refused { Test-Binding $install $x0 $g } '[REAL] G: a live non-Host process with a self-consistent record is refused' 'runtime_binding_process_image_not_installation_host'
    Set-Content -LiteralPath (Join-Path (Get-RuntimeDir $g) 'router.pid.json') -Value '{"schema_version":1,"pid":' -NoNewline
    Assert-Refused { Test-Binding $install $x0 $g } '[REAL] H: a corrupt owner record is refused' 'runtime_binding_owner_record_unreadable'
    Set-Content -LiteralPath (Join-Path (Get-RuntimeDir $g) 'router.pid.json') -Value ('{"schema_version":1,"pid":' + $hostPid + '}') -NoNewline
    Assert-Refused { Test-Binding $install $x0 $g } '[REAL] H: an owner record without a process identity is refused' 'runtime_binding_owner_record_invalid'
    # --- H+: owner record validity (at least the Host's OwnerRecordValidator) ----------
    # Each case starts from Host A's real, valid owner record and changes ONE thing;
    # the unchanged control reaches the gate check, so each refusal is that field.
    $ov = New-PrivateHome -WithRuntime
    $ovPath = Join-Path (Get-RuntimeDir $ov) 'router.pid.json'
    $ovBase = [Text.Encoding]::UTF8.GetString($liveOwner)
    function Set-OwnerField([string]$Name, $Value, [switch]$Remove) {
        $h = $ovBase | ConvertFrom-Json -AsHashtable
        if ($Remove) { $h.Remove($Name) } else { $h[$Name] = $Value }
        [IO.File]::WriteAllText($ovPath, ($h | ConvertTo-Json -Compress))
    }
    [IO.File]::WriteAllText($ovPath, $ovBase)
    Assert-Refused { Test-Binding $install $x0 $ov } '[UNIT] H+: control: the unchanged valid record passes validation and stops only at the gate link' '^runtime_binding_runtime_gate_not_held$'
    $ovCases = @(
        @('schema_version', 2, $false, 'schema_version$', 'a wrong schema version'),
        @('schema_version', '1', $false, 'schema_version type$', 'a string schema version'),
        @('pid', '1234', $false, 'pid type$', 'a string pid'),
        @('pid', 1.5, $false, 'pid type$', 'a fractional pid'),
        @('process_start_ticks', 'x', $false, 'process_start_ticks type$', 'non-numeric start ticks'),
        @('process_fingerprint', 7, $false, 'process_fingerprint type$', 'a numeric fingerprint'),
        @('host', 'localhost', $false, 'host$', 'a host other than 127.0.0.1'),
        @('host', 127, $false, 'host type$', 'a numeric host'),
        @('port', 0, $false, 'port$', 'port 0'),
        @('port', 70000, $false, 'port$', 'a port above 65535'),
        @('port', '47821', $false, 'port type$', 'a string port'),
        @('version', 0, $false, 'version$', 'version 0'),
        @('version', '1', $false, 'version type$', 'a string version'),
        @('created_at', 'yesterday', $false, 'created_at$', 'an unparseable created_at'),
        @('owner_user_sid_hash', 5, $false, 'owner_user_sid_hash type$', 'a non-string optional field'),
        @('host', $null, $true, 'missing host$', 'a missing host'),
        @('port', $null, $true, 'missing port$', 'a missing port'),
        @('version', $null, $true, 'missing version$', 'a missing version'),
        @('created_at', $null, $true, 'missing created_at$', 'a missing created_at'),
        @('schema_version', $null, $true, 'missing schema_version$', 'a missing schema version')
    )
    foreach ($c in $ovCases) {
        Set-OwnerField $c[0] $c[1] -Remove:$c[2]
        Assert-Refused { Test-Binding $install $x0 $ov } "[UNIT] H+: $($c[4]) is refused" ('^runtime_binding_owner_record_invalid: ' + $c[3])
    }
    [IO.File]::WriteAllText($ovPath, ($ovBase -creplace '"pid":', '"PID":'))
    Assert-Refused { Test-Binding $install $x0 $ov } '[UNIT] H+: field names are case-sensitive (PID is not pid)' '^runtime_binding_owner_record_invalid: missing pid$'
    [IO.File]::WriteAllText($ovPath, ($ovBase -creplace '^\{', ('{"pid":' + $hostPid + ',')))
    Assert-Refused { Test-Binding $install $x0 $ov } '[UNIT] H+: a repeated field name is refused, not resolved' '^runtime_binding_owner_record_invalid: duplicate pid$'
    [IO.File]::WriteAllText($ovPath, '[1]')
    Assert-Refused { Test-Binding $install $x0 $ov } '[UNIT] H+: a JSON value that is not an object is refused' '^runtime_binding_owner_record_invalid: not an object$'
    Set-OwnerField 'pid' ($hostPid + 4)
    Assert-Refused { Test-Binding $install $x0 $ov } '[UNIT] H+: a process identity inconsistent with its fingerprint is refused' '^runtime_binding_owner_record_fingerprint_inconsistent$'
    $locked = Start-Sleeper 45
    $aclResult = [Bind2TestProcessAcl]::DenyAll($locked.process.Handle)
    Write-OwnerRecord $g $locked.pid $locked.ticks
    Assert-True ($aclResult -eq 0) "[REAL] I: this run's own child process received an empty DACL (SetSecurityInfo=$aclResult)"
    # I-1: the fail-closed path itself, in a verifier that provably lacks SeDebugPrivilege.
    $helperFile = Join-Path $temp 'Bind2TestToken.cs'
    [IO.File]::WriteAllText($helperFile, $tokenHelperSource)
    $restricted = Join-Path $temp 'restricted-verifier.ps1'
    [IO.File]::WriteAllText($restricted, @'
param([string]$TokenHelper, [string]$BindingModule, [string]$CompositionRoot, [string]$InstallRoot, [string]$Digest,
      [string]$InstallationId, [string]$HostEntryIdentity, [string]$CodexHome, [int]$TargetPid)
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition (Get-Content -LiteralPath $TokenHelper -Raw)
$before = [Bind2TestToken]::Describe()
$removed = [Bind2TestToken]::RemoveDebugPrivilegeFromThisProcess()
$null = [Diagnostics.Process]::GetProcesses()
$reenable = [Bind2TestToken]::TryEnableDebugPrivilege()
Import-Module $BindingModule -Force
$probe = [Bind2TestToken]::ProbeLimitedOpen($TargetPid)
$result = 'verified'
try { $null = Get-RouterVerifiedRuntimeBinding -CompositionRoot $CompositionRoot -InstallRoot $InstallRoot -ExpectedCompositionSha256 $Digest `
        -ExpectedInstallationId $InstallationId -ExpectedHostEntryIdentity $HostEntryIdentity -CodexHome $CodexHome }
catch { $result = [string]$_.Exception.Message }
[pscustomobject]@{ before = $before; removed = $removed; reenable = $reenable; after = [Bind2TestToken]::DebugPrivilegeState(); probe = $probe; result = $result } | ConvertTo-Json -Compress
'@)
    $childJson = & $pwsh -NoProfile -NonInteractive -File $restricted -TokenHelper $helperFile -BindingModule $bindingPath -CompositionRoot $composition `
        -InstallRoot $install.root -Digest $digest -InstallationId $install.id -HostEntryIdentity $x0 -CodexHome $g -TargetPid $locked.pid 2>&1
    $child = $null; try { $child = ([string](@($childJson) | Select-Object -Last 1)) | ConvertFrom-Json } catch { }
    Write-Host "RUNTIME_BINDING_ENV case=I verifier=restricted-child $(if ($child) { "before=[$($child.before)] removed=$($child.removed) reenable_error=$($child.reenable) after=$($child.after) limited_open_error=$($child.probe)" } else { 'unreadable' })"
    Assert-True ($null -ne $child -and $child.removed -ceq 'absent' -and $child.after -ceq 'absent') "[REAL] I: the verifier child removed SeDebugPrivilege from its own token only (after=$(if ($child) { $child.after }))"
    Assert-True ($null -ne $child -and $child.reenable -eq 1300 -and $child.after -ceq 'absent') "[REAL] I: neither .NET (Process use after removal) nor an explicit enable can restore it (enable error=$(if ($child) { $child.reenable }))"
    Assert-True ($null -ne $child -and $child.probe -eq 5) "[REAL] I: without SeDebugPrivilege the empty DACL denies the limited open (error=$(if ($child) { $child.probe }))"
    Assert-True ($null -ne $child -and $child.result -ceq 'runtime_binding_process_identity_unverifiable: unverifiable:5') "[REAL] I: a process whose identity cannot be read fails closed [$(if ($child) { $child.result })]"
    # I-2: this verifier as it actually runs: explain, do not ignore, a DACL bypass.
    $parentToken = [Bind2TestToken]::Describe(); $parentDebug = [Bind2TestToken]::DebugPrivilegeState(); $parentProbe = [Bind2TestToken]::ProbeLimitedOpen($locked.pid)
    Write-Host "RUNTIME_BINDING_ENV case=I verifier=test-process $parentToken limited_open_error=$parentProbe"
    Assert-True (($parentProbe -eq 0 -and $parentDebug -ceq 'enabled') -or ($parentProbe -eq 5 -and $parentDebug -cne 'enabled')) "[REAL] I: the empty DACL is bypassed exactly when SeDebugPrivilege is enabled (se_debug=$parentDebug, open_error=$parentProbe)"
    $expectedI = if ($parentDebug -ceq 'enabled') { '^runtime_binding_process_image_not_installation_host$' } else { '^runtime_binding_process_identity_unverifiable: unverifiable:5$' }
    Assert-Refused { Test-Binding $install $x0 $g } "[REAL] I: this verifier (se_debug=$parentDebug) still refuses the unreadable process with the reason its token implies" $expectedI

    # --- C: the same bytes started from another location ---------------------------
    $homeC = New-PrivateHome -Enabled
    $startC = Start-InstalledHost $homeC $hostReceipt.release_root
    Assert-True ($startC.ExitCode -eq 0) "[REAL] C: a Host started from the original PR9 release (not the installation) is running (exit $($startC.ExitCode))"
    Assert-Refused { Test-Binding $install $x0 $homeC } '[REAL] C: a byte-identical Host binary outside the installation is refused' 'runtime_binding_process_image_not_installation_host'
    $stopC = Stop-InstalledHost $homeC
    Assert-True ($stopC.ExitCode -eq 0) "[REAL] C: that Host stopped through the graceful PR10B Stop (exit $($stopC.ExitCode))"

    # --- J: verification racing a real Host exit ---------------------------------------
    $script:raceStop = $null
    Set-BindingHook { $script:raceStop = Stop-InstalledHost $homeA }
    try { Assert-Refused { Test-Binding $install $x0 $homeA } '[REAL] J: a Host that exits during verification is never trusted' 'runtime_binding_process_exited_during_verification' }
    finally { Set-BindingHook $null }
    Assert-True ($null -ne $script:raceStop -and $script:raceStop.ExitCode -eq 0 -and -not (Get-Process -Id $hostPid -ErrorAction SilentlyContinue)) '[REAL] J: the graceful Stop completed while the verifier held its pins (no interference)'

    # --- K: history is not a current stop ------------------------------------------------
    $state = Get-Content -LiteralPath (Join-Path (Get-RuntimeDir $homeA) 'router.state.json') -Raw | ConvertFrom-Json
    Assert-Refused { Test-Binding $install $x0 $homeA } '[REAL] K: a historical STOPPED state yields no binding and no stop claim' 'runtime_binding_owner_record_missing'
    Assert-True ($state.lifecycle -ceq 'STOPPED') '[REAL] K: the refused runtime really carries a historical STOPPED state'
    [IO.File]::WriteAllBytes((Join-Path (Get-RuntimeDir $homeA) 'router.pid.json'), $liveOwner)
    Assert-Refused { Test-Binding $install $x0 $homeA } '[REAL] K/H: a stale owner record of the exited Host is refused' 'runtime_binding_process_absent|runtime_binding_process_identity_mismatch'

    # --- D: same bytes, new native identity ---------------------------------------------
    $outside = New-Dir 'moved'
    Move-Item -LiteralPath $install.entry -Destination (Join-Path $outside 'stopped-original.exe')
    Copy-Item -LiteralPath (Join-Path $outside 'stopped-original.exe') -Destination $install.entry
    $x1 = (Get-RouterVerifiedInstallIdentity -CompositionRoot $composition -InstallRoot $install.root -ExpectedCompositionSha256 $digest -ExpectedInstallationId $install.id).host_entry.file_identity
    Assert-True ($x1 -cne $x0) '[REAL] D: a byte-identical replacement of the stopped entry verifies by content with a NEW identity'
    $homeD = New-PrivateHome -Enabled
    $startD = Start-InstalledHost $homeD $install.hostRoot
    Assert-True ($startD.ExitCode -eq 0) "[REAL] D: the replaced (byte-identical) installation starts (exit $($startD.ExitCode))"
    Assert-Refused { Test-Binding $install $x0 $homeD } '[REAL] D: the old pre-start identity does not bind the new file' 'runtime_binding_host_entry_identity_changed'
    $boundD = Test-Binding $install $x1 $homeD
    Assert-True ($boundD.verified -and $boundD.host_entry.file_identity -ceq $x1 -and $boundD.process.pid -eq [int]$startD.Result.evidence.pid) '[REAL] D: the fresh pre-start identity binds the new Host (continuity is per start)'
    Move-Item -LiteralPath $install.entry -Destination (Join-Path $outside 'running-original.exe')
    Copy-Item -LiteralPath (Join-Path $outside 'running-original.exe') -Destination $install.entry
    Assert-Refused { Test-Binding $install $x1 $homeD } '[REAL] D: renaming the running image away and restoring the bytes breaks the binding' 'runtime_binding_host_entry_identity_changed'
    $probe = [CodexManager.Installation.RouterRuntimeBindingProbe]::new()
    try { $x2 = $probe.PinFile($install.entry, $pre.host_entry.size, $pre.host_entry.sha256) } finally { $probe.Dispose() }
    Assert-Refused { Test-Binding $install $x2 $homeD } '[REAL] D: even the new file identity cannot bind a process that maps the old file' 'runtime_binding_process_image_not_installation_host'
    $stopD = Stop-InstalledHost $homeD
    Assert-True ($stopD.ExitCode -eq 0) "[REAL] D: the Host stopped through the graceful PR10B Stop (exit $($stopD.ExitCode))"

    # --- L: PR8 receives no authority from a binding ------------------------------------------
    $guard = [Bind2Guard]::new()
    $case = @{ PackageRoot = $composition; InstallRoot = $install.root; ExpectedPackageSha256 = $digest; ExpectedInstallationId = $install.id }
    $before = Get-TreeHash $install.root
    Assert-Refused { Uninstall-RouterOwnedPackage @case -Execute -Confirm:$false -LifecycleGuard $guard } '[REAL] L: PR8 refuses composition uninstall in a session without the uninstall transaction runtime (no lease or PR6 fallback)' 'composition_uninstall_runtime_unavailable'
    Assert-Refused { Uninstall-RouterOwnedPackage @case -Execute -Confirm:$false -LifecycleGuard $bound } '[REAL] L: a runtime binding is not accepted as a lifecycle lease' 'composition_uninstall_runtime_unavailable|lease'
    $pr6Install = Join-Path (New-Dir 'pi') 'install'
    $pr6Receipt = Install-RouterOwnedPackage -PackageRoot $pr6Root -InstallRoot $pr6Install -ExpectedPackageSha256 $pr6Manifest.package_sha256
    $pr6Before = Get-TreeHash $pr6Install
    Assert-Refused { Uninstall-RouterOwnedPackage -PackageRoot $pr6Root -InstallRoot $pr6Install -ExpectedPackageSha256 $pr6Manifest.package_sha256 -ExpectedInstallationId $pr6Receipt.installation_id -Execute -Confirm:$false -LifecycleGuard $bound } '[REAL] L: PR8 guard check refuses a runtime binding as a stopped lease' 'Host stopped lease unavailable'
    Assert-True ($guard.Acquired -eq 0 -and (Get-TreeHash $install.root) -ceq $before -and (Get-TreeHash $pr6Install) -ceq $pr6Before -and
        -not (Test-Path -LiteralPath (Join-Path $install.root 'router-uninstall-progress.json')) -and -not (Test-Path -LiteralPath (Join-Path $pr6Install 'router-uninstall-progress.json'))) '[REAL] L: no lease requested and no installed byte changed'

    # --- module load side effects, user configuration and leftovers ------------------------
    $script:Counter++
    $emptyTemp = New-Dir 't'
    $child = Join-Path $temp "child$($script:Counter).ps1"
    Set-Content -LiteralPath $child -Encoding utf8NoBOM -Value @"
`$ErrorActionPreference = 'Stop'
Import-Module '$bindingPath'
`$children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=`$PID" | Where-Object Name -ne 'conhost.exe').Count
Write-Output ('RESULT ' + (@{ files = @(Get-ChildItem -LiteralPath '$emptyTemp' -Force -Recurse).Count; children = `$children } | ConvertTo-Json -Compress))
"@
    $previousTemp = $env:TEMP; $previousTmp = $env:TMP; $env:TEMP = $emptyTemp; $env:TMP = $emptyTemp
    try { $out = @(& $pwsh -NoLogo -NoProfile -File $child 2>&1) } finally { $env:TEMP = $previousTemp; $env:TMP = $previousTmp }
    $line = @($out | Where-Object { "$_".StartsWith('RESULT ') } | Select-Object -Last 1)
    $r = if ($line.Count) { "$($line[0])".Substring(7) | ConvertFrom-Json } else { $null }
    Assert-True ($null -ne $r -and $r.files -eq 0 -and $r.children -eq 0) '[REAL] importing the binding module has no file or process side effect'
    $installedDefaults = Get-Content -LiteralPath (Join-Path $install.hostRoot 'config/router.defaults.json') -Raw | ConvertFrom-Json
    Assert-True ($installedDefaults.mode -ceq 'direct' -and $installedDefaults.local_router.enabled -eq $false) '[REAL] M: installed Host defaults remain Direct Mode / Router disabled'
    Assert-True ((Get-UserConfigStamp) -ceq $userConfigBefore -and (Test-Path -LiteralPath (Join-Path $HOME '.codex\multimodel-manager\local-router\runtime\router.pid.json')) -eq $userRuntimeBefore) '[REAL] N: the real user Codex configuration and runtime were not touched'
    Assert-True (@(Get-TestHostProcesses).Count -eq $hostsBefore) '[REAL] every Host this run started has exited through the graceful Stop'

    $timer.Stop()
    Write-Host 'RUNTIME_BINDING_CLAIMS stop_proof=false lease=not-implemented uninstall=fail-closed point_in_time=true threat_model=same-user D5=not-claimed'
    Write-Host "RUNTIME_BINDING_SUMMARY PASS=$passes FAIL=$($failures.Count) real_cases=$($script:Real) unit_cases=$($script:Unit) WindowsNative=True real_host_publishes=1 real_host_starts=$($startedHomes.Count) publish_seconds=$([int]$publishTimer.Elapsed.TotalSeconds) elapsed_seconds=$([int]$timer.Elapsed.TotalSeconds) mocks=0"
    if ($failures.Count) { exit 1 }
    Write-Host 'Router runtime binding validation PASSED'
}
finally {
    Set-BindingHook $null
    # Graceful only: any Host this run started that is still running is asked to
    # stop through PR10B. Nothing is killed; a survivor fails the run above.
    foreach ($h in $startedHomes) {
        if (@(Get-TestHostProcesses).Count -eq 0) { break }
        try { $null = Stop-InstalledHost $h } catch { Write-Host "cleanup stop failed for a test home: $($_.Exception.Message)" }
    }
    foreach ($s in $sleepers) { try { if (-not $s.HasExited) { $null = $s.WaitForExit(60000) } } catch { } }
    $env:CODEX_HOME = $savedCodexHome
    [Environment]::SetEnvironmentVariable('CODEX_LOCAL_ROUTER_TOKEN', $savedToken, 'Process')
    foreach ($link in $links) { if (Test-Path -LiteralPath $link) { (Get-Item -LiteralPath $link -Force).Delete() } }
    $survivors = @(Get-TestHostProcesses)
    if ($survivors.Count) { Write-Host "RUNTIME_BINDING_CLEANUP host_processes_still_running=$($survivors.Count) (never killed; sandbox kept)" }
    elseif (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
