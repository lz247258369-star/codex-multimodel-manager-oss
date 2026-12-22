param([string]$RepositoryRoot = (Get-Location).Path)
# LR15-STOPPED-LEASE: installation-level stopped lease validation with real artifacts.
#
# Exactly ONE real PR9 win-x64 Host publish per run, a real PR6 package, a real
# LR15 composition and real PR7 installations. Real Router Hosts are started ONLY
# from this run's isolated installations, in isolated private CODEX_HOMEs, and are
# stopped ONLY through the PR10B graceful Stop. Nothing is ever killed; a test
# process that is refused simply exits by itself. No ACL is changed. [REAL] cases
# run against actual Windows files, handles, sections and processes; [UNIT] cases
# are static, input-validation or reflection fault-injection checks. Nothing is
# mocked. The lease never authorizes composition uninstall: that is the separate
# LR15-PR8 uninstall transaction, validated end to end by
# tests/validate-router-composition-uninstall.ps1, not by this lease validator.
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
function Get-Inner($ErrorRecord) { $e = $ErrorRecord.Exception; while ($e.InnerException -and -not $e.Message.StartsWith('stopped_lease_')) { $e = $e.InnerException }; return $e.Message }
function Assert-Refused([scriptblock]$Action, [string]$Message, [string]$Reason = '') {
    try { $r = & $Action; if ($r -is [IDisposable]) { $r.Dispose() }; Assert-True $false "$Message (was accepted)" }
    catch {
        $text = Get-Inner $_
        $short = if ($text.Length -gt 170) { $text.Substring(0, 170) + '...' } else { $text }
        Assert-True (-not $Reason -or $text -match $Reason) "$Message [$short]"
    }
}
if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [Runtime.InteropServices.Architecture]::X64) {
    Write-Host 'STOPPED_LEASE_SUMMARY BLOCKED: the stopped lease requires Windows x64; no case was run'
    exit 1
}

$scripts = [IO.Path]::GetFullPath((Join-Path $RepositoryRoot 'installer/scripts'))
$leaseModulePath = Join-Path $scripts 'router-stopped-lease.psm1'
$leaseNativePath = Join-Path $scripts 'router-stopped-lease.cs'
$safetyPath = Join-Path $scripts 'router-uninstall-safety.cs'
$ownershipPath = Join-Path $scripts 'router-install-ownership.psm1'
$compositionPath = Join-Path $scripts 'router-release-composition.psm1'
$hostModulePath = Join-Path $scripts 'router-host-release.psm1'
$lifecycleScript = Join-Path $scripts 'router-lifecycle.ps1'
$pr6Builder = Join-Path $scripts 'build-release-package.ps1'
$pwsh = (Get-Process -Id $PID).Path

# --- static contract ---------------------------------------------------------
$tokens = $null; $errors = $null
$null = [Management.Automation.Language.Parser]::ParseFile($leaseModulePath, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0 -and (Test-Path -LiteralPath $leaseNativePath -PathType Leaf)) '[UNIT] lease module parses and its native source exists'
$moduleText = Get-Content -LiteralPath $leaseModulePath -Raw
$leaseText = Get-Content -LiteralPath $leaseNativePath -Raw
$safetyText = Get-Content -LiteralPath $safetyPath -Raw
Assert-True ($moduleText -notmatch '(?i)Set-Content|Out-File|WriteAll|Copy-Item|Move-Item|Remove-Item|New-Item|Rename-Item|Set-Acl|Set-ItemProperty|Start-Process|Stop-Process|\.Kill\(|taskkill|Invoke-Expression|\$env:|config\.toml|auth\.json|Uninstall-RouterOwnedPackage|router-lifecycle') '[UNIT] lease module has no write, ACL, attribute, process-control, environment, uninstall or Codex-config primitive'
Assert-True ($leaseText -notmatch '(?i)TerminateProcess|CreateProcess|OpenProcess|SetFileInformationByHandle|SetFileAttributes|SetSecurityInfo|SetNamedSecurityInfo|SetKernelObjectSecurity|AdjustTokenPrivileges|DeleteFile|MoveFile|WriteFile|RandomAccess\.Write|SetLength|0x40000000|Process\.Kill|\.Kill\(') '[UNIT] lease native source has no terminate, spawn, write, truncate, attribute, ACL, privilege, rename or direct-delete primitive'
Assert-True ($leaseText.Contains('internal const uint HostFileAccess = 0x80010002u;') -and ([regex]::Matches($leaseText, 'OpenExclusive\(')).Count -eq 1) '[UNIT] every Host file is opened exactly once through the PR8 exclusive open with GENERIC_READ|DELETE|FILE_WRITE_DATA'
Assert-True ($leaseText -match 'private WindowsStoppedLease\(\) \{ \}' -and $leaseText -match 'internal static WindowsStoppedLease Acquire') '[UNIT] Q: a lease can only be created by verified acquisition'
Assert-True ($leaseText.Contains('public void AssertStopped() { lock (sync) VerifyCompleteInstallationLocked(); }') -and
    $leaseText -match 'if \(state == StatePartiallyConsumed\)\r?\n\s+throw new InvalidOperationException\("stopped_lease_partially_consumed' -and
    ([regex]::Matches($leaseText, 'VerifyCompleteInstallationLocked\(\);')).Count -eq 4) '[UNIT] the PR8 AssertStopped and DeleteOwned require the complete installation (a partially consumed lease is refused first)'
Assert-True ($safetyText.Contains('internal static string VerifyOpen(') -and $safetyText.Contains('internal static void DeleteOpen(') -and
    $safetyText -match 'using \(SafeFileHandle handle = Open\(path, false\)\)\s+return VerifyOpen\(handle, path, size, sha256\);' -and
    $safetyText -match 'using \(SafeFileHandle handle = Open\(path, true\)\)\s+DeleteOpen\(handle, path, size, sha256, expectedIdentity, lease\);') '[UNIT] path and handle versions share one verification chain (PR8 path API kept)'
$deleteBody = $safetyText.Substring($safetyText.IndexOf('internal static void DeleteOpen('))
Assert-True ($deleteBody.IndexOf('lease.AssertStopped();') -gt 0 -and $deleteBody.IndexOf('lease.AssertStopped();') -lt $deleteBody.IndexOf('SetFileInformationByHandle(handle, 4,') -and
    $safetyText -notmatch 'SetFileInformationByHandle\([^,]+, (21|64)' -and $safetyText -notmatch 'new FileStream\(') '[UNIT] AssertStopped precedes FileDispositionInfo (class 4 only, no POSIX/Ex delete) and no stream owns a handle'
Assert-True ($safetyText.Contains('IStoppedRouterLease') -and $safetyText.Contains('AcquireStopped(string installRoot, Guid installationId)')) '[UNIT] the PR8 lease contract is unchanged'
$safeUninstall = Get-Content -LiteralPath (Join-Path $scripts 'router-safe-uninstall.ps1') -Raw
Assert-True ($safeUninstall -notmatch '(?i)StoppedLease|DeleteOwned|SnapshotOwned') '[UNIT] S: the PR8 uninstall orchestration never deletes through the lease (composition uninstall uses the separate transaction)'
$defaults = Get-Content -LiteralPath (Join-Path $RepositoryRoot 'local-router/config/router.defaults.json') -Raw | ConvertFrom-Json
Assert-True ($defaults.mode -ceq 'direct' -and $defaults.local_router.enabled -eq $false) '[UNIT] R: checked-in defaults remain Direct Mode / Router disabled'

# The lease must be compiled together with the PR8 helper: import it FIRST.
Import-Module $leaseModulePath -Force
Import-Module (Join-Path $scripts 'router-install-identity.psm1')
Import-Module $ownershipPath -Force
Import-Module $compositionPath -Force
Import-Module $hostModulePath
$leaseModule = Get-Module router-stopped-lease
Assert-True ((@($leaseModule.ExportedFunctions.Keys) -join ',') -ceq 'New-RouterStoppedLeaseGuard') '[UNIT] lease module exports only New-RouterStoppedLeaseGuard'
Assert-True ([CodexManager.Installation.WindowsStoppedLease].Assembly -eq [CodexManager.Installation.WindowsOwnedFile].Assembly -and
    $null -eq [CodexManager.Installation.WindowsOwnedFile].GetMethod('VerifyOpen') -and $null -eq [CodexManager.Installation.WindowsOwnedFile].GetMethod('DeleteOpen')) '[UNIT] handle consumption is internal to the lease assembly (not callable by arbitrary callers)'
Assert-True (@([CodexManager.Installation.WindowsStoppedLease].GetConstructors()).Count -eq 0) '[UNIT] Q: WindowsStoppedLease has no public constructor'
$publicMembers = @([CodexManager.Installation.WindowsStoppedLease].GetMembers([Reflection.BindingFlags]'Public,Instance,Static'))
$handleTyped = @($publicMembers | Where-Object { ($_ -is [Reflection.PropertyInfo] -and [Runtime.InteropServices.SafeHandle].IsAssignableFrom($_.PropertyType)) -or
    ($_ -is [Reflection.FieldInfo] -and [Runtime.InteropServices.SafeHandle].IsAssignableFrom($_.FieldType)) -or
    ($_ -is [Reflection.MethodInfo] -and [Runtime.InteropServices.SafeHandle].IsAssignableFrom($_.ReturnType)) })
$nested = @([CodexManager.Installation.WindowsStoppedLease].GetNestedTypes([Reflection.BindingFlags]'Public'))
Assert-True ($handleTyped.Count -eq 0 -and $nested.Count -eq 0) '[UNIT] Q: the lease exposes no raw handle (no public SafeHandle member, no public nested type)'

# Test-only native helper (separate assembly): probes, suspended spawns, sections, links.
if (-not ('LeaseTestNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text; using Microsoft.Win32.SafeHandles;
public sealed class LeaseTestProcess {
    public int Pid; public IntPtr Process, Thread; public bool Suspended;
    public void Resume() { if (Suspended) { LeaseTestNative.ResumeThread(Thread); Suspended = false; } }
    public bool WaitExit(uint ms) { return LeaseTestNative.WaitForSingleObject(Process, ms) == 0; }
    public long ExitCode() { uint c; return LeaseTestNative.GetExitCodeProcess(Process, out c) ? (long)c : -1; }
}
public static class LeaseTestNative {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct SI { public int cb; public string r, d, t; public int x, y, xs, ys, xc, yc, fa, fl; public short sw, cr; public IntPtr r2, i, o, e; }
    [StructLayout(LayoutKind.Sequential)] struct PI { public IntPtr hp, ht; public int pid, tid; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern SafeFileHandle CreateFileW(string p, uint a, uint s, IntPtr x, uint c, uint f, IntPtr t);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string cwd, ref SI si, out PI pi);
    [DllImport("kernel32.dll")] internal static extern uint ResumeThread(IntPtr t);
    [DllImport("kernel32.dll")] internal static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")] internal static extern bool GetExitCodeProcess(IntPtr h, out uint c);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateFileMappingW(SafeFileHandle h, IntPtr a, uint p, uint hi, uint lo, string n);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr MapViewOfFile(IntPtr m, uint a, uint hi, uint lo, UIntPtr n);
    [DllImport("kernel32.dll")] static extern bool UnmapViewOfFile(IntPtr v);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CreateHardLinkW(string n, string e, IntPtr s);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool MoveFileExW(string a, string b, uint f);
    // Win32 error of an open (0 = opened; the handle is closed again immediately).
    public static int Probe(string path, uint access, uint share, bool directory) {
        using (SafeFileHandle h = CreateFileW(path, access, share, IntPtr.Zero, 3, directory ? 0x02200000u : 0x00200000u, IntPtr.Zero)) { return h.IsInvalid ? Marshal.GetLastWin32Error() : 0; }
    }
    public static SafeFileHandle Hold(string path, uint access, uint share) { return CreateFileW(path, access, share, IntPtr.Zero, 3, 0, IntPtr.Zero); }
    public static int Spawn(string app, string cmd, string cwd, bool suspended, out LeaseTestProcess p) {
        p = null; SI si = new SI(); si.cb = Marshal.SizeOf(typeof(SI)); PI pi;
        if (!CreateProcessW(app, new StringBuilder(cmd), IntPtr.Zero, IntPtr.Zero, false, 0x08000000u | (suspended ? 4u : 0u), IntPtr.Zero, cwd, ref si, out pi)) return Marshal.GetLastWin32Error();
        p = new LeaseTestProcess { Pid = pi.pid, Process = pi.hp, Thread = pi.ht, Suspended = suspended }; return 0;
    }
    // A section over the file with its file handle already closed (image or data).
    public static IntPtr Section(string path, bool image, bool view, out IntPtr mapped) {
        mapped = IntPtr.Zero;
        using (SafeFileHandle f = CreateFileW(path, image ? 0xA0000000u : 0x80000000u, 1, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
            if (f.IsInvalid) return IntPtr.Zero;
            IntPtr s = CreateFileMappingW(f, IntPtr.Zero, image ? 0x01000002u : 0x02u, 0, 0, null);
            if (s != IntPtr.Zero && view) mapped = MapViewOfFile(s, 4, 0, 0, UIntPtr.Zero);
            return s;
        }
    }
    public static void CloseSection(IntPtr s, IntPtr v) { if (v != IntPtr.Zero) UnmapViewOfFile(v); if (s != IntPtr.Zero) CloseHandle(s); }
    public static int HardLink(string link, string target) { return CreateHardLinkW(link, target, IntPtr.Zero) ? 0 : Marshal.GetLastWin32Error(); }
    public static int Move(string a, string b) { return MoveFileExW(a, b, 0) ? 0 : Marshal.GetLastWin32Error(); }
    public static int MoveReplace(string a, string b) { return MoveFileExW(a, b, 1) ? 0 : Marshal.GetLastWin32Error(); }
    // Native BY_HANDLE_FILE_INFORMATION: FILETIME is two DWORDs (4-byte aligned), so the
    // three timestamps are uint pairs; a long here would pad and shift every later field.
    [StructLayout(LayoutKind.Sequential)] struct BHFI { public uint a, cl, ch, xl, xh, wl, wh, v, sh, sl, l, ih, il; }
    public static string BhfiLayout() {
        return Marshal.SizeOf(typeof(BHFI)) + ";v@" + Marshal.OffsetOf(typeof(BHFI), "v") + ";l@" + Marshal.OffsetOf(typeof(BHFI), "l") + ";il@" + Marshal.OffsetOf(typeof(BHFI), "il");
    }
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetFileInformationByHandle(SafeFileHandle h, out BHFI i);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern uint GetFinalPathNameByHandleW(SafeFileHandle h, StringBuilder p, uint n, uint f);
    // Native identity of a directory (attribute-only open, all sharing: observes, never blocks).
    public static string DirId(string path) {
        using (SafeFileHandle h = CreateFileW(path, 0x00100080u, 7, IntPtr.Zero, 3, 0x02200000u, IntPtr.Zero)) {
            BHFI i; if (h.IsInvalid || !GetFileInformationByHandle(h, out i)) return "";
            return i.v.ToString("x8") + ":" + i.ih.ToString("x8") + i.il.ToString("x8");
        }
    }
    // Final path of an already-open handle (read-only observation).
    public static string FinalPath(SafeFileHandle h) { StringBuilder b = new StringBuilder(32768); return GetFinalPathNameByHandleW(h, b, 32768, 0) == 0 ? "" : b.ToString(); }
}
'@
}

if ([LeaseTestNative]::BhfiLayout() -cne '52;v@28;l@40;il@48') { throw "test BY_HANDLE_FILE_INFORMATION layout is not the native one: $([LeaseTestNative]::BhfiLayout())" }
$lease = $null
$temp = Join-Path ([IO.Path]::GetTempPath()) ('lr15-sl-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $temp
$startedHomes = [Collections.Generic.List[string]]::new()
$spawned = [Collections.Generic.List[object]]::new()
$testFiles = [Collections.Generic.List[string]]::new()
$savedCodexHome = $env:CODEX_HOME
$savedToken = [Environment]::GetEnvironmentVariable('CODEX_LOCAL_ROUTER_TOKEN', 'Process')
$script:Counter = 0
$script:HostStarts = 0
function New-Dir([string]$Prefix = 'o') { $script:Counter++; $p = Join-Path $temp ($Prefix + $script:Counter); $null = New-Item -ItemType Directory -Path $p; return $p }
function Get-Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
function Get-FreePort { $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); try { return ([Net.IPEndPoint]$l.LocalEndpoint).Port } finally { $l.Stop() } }
# Each Host home lives under an owner-only private sandbox (PR10A parent rule).
function New-PrivateHome {
    $root = New-Dir 'private'
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetOwner($sid); $security.SetAccessRuleProtection($true, $false)
    $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    Set-Acl -LiteralPath $root -AclObject $security
    $codexHome = Join-Path $root 'codex-home'
    $manager = Join-Path $codexHome 'multimodel-manager\local-router'
    $null = New-Item -ItemType Directory -Force -Path $manager
    ([ordered]@{
            schema_version = 1; version = 1; mode = 'router'
            local_router = [ordered]@{ enabled = $true; port = (Get-FreePort); client_auth = [ordered]@{ mode = 'bearer_env_ref'; token_ref = 'CODEX_LOCAL_ROUTER_TOKEN' } }
            clients = @([ordered]@{ client_id = 'client.local_test'; adapter_id = 'adapter.client.local_test.responses.v1'; enabled = $true; auth_scope = 'responses:invoke'; capabilities = @('text', 'streaming', 'responses'); version = 1 })
        } | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath (Join-Path $manager 'router.config.json') -Encoding UTF8
    $startedHomes.Add($codexHome)
    return $codexHome
}
function Get-OwnerPath([string]$CodexHome) { Join-Path $CodexHome 'multimodel-manager\local-router\runtime\router.pid.json' }
function Get-EndpointPath([string]$CodexHome) { Join-Path $CodexHome 'multimodel-manager\local-router\runtime\router.control.json' }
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
function Start-InstalledHost([string]$CodexHome, $Target) {
    $script:HostStarts++
    return Invoke-Lifecycle $CodexHome 'Start' @('-ReleaseRoot', $Target.hostRoot, '-ExpectedManifestSha256', $hostReceipt.manifest_sha256,
        '-ExpectedPackageSha256', $hostReceipt.package_sha256, '-ExpectedVersion', '3.8.0', '-ExpectedSourceCommit', $commit)
}
# Waits (condition, bounded) for the Host's own control endpoint, then PR10B Stop.
function Stop-InstalledHost([string]$CodexHome) {
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    while (-not (Test-Path -LiteralPath (Get-EndpointPath $CodexHome)) -and (Test-Path -LiteralPath (Get-OwnerPath $CodexHome)) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 200 }
    $result = $null
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        $result = Invoke-Lifecycle $CodexHome 'Stop' @('-StopTimeoutSeconds', '60')
        if ($result.ExitCode -eq 0 -or $result.Error -notmatch 'control_channel_not_listening|control_endpoint_unavailable') { return $result }
        Start-Sleep -Milliseconds 500
    }
    return $result
}
# Direct start of this installation's Host (apphost or dotnet muxer), bypassing PR10B.
function Start-Direct([string]$Kind, [string]$CodexHome, $Target, [bool]$Suspended = $false) {
    $app = if ($Kind -eq 'apphost') { Join-Path $Target.hostRoot 'Router.Host.exe' } else { $dotnet }
    $cmd = if ($Kind -eq 'apphost') { '"' + $app + '"' } else { '"' + $dotnet + '" "' + (Join-Path $Target.hostRoot 'Router.Host.dll') + '"' }
    if ($Kind -eq 'apphost' -or -not $Suspended) { $script:HostStarts++ }
    $previous = $env:CODEX_HOME; $env:CODEX_HOME = $CodexHome
    try { $p = $null; $err = [LeaseTestNative]::Spawn($app, $cmd, $Target.hostRoot, $Suspended, [ref]$p) } finally { $env:CODEX_HOME = $previous }
    if ($p) { $spawned.Add($p) }
    return [pscustomobject]@{ err = $err; p = $p }
}
function Wait-Endpoint([string]$CodexHome, $Process) {
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    while (-not (Test-Path -LiteralPath (Get-EndpointPath $CodexHome)) -and [DateTime]::UtcNow -lt $deadline -and -not ($Process -and $Process.WaitExit(0))) { Start-Sleep -Milliseconds 200 }
    return (Test-Path -LiteralPath (Get-EndpointPath $CodexHome))
}
# Outcome of a start attempt made while a lease is held: did any Host actually run?
function Get-StartOutcome($Attempt, [string]$CodexHome) {
    if (-not $Attempt.p) { return [pscustomobject]@{ ran = $false; text = "spawn refused (win32 $($Attempt.err))" } }
    $Attempt.p.Resume()
    $exited = $Attempt.p.WaitExit(90000)
    $ran = (-not $exited) -or (Test-Path -LiteralPath (Get-OwnerPath $CodexHome)) -or (Test-Path -LiteralPath (Get-EndpointPath $CodexHome))
    $code = if ($exited) { '0x{0:x8}' -f $Attempt.p.ExitCode() } else { 'running' }
    return [pscustomobject]@{ ran = $ran; text = "process exited=$exited code=$code owner_record=$(Test-Path -LiteralPath (Get-OwnerPath $CodexHome))" }
}
function Get-TestHostProcesses {
    @(Get-CimInstance Win32_Process -Filter "Name = 'Router.Host.exe' or Name = 'dotnet.exe'" -ErrorAction SilentlyContinue |
        Where-Object { ($_.ExecutablePath -and $_.ExecutablePath.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase)) -or
            ($_.CommandLine -and $_.CommandLine.Contains($temp) -and $_.CommandLine.Contains('Router.Host.dll')) })
}
function Get-HostFiles($Target) { @(Get-ChildItem -LiteralPath $Target.hostRoot -Recurse -File -Force | Sort-Object FullName | ForEach-Object FullName) }
function Get-HeldCount($Target) { @(Get-HostFiles $Target | Where-Object { [LeaseTestNative]::Probe($_, 0x80000000u, 7, $false) -eq 32 }).Count }
function Get-SddlMap([string]$Root) {
    $m = [ordered]@{}
    foreach ($i in @(Get-Item -LiteralPath $Root -Force) + @(Get-ChildItem -LiteralPath $Root -Recurse -Force)) { $m[$i.FullName] = (Get-Acl -LiteralPath $i.FullName).Sddl }
    return (($m.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '|')
}
function Acquire($Target, [string]$Root = '', $Id = $null) {
    $r = if ($Root) { $Root } else { $Target.root }
    $i = if ($null -ne $Id) { [guid]$Id } else { $Target.id }
    return $guard.AcquireStopped($r, $i)
}
function Get-Bind1($Target) { Get-RouterVerifiedInstallIdentity -CompositionRoot $composition -InstallRoot $Target.root -ExpectedCompositionSha256 $digest -ExpectedInstallationId $Target.id }
# A guard whose verifier runs the real BIND1 and then performs one action before
# the native acquisition (deterministic TOCTOU window, no sleep).
function New-HookGuard([scriptblock]$AfterBind1) {
    $hookAction = $AfterBind1
    $verify = & $leaseModule { $script:Verify }
    $hooked = {
        param([string]$c, [string]$s, [string]$r, [guid]$i)
        $identity = & $verify $c $s $r $i
        $null = & $hookAction $r
        return $identity
    }.GetNewClosure()
    return [CodexManager.Installation.WindowsStoppedLeaseGuard]::new([Func[string, string, string, guid, CodexManager.Installation.StoppedLeaseIdentity]]$hooked, $composition, $digest)
}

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
    [Environment]::SetEnvironmentVariable('CODEX_LOCAL_ROUTER_TOKEN', 'lr15-stopped-lease-validator-token', 'Process')
    $hostsBefore = @(Get-TestHostProcesses).Count
    $dotnetCommand = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $dotnet = if ($env:DOTNET_ROOT -and (Test-Path -LiteralPath (Join-Path $env:DOTNET_ROOT 'dotnet.exe'))) { Join-Path $env:DOTNET_ROOT 'dotnet.exe' } elseif ($dotnetCommand) { $dotnetCommand.Source } else { throw 'dotnet host required' }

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
        return [pscustomobject]@{ root = $root; id = [guid]$receipt.installation_id; hostRoot = (Join-Path $root 'router-host') }
    }
    $install = New-Install
    $second = New-Install
    $guard = New-RouterStoppedLeaseGuard -CompositionRoot $composition -ExpectedCompositionSha256 $digest
    Assert-True ($guard -is [CodexManager.Installation.IRouterLifecycleGuard]) '[UNIT] the guard implements the PR8 IRouterLifecycleGuard contract'
    $installSddl = Get-SddlMap $install.root
    $bind1 = Get-Bind1 $install
    $hostCount = @($bind1.host_files).Count

    # --- A: complete verified installation, Host stopped ------------------------------
    $lease = $null
    $lease = Acquire $install
    Assert-True ($lease -is [CodexManager.Installation.IStoppedRouterLease] -and $lease.State -ceq 'Held' -and $lease.HostFileCount -eq $hostCount -and
        $lease.HostFileCount -eq @(Get-HostFiles $install).Count -and -not $lease.IsPartiallyConsumed) "[REAL] A: a complete verified installation yields a Held lease over all $hostCount Host files"
    Assert-True ((Get-HeldCount $install) -eq $hostCount) '[REAL] A: every Host file is held exclusively (a shared read open is refused with 32)'
    Assert-True ([LeaseTestNative]::Probe($install.root, 0x10000u, 7, $true) -ne 0 -and [LeaseTestNative]::Probe($install.hostRoot, 0x10000u, 7, $true) -ne 0) '[REAL] A: install root and Host directory cannot be opened for delete/rename while held'
    $ok = 0; for ($k = 0; $k -lt 3; $k++) { $lease.AssertStopped(); $lease.AssertCompleteInstallationStopped(); $ok++ }
    Assert-True ($ok -eq 3 -and $lease.State -ceq 'Held') '[REAL] N: AssertStopped re-verifies identity, ledger, handles, content and tree on every call'
    $lease.Dispose(); $lease.Dispose()
    Assert-True ($lease.State -ceq 'Disposed' -and (Get-HeldCount $install) -eq 0 -and [LeaseTestNative]::Probe($install.root, 0x10000u, 7, $true) -eq 0) '[REAL] P: repeated Dispose is safe and releases every handle'
    Assert-Refused { $lease.AssertStopped() } '[REAL] P: a disposed lease refuses AssertStopped' 'stopped_lease_not_held: Disposed'

    # --- B/C: identity --------------------------------------------------------------
    Assert-Refused { Acquire $install -Id ([guid]::NewGuid()) } '[REAL] B: wrong InstallationId refused' 'stopped_lease_identity_unverified'
    Assert-Refused { Acquire $install -Id $second.id } '[REAL] B: another installation''s id cannot borrow this root' 'stopped_lease_identity_unverified'
    Assert-Refused { Acquire $install -Root $second.root } '[REAL] C: wrong InstallRoot refused' 'stopped_lease_identity_unverified'
    Assert-Refused { Acquire $install -Root ($install.root + '\') } '[REAL] C: non-canonical InstallRoot refused' 'stopped_lease_'
    Assert-Refused { $guard.AcquireStopped($install.root, [guid]::Empty) } '[UNIT] empty InstallationId refused' 'stopped_lease_'

    # --- D: content / native identity changes, including after BIND1 (TOCTOU) ----------
    $core = Join-Path $second.hostRoot 'Router.Core.dll'
    $coreBytes = [IO.File]::ReadAllBytes($core)
    $flipGuard = New-HookGuard { param($r) $p = Join-Path $r 'router-host\Router.Core.dll'; $b = [IO.File]::ReadAllBytes($p); $b[$b.Length - 1] = [byte]($b[$b.Length - 1] -bxor 0xff); [IO.File]::WriteAllBytes($p, $b) }
    Assert-Refused { $flipGuard.AcquireStopped($second.root, $second.id) } '[REAL] D: a same-size content change after BIND1 is refused by the handle-side SHA-256' 'stopped_lease_host_file_changed.*hash'
    [IO.File]::WriteAllBytes($core, $coreBytes)
    $swapGuard = New-HookGuard { param($r) $p = Join-Path $r 'router-host\Router.Core.dll'; $b = [IO.File]::ReadAllBytes($p); [IO.File]::Delete($p); [IO.File]::WriteAllBytes($p, $b) }
    Assert-Refused { $swapGuard.AcquireStopped($second.root, $second.id) } '[REAL] D: identical bytes under a NEW native file identity after BIND1 are refused' 'stopped_lease_host_file_changed.*native identity'
    $b = [IO.File]::ReadAllBytes($core); $b[0] = [byte]($b[0] -bxor 0xff); [IO.File]::WriteAllBytes($core, $b)
    Assert-Refused { Acquire $second } '[REAL] D: a changed Host file is refused (BIND1 first)' 'stopped_lease_identity_unverified'
    [IO.File]::WriteAllBytes($core, $coreBytes)
    Assert-True ((Get-Sha $core) -ceq (@($bind1.host_files | Where-Object path -ceq 'router-host/Router.Core.dll')[0].sha256)) '[REAL] D: the test asset was restored to its owned content'
    $junk = Join-Path $second.hostRoot 'unexpected.txt'; Set-Content -LiteralPath $junk -Value 'x'
    Assert-Refused { Acquire $second } '[REAL] D: an unowned file inside the Host tree is refused' 'stopped_lease_'
    Remove-Item -LiteralPath $junk

    # --- forged / partial identity input cannot produce a lease ------------------------
    $verify = & $leaseModule { $script:Verify }
    $realIdentity = & $verify $composition $digest $second.root $second.id
    $b2 = Get-Bind1 $second
    $ownSha = [string]$b2.ownership_manifest_sha256; $ownId = [string]$b2.ownership_manifest_identity
    $kept = @($b2.host_files | Where-Object { $_.path -cne 'router-host/model-catalog.json' })
    $f = @($b2.host_files)
    $dropOne = { param($c, $s, $r, $i) [CodexManager.Installation.StoppedLeaseIdentity]::new($r, $i, $s, $ownSha, $ownId,
            [string[]]@($kept.path), [long[]]@($kept.size), [string[]]@($kept.sha256), [string[]]@($kept.file_identity)) }.GetNewClosure()
    $partialGuard = [CodexManager.Installation.WindowsStoppedLeaseGuard]::new([Func[string, string, string, guid, CodexManager.Installation.StoppedLeaseIdentity]]$dropOne, $composition, $digest)
    Assert-Refused { $partialGuard.AcquireStopped($second.root, $second.id) } '[UNIT] an identity claim missing a Host file cannot yield a partial lease' 'stopped_lease_(incomplete_set|input_invalid)'
    $badHash = { param($c, $s, $r, $i) $sh = [string[]]@($f.sha256); $sh[3] = '0' * 64; [CodexManager.Installation.StoppedLeaseIdentity]::new($r, $i, $s, $ownSha, $ownId,
            [string[]]@($f.path), [long[]]@($f.size), $sh, [string[]]@($f.file_identity)) }.GetNewClosure()
    $badGuard = [CodexManager.Installation.WindowsStoppedLeaseGuard]::new([Func[string, string, string, guid, CodexManager.Installation.StoppedLeaseIdentity]]$badHash, $composition, $digest)
    Assert-Refused { $badGuard.AcquireStopped($second.root, $second.id) } '[UNIT] an edited identity claim (hash) cannot yield a lease' 'stopped_lease_incomplete_set'
    Assert-True ($null -ne $realIdentity -and (Get-HeldCount $second) -eq 0) '[REAL] P: refused acquisitions leave no handle behind'

    # --- C1: insufficient access is refused (read-only attribute on a test asset) -------
    $catalog = Join-Path $second.hostRoot 'model-catalog.json'
    Set-ItemProperty -LiteralPath $catalog -Name IsReadOnly -Value $true
    try { Assert-Refused { Acquire $second } '[REAL] C1: a Host file the user cannot open for write intent is refused (no elevation, no ACL change)' 'stopped_lease_access_denied' }
    finally { Set-ItemProperty -LiteralPath $catalog -Name IsReadOnly -Value $false }

    # --- C4: sections and partial acquisition --------------------------------------------
    $entryDll = Join-Path $install.hostRoot 'Router.Host.dll'
    $view = [IntPtr]::Zero; $section = [LeaseTestNative]::Section($entryDll, $true, $false, [ref]$view)
    try { Assert-Refused { Acquire $install } '[REAL] C4: an existing image section of the entry assembly (no view, file handle closed) refuses the lease' 'stopped_lease_host_file_in_use' }
    finally { [LeaseTestNative]::CloseSection($section, $view) }
    $view = [IntPtr]::Zero; $section = [LeaseTestNative]::Section((Join-Path $install.hostRoot 'Router.Host.exe'), $false, $true, [ref]$view)
    try {
        $lease = Acquire $install
        Assert-True ($lease.State -ceq 'Held') '[REAL] C4: a DATA view of the entry (not executable as a process) does not block the lease'
        $h = New-PrivateHome; $a = Start-Direct 'apphost' $h $install; $o = Get-StartOutcome $a $h
        Assert-True (-not $o.ran -and $a.err -eq 32) "[REAL] C4: with that data view present, the held lease still refuses an apphost start [$($o.text)]"
        $lease.Dispose()
    }
    finally { [LeaseTestNative]::CloseSection($section, $view) }
    # Another holder opens one Host file AFTER BIND1 and before the native acquisition.
    $box = @{}
    $holdGuard = New-HookGuard { param($r) $box.h = [LeaseTestNative]::Hold((Join-Path $r 'router-host\Router.Core.dll'), 0x80000000u, 1) }
    try {
        Assert-Refused { $holdGuard.AcquireStopped($install.root, $install.id) } '[REAL] C4/P: another open of one Host file after BIND1 refuses the whole lease' 'stopped_lease_host_file_in_use.*Router.Core.dll'
        Assert-True ((Get-HeldCount $install) -eq 0 -and [LeaseTestNative]::Probe((Join-Path $install.hostRoot 'Router.Core.dll'), 0x80000000u, 0, $false) -eq 32 -and [LeaseTestNative]::Probe($install.root, 0x10000u, 7, $true) -eq 0) '[REAL] P: a partial acquisition released every file and directory handle it had taken (only the other holder remains)'
    }
    finally { if ($box.h) { $box.h.Dispose() } }
    # K: a Host process created between BIND1 and the native acquisition.
    $homeK = New-PrivateHome
    $raceGuard = New-HookGuard { param($r) $box.k = Start-Direct 'apphost' $homeK $install $true }
    try { Assert-Refused { $raceGuard.AcquireStopped($install.root, $install.id) } '[REAL] K: a Host started after BIND1 but before the handles are taken refuses the lease' 'stopped_lease_host_file_in_use.*Router.Host.exe' }
    finally { if ($box.k -and $box.k.p) { $box.k.p.Resume() } }
    if ($box.k -and $box.k.p -and (Wait-Endpoint $homeK $box.k.p)) { Assert-True ((Stop-InstalledHost $homeK).ExitCode -eq 0) '[REAL] K: that Host ran normally after the refusal and was stopped through PR10B' }

    # --- E/G/L: running Hosts in several CODEX_HOMEs --------------------------------------
    $homeA = New-PrivateHome; $homeB = New-PrivateHome
    $startA = Start-InstalledHost $homeA $install
    Assert-True ($startA.ExitCode -eq 0 -and [string]$startA.Result.state -ceq 'READY') '[REAL] E: Host A (apphost) READY through PR10B Start'
    Assert-Refused { Acquire $install } '[REAL] E: no lease while an apphost Host of the installation runs' 'stopped_lease_(host_file_in_use|identity_unverified)'
    $muxB = Start-Direct 'muxer' $homeB $install
    Assert-True ((Wait-Endpoint $homeB $muxB.p) -and $muxB.err -eq 0) '[REAL] E: Host B (dotnet Router.Host.dll) running in another CODEX_HOME'
    $stale = New-PrivateHome
    $runtime = Join-Path $stale 'multimodel-manager\local-router\runtime'; $null = New-Item -ItemType Directory -Force -Path $runtime
    ([ordered]@{ schema_version = 1; lifecycle = 'STOPPED'; config_generation = 'x'; updated_at = '2026-12-01T00:00:00+00:00' } | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $runtime 'router.state.json')
    Assert-Refused { Acquire $install } '[REAL] G/L: two live Hosts (and a historical STOPPED elsewhere) give no lease' 'stopped_lease_(host_file_in_use|identity_unverified)'
    $stopA = Stop-InstalledHost $homeA
    Assert-True ($stopA.ExitCode -eq 0) '[REAL] G: Host A stopped through the PR10B graceful Stop'
    Assert-Refused { Acquire $install } '[REAL] G: stopping one Host while the dotnet-hosted one still runs grants nothing' 'stopped_lease_(host_file_in_use|identity_unverified)'
    $stopB = Stop-InstalledHost $homeB
    $lease = $null; $raceText = ''
    try { $lease = Acquire $install; $raceText = 'granted' } catch { $raceText = Get-Inner $_ }
    Assert-True ($stopB.ExitCode -eq 0 -and ($raceText -ceq 'granted' -or $raceText -match 'stopped_lease_(host_file_in_use|identity_unverified)')) "[REAL] K: acquisition immediately after the PR10B Stop returned is either a complete lease or fail-closed [$raceText]"
    if ($lease) { $lease.AssertStopped(); $lease.Dispose() }

    # --- J: a Host created but not yet published (suspended apphost) -----------------------
    $homeJ = New-PrivateHome
    $j = Start-Direct 'apphost' $homeJ $install $true
    try {
        Assert-True ($j.err -eq 0 -and -not (Test-Path -LiteralPath (Get-OwnerPath $homeJ))) '[REAL] J: apphost process created suspended, no OwnerRecord yet'
        Assert-Refused { Acquire $install } '[REAL] J: a starting Host without an OwnerRecord is not treated as stopped' 'stopped_lease_host_file_in_use.*Router.Host.exe'
    }
    finally { if ($j.p) { $j.p.Resume() } }
    if ($j.p -and (Wait-Endpoint $homeJ $j.p)) { $null = Stop-InstalledHost $homeJ }
    $homeM = New-PrivateHome
    $m = Start-Direct 'muxer' $homeM $install $true
    $lease = Acquire $install
    $o = Get-StartOutcome $m $homeM
    Assert-True ($lease.State -ceq 'Held' -and -not $o.ran) "[REAL] K: a dotnet process created before the lease but not yet loading the Host cannot run it once the lease is held [$($o.text)]"

    # --- H/I/F: start exclusion while the complete set is held -----------------------------
    $home5 = New-PrivateHome; $home6 = New-PrivateHome
    $s5 = Start-InstalledHost $home5 $install
    Assert-True ($s5.ExitCode -ne 0 -and -not (Test-Path -LiteralPath (Get-OwnerPath $home5))) "[REAL] H: PR10B Start is refused while the lease is held (exit $($s5.ExitCode))"
    foreach ($case in @(@('apphost', $home5), @('muxer', $home5), @('apphost', $home6), @('muxer', $home6))) {
        $a = Start-Direct $case[0] $case[1] $install; $o = Get-StartOutcome $a $case[1]
        Assert-True (-not $o.ran) "[REAL] H/I: direct $($case[0]) start ($(if ($case[1] -eq $home6) { 'another' } else { 'same' }) CODEX_HOME) cannot run the Host while held [$($o.text)]"
    }
    $s6 = Start-InstalledHost $home6 $install
    Assert-True ($s6.ExitCode -ne 0 -and -not (Test-Path -LiteralPath (Get-OwnerPath $home6))) '[REAL] I: PR10B Start from another CODEX_HOME is refused while held'
    $lease.AssertStopped()
    Assert-True ($lease.State -ceq 'Held') '[REAL] N: the lease is still Held after every refused start'
    Assert-True ([LeaseTestNative]::Move($install.hostRoot, $install.hostRoot + '-moved') -ne 0 -and [LeaseTestNative]::Move($install.root, $install.root + '-moved') -ne 0 -and
        [LeaseTestNative]::Move((Join-Path $install.hostRoot 'config'), (Join-Path $install.hostRoot 'config-moved')) -ne 0) '[REAL] C6: the install root, Host directory and its subdirectory cannot be renamed or replaced while held'
    # C6 ancestors: the ancestor pins are attribute-only and share DELETE, so they do not
    # block anything themselves. Observe what Windows actually does to the parent and the
    # grandparent of the install root (both inside this run's temp tree) while held.
    $parent = Split-Path -Parent $install.root; $grand = Split-Path -Parent $parent
    $parentId = [LeaseTestNative]::DirId($parent); $grandId = [LeaseTestNative]::DirId($grand)
    $heldEntry = [CodexManager.Installation.WindowsStoppedLease].GetField('owned', [Reflection.BindingFlags]'NonPublic,Instance').GetValue($lease)[0]
    $heldHandle = $heldEntry.GetType().GetField('Handle').GetValue($heldEntry)
    $finalBefore = [LeaseTestNative]::FinalPath($heldHandle)
    $ancestorErrors = [ordered]@{}
    $ancestorErrors['rename_parent'] = [LeaseTestNative]::Move($parent, $parent + '-moved')
    if ($ancestorErrors['rename_parent'] -eq 0) { $null = [LeaseTestNative]::Move($parent + '-moved', $parent) }
    $ancestorErrors['rename_grandparent'] = [LeaseTestNative]::Move($grand, $grand + '-moved')
    if ($ancestorErrors['rename_grandparent'] -eq 0) { $null = [LeaseTestNative]::Move($grand + '-moved', $grand) }
    $decoy = New-Dir 'decoy'
    $ancestorErrors['replace_parent'] = [LeaseTestNative]::MoveReplace($decoy, $parent)
    if (Test-Path -LiteralPath $decoy) { Remove-Item -LiteralPath $decoy }
    $ancestorText = ($ancestorErrors.GetEnumerator() | ForEach-Object { "$($_.Key)=win32 $($_.Value)" }) -join ' '
    $hx = New-PrivateHome; $a = Start-Direct 'apphost' $hx $install; $o = Get-StartOutcome $a $hx
    $leaseReverify = try { $lease.AssertStopped(); 'held' } catch { 'refused:' + $_.Exception.Message }
    $lease.AssertStopped()
    $dirIdStable = ($parentId -ne '' -and [LeaseTestNative]::DirId($parent) -ceq $parentId -and [LeaseTestNative]::DirId($grand) -ceq $grandId)
    $finalStable = ($finalBefore -ne '' -and [LeaseTestNative]::FinalPath($heldHandle) -ceq $finalBefore)
    Assert-True (@($ancestorErrors.Values | Where-Object { $_ -eq 0 }).Count -eq 0 -and $parentId -ne '' -and [LeaseTestNative]::DirId($parent) -ceq $parentId -and
        [LeaseTestNative]::DirId($grand) -ceq $grandId -and $finalBefore -ne '' -and [LeaseTestNative]::FinalPath($heldHandle) -ceq $finalBefore -and
        $lease.State -ceq 'Held' -and -not $o.ran) "[REAL] C6: the parent and grandparent of the install root cannot be renamed or replaced while held; their identity, the held file's final path and the lease are unchanged and no Host can run [$ancestorText; $($o.text)]"
    $userFile = Join-Path $install.root 'user-notes.txt'; Set-Content -LiteralPath $userFile -Value 'user data'
    $lease.AssertStopped()
    Assert-True ($lease.State -ceq 'Held') '[REAL] a user file outside the Host tree does not break the lease (user files are preserved, not leased)'
    Remove-Item -LiteralPath $userFile
    $lease.Dispose()
    $o5 = Start-InstalledHost $home5 $install
    Assert-True ($o5.ExitCode -eq 0 -and [string]$o5.Result.state -ceq 'READY') '[REAL] O: after release a legitimate Host starts again through PR10B'
    $o5Stop = Stop-InstalledHost $home5
    Assert-True ($o5Stop.ExitCode -eq 0) '[REAL] O: and stops gracefully'
    Write-Host "STOPPED_LEASE_ANCESTORS $ancestorText native_dir_identity_stable=$dirIdStable held_file_final_path_stable=$finalStable lease_reverify=$leaseReverify held_start=$(if ($o.ran) { 'RAN' } else { 'refused' }) host_restart_after_release=$([string]$o5.Result.state)/exit$($o5.ExitCode) host_stop_after_restart=exit$($o5Stop.ExitCode) bhfi_layout=$([LeaseTestNative]::BhfiLayout())"

    # --- C6: the complete set is required (entry executable alone is not enough) -----------
    Assert-True ($leaseText.Contains('throw Refuse("stopped_lease_incomplete_set", "ledger Host set differs from the verified set")')) '[UNIT] C6: the lease refuses unless it covers exactly the ledger Host set'
    $exeOnly = [LeaseTestNative]::Hold((Join-Path $install.hostRoot 'Router.Host.exe'), 0x80010002u, 0)
    try {
        $hx = New-PrivateHome; $a = Start-Direct 'muxer' $hx $install
        $ranUnderExeOnly = Wait-Endpoint $hx $a.p
        Assert-True $ranUnderExeOnly '[REAL] C6: holding only the entry executable does NOT stop a dotnet-hosted start (why the complete set is held)'
    }
    finally { $exeOnly.Dispose() }
    if ($ranUnderExeOnly) { $null = Stop-InstalledHost $hx }

    # --- Broken: lost conditions break the lease permanently -------------------------------
    $lease = Acquire $second
    $link = Join-Path $second.root 'alias-of-entry.dll'; $testFiles.Add($link)
    $linkError = [LeaseTestNative]::HardLink($link, (Join-Path $second.hostRoot 'Router.Host.dll'))
    Assert-Refused { $lease.AssertStopped() } "[REAL] a hard link created while held (the handle cannot prevent it, win32 $linkError) breaks the lease" 'stopped_lease_broken.*hard link'
    Assert-Refused { $lease.AssertStopped() } '[REAL] Broken is permanent: a later AssertStopped is still refused' 'stopped_lease_not_held: Broken'
    Assert-Refused { $lease.SnapshotOwned('router-host/Router.Host.exe') } '[REAL] a Broken lease refuses every consumption' 'stopped_lease_not_held: Broken'
    $lease.Dispose()
    if (Test-Path -LiteralPath $link) { Remove-Item -LiteralPath $link }
    Assert-True ($lease.State -ceq 'Disposed' -and (Get-HeldCount $second) -eq 0) '[REAL] a Broken lease still releases its handles on Dispose'
    $lease = Acquire $second
    $extra = Join-Path $second.hostRoot 'added.dll'; $testFiles.Add($extra); Set-Content -LiteralPath $extra -Value 'x'
    Assert-Refused { $lease.AssertStopped() } '[REAL] a file added to the Host tree while held breaks the lease' 'stopped_lease_broken.*unexpected file'
    Remove-Item -LiteralPath $extra; $lease.Dispose()
    $lease = Acquire $second
    $ownedField = [CodexManager.Installation.WindowsStoppedLease].GetField('owned', [Reflection.BindingFlags]'NonPublic,Instance')
    $entry = $ownedField.GetValue($lease)[3]
    $entry.GetType().GetField('Handle').GetValue($entry).Dispose()
    Assert-Refused { $lease.AssertStopped() } '[UNIT] a lease handle closed early (reflection fault injection) breaks the lease' 'stopped_lease_broken'
    $lease.Dispose()

    # --- Q: other objects cannot stand in for a lease ----------------------------------------
    $snapFile = Join-Path (New-Dir 'q') 'owned.bin'; [IO.File]::WriteAllBytes($snapFile, [byte[]](1..64)); $snapSha = Get-Sha $snapFile
    $snapId = [CodexManager.Installation.WindowsOwnedFile]::Snapshot($snapFile, 64, $snapSha)
    foreach ($fake in @($bind1, [pscustomobject]@{ State = 'Held'; stop_proof = $true }, '{"state":"Held"}', $true)) {
        Assert-Refused { [CodexManager.Installation.WindowsOwnedFile]::Delete($snapFile, 64, $snapSha, $snapId, $fake) } "[UNIT] Q: a $($fake.GetType().Name) cannot be used as a stopped lease" ''
    }
    Assert-True (Test-Path -LiteralPath $snapFile) '[REAL] Q: no forged lease deleted the file'
    $null = Invoke-Expression @'
class LeaseTestRefusingLease : CodexManager.Installation.IStoppedRouterLease {
    [int]$Calls = 0
    [void] AssertStopped() { $this.Calls++; throw 'test lease refuses' }
    [void] Dispose() { }
}
class LeaseTestCountingLease : CodexManager.Installation.IStoppedRouterLease {
    [int]$Calls = 0
    [void] AssertStopped() { $this.Calls++ }
    [void] Dispose() { }
}
'@
    $refusing = Invoke-Expression '[LeaseTestRefusingLease]::new()'
    Assert-Refused { [CodexManager.Installation.WindowsOwnedFile]::Delete($snapFile, 64, $snapSha, $snapId, $refusing) } '[REAL] PR8 path Delete calls AssertStopped before deleting (refusing lease keeps the file)' 'test lease refuses'
    Assert-True ((Test-Path -LiteralPath $snapFile) -and $refusing.Calls -eq 1) '[REAL] PR8 path Delete: the refused file is intact'
    $counting = Invoke-Expression '[LeaseTestCountingLease]::new()'
    [CodexManager.Installation.WindowsOwnedFile]::Delete($snapFile, 64, $snapSha, $snapId, $counting)
    Assert-True (-not (Test-Path -LiteralPath $snapFile) -and $counting.Calls -eq 1) '[REAL] PR8 path Delete still deletes a verified file after exactly one AssertStopped (path version preserved)'

    # --- C5/C7: controlled consumption through the lease's own handles ----------------------
    $third = New-Install
    $b3 = Get-Bind1 $third
    $exeEntry = @($b3.host_files | Where-Object path -ceq 'router-host/Router.Host.exe')[0]
    $dllEntry = @($b3.host_files | Where-Object path -ceq 'router-host/Router.Host.dll')[0]
    $lease = Acquire $third
    Assert-True ($lease.SnapshotOwned('router-host/Router.Host.dll') -ceq $dllEntry.file_identity) '[REAL] C5: SnapshotOwned re-proves an owned file on the held handle (same identity as BIND1)'
    Assert-Refused { $lease.DeleteOwned('router-host/Router.Host.exe', $exeEntry.size, ('0' * 64), $exeEntry.file_identity) } '[REAL] C5: content values that disagree with the verified ledger refuse consumption' 'stopped_lease_consumption_mismatch'
    Assert-Refused { $lease.DeleteOwned('router-host/Router.Host.exe', $exeEntry.size, $exeEntry.sha256, '00000000:0000000000000000') } '[REAL] C5: a wrong native identity refuses consumption' 'stopped_lease_consumption_mismatch'
    Assert-Refused { $lease.DeleteOwned('router-host/../router-install-ownership.json', 1, ('0' * 64), 'x') } '[REAL] C5: only owned Host files can be consumed' 'stopped_lease_not_owned'
    Assert-True ($lease.State -ceq 'Held' -and (Test-Path -LiteralPath $exeEntry.full_path)) '[REAL] C5: refused consumption keeps the file and the lease Held'
    $pr8Assert = [CodexManager.Installation.IStoppedRouterLease].GetMethod('AssertStopped')
    $null = $pr8Assert.Invoke($lease, @())
    $lease.AssertCompleteInstallationStopped()
    Assert-True ($lease.State -ceq 'Held') '[REAL] C5-1: a complete lease passes AssertStopped through the PR8 IStoppedRouterLease interface'
    $lease.DeleteOwned('router-host/Router.Host.exe', $exeEntry.size, $exeEntry.sha256, $exeEntry.file_identity)
    Assert-True (-not (Test-Path -LiteralPath $exeEntry.full_path) -and $lease.IsPartiallyConsumed -and $lease.ConsumedCount -eq 1 -and $lease.State -ceq 'PartiallyConsumed') '[REAL] C5-2: the first DeleteOwned deleted the entry through the SAME held handle (FileDispositionInfo) and the lease is PartiallyConsumed'
    Assert-Refused { $null = $pr8Assert.Invoke($lease, @()) } '[REAL] C5-3: after a consumption the PR8 IStoppedRouterLease.AssertStopped refuses (no complete-installation evidence)' 'stopped_lease_partially_consumed'
    Assert-Refused { $lease.AssertCompleteInstallationStopped() } '[REAL] C5-4: a partially consumed lease is not evidence that the complete installation is stopped' 'stopped_lease_partially_consumed'
    $pr8File = Join-Path (New-Dir 'q') 'disposable.bin'; [IO.File]::WriteAllBytes($pr8File, [byte[]](65..128)); $pr8Sha = Get-Sha $pr8File
    $pr8Id = [CodexManager.Installation.WindowsOwnedFile]::Snapshot($pr8File, 64, $pr8Sha)
    Assert-Refused { [CodexManager.Installation.WindowsOwnedFile]::Delete($pr8File, 64, $pr8Sha, $pr8Id, $lease) } '[REAL] C5-5: the original PR8 WindowsOwnedFile.Delete refuses a partially consumed real lease' 'stopped_lease_partially_consumed'
    Assert-True ((Test-Path -LiteralPath $pr8File) -and (Get-Sha $pr8File) -ceq $pr8Sha -and [CodexManager.Installation.WindowsOwnedFile]::Snapshot($pr8File, 64, $pr8Sha) -ceq $pr8Id) '[REAL] C5-5: the disposable PR8 test file is intact (same bytes and identity)'
    Assert-Refused { $lease.DeleteOwned('router-host/Router.Host.dll', $dllEntry.size, $dllEntry.sha256, $dllEntry.file_identity) } '[REAL] C5-6: a second consumption fails closed' 'stopped_lease_partially_consumed'
    Assert-Refused { $lease.DeleteOwned('router-host/Router.Host.exe', $exeEntry.size, $exeEntry.sha256, $exeEntry.file_identity) } '[REAL] C5-6: an entry cannot be consumed twice' 'stopped_lease_partially_consumed'
    Assert-True ((Test-Path -LiteralPath $dllEntry.full_path) -and [LeaseTestNative]::Probe($dllEntry.full_path, 0x80000000u, 7, $false) -eq 32 -and $lease.State -ceq 'PartiallyConsumed') '[REAL] C5-6: the refused second target is intact and still exclusively held'
    $lease.VerifyRemainingResourcesHeld()
    Assert-True ((Get-HeldCount $third) -eq ($hostCount - 1) -and $lease.State -ceq 'PartiallyConsumed') '[REAL] C7: every remaining Host file stays exclusively held after a consumption (resource check passes; it is not stop evidence)'
    Copy-Item -LiteralPath (Join-Path $install.hostRoot 'Router.Host.exe') -Destination $exeEntry.full_path; $testFiles.Add($exeEntry.full_path)
    $h7 = New-PrivateHome; $a = Start-Direct 'apphost' $h7 $third; $o = Get-StartOutcome $a $h7
    Assert-True (-not $o.ran) "[REAL] C7: a re-created entry executable cannot run the Host while the remaining set is held [$($o.text)]"
    Assert-Refused { $lease.VerifyRemainingResourcesHeld() } '[REAL] C7: a consumed path that reappears breaks the lease' 'stopped_lease_broken.*reappeared'
    Assert-Refused { $lease.AssertStopped() } '[REAL] C7: the broken partially consumed lease stays refused' 'stopped_lease_not_held: Broken'
    $lease.Dispose()
    Assert-True ((Get-HeldCount $third) -eq 0 -and $lease.State -ceq 'Disposed') '[REAL] C5-8: Dispose of the consumed-then-broken lease released every remaining handle'
    Assert-Refused { $lease.DeleteOwned('router-host/Router.Host.dll', $dllEntry.size, $dllEntry.sha256, $dllEntry.file_identity) } '[REAL] a disposed lease refuses consumption' 'stopped_lease_not_held: Disposed'
    Assert-True (Test-Path -LiteralPath $dllEntry.full_path) '[REAL] Dispose never deletes an installation file'
    # A partially consumed lease keeps detecting lost conditions (hard link to a held file).
    $lease = Acquire $third
    $lease.DeleteOwned('router-host/Router.Host.dll', $dllEntry.size, $dllEntry.sha256, $dllEntry.file_identity)
    $lease.VerifyRemainingResourcesHeld()
    $link3 = Join-Path $third.root 'alias-after-consumption.exe'; $testFiles.Add($link3)
    $link3Error = [LeaseTestNative]::HardLink($link3, (Join-Path $third.hostRoot 'Router.Host.exe'))
    Assert-Refused { $lease.VerifyRemainingResourcesHeld() } "[REAL] a hard link to a remaining held file breaks a partially consumed lease (win32 $link3Error)" 'stopped_lease_broken.*hard link'
    $lease.Dispose()
    if (Test-Path -LiteralPath $link3) { Remove-Item -LiteralPath $link3 }
    Assert-True ((Get-HeldCount $third) -eq 0 -and $lease.State -ceq 'Disposed') '[REAL] C5-8: Dispose after a partial consumption releases every resource'

    # --- P: a lease holder that exits without Dispose releases everything (kernel) ---------
    $script:Counter++
    $child = Join-Path $temp "child$($script:Counter).ps1"
    Set-Content -LiteralPath $child -Encoding utf8NoBOM -Value @"
`$ErrorActionPreference = 'Stop'
Import-Module '$leaseModulePath'
`$g = New-RouterStoppedLeaseGuard -CompositionRoot '$composition' -ExpectedCompositionSha256 '$digest'
`$l = `$g.AcquireStopped('$($install.root)', [guid]'$($install.id)')
Write-Output ('HELD ' + `$l.HostFileCount)
[Environment]::Exit(3)
"@
    $childOut = @(& $pwsh -NoLogo -NoProfile -File $child 2>&1); $childExit = $LASTEXITCODE
    Assert-True ($childExit -eq 3 -and ($childOut -join ' ') -match "HELD $hostCount" -and (Get-HeldCount $install) -eq 0) '[REAL] P: a lease holder process that exits without Dispose leaves no handle (kernel release)'
    $h8 = New-PrivateHome; $s8 = Start-InstalledHost $h8 $install
    Assert-True ($s8.ExitCode -eq 0 -and [string]$s8.Result.state -ceq 'READY' -and (Stop-InstalledHost $h8).ExitCode -eq 0) '[REAL] O: after the holder exited, a legitimate Host starts and stops again'

    # --- S: composition uninstall is never granted by the lease alone ----------------------
    $beforeS = @(Get-ChildItem -LiteralPath $second.root -Recurse -File -Force).Count
    Assert-Refused { Uninstall-RouterOwnedPackage -PackageRoot $composition -InstallRoot $second.root -ExpectedPackageSha256 $digest -ExpectedInstallationId $second.id -Execute -LifecycleGuard $guard -Confirm:$false } '[REAL] S: PR8 composition uninstall with a real lease guard but no trusted digest store fails closed' 'composition_uninstall_digest_store_required'
    Assert-True (@(Get-ChildItem -LiteralPath $second.root -Recurse -File -Force).Count -eq $beforeS -and (Get-HeldCount $second) -eq 0) '[REAL] S: no installed file was removed and nothing stays held'

    # --- T: environment ---------------------------------------------------------------------
    Assert-True ((Get-SddlMap $install.root) -ceq $installSddl) '[REAL] T: every ACL in the leased installation is byte-identical before and after'
    $installedDefaults = Get-Content -LiteralPath (Join-Path $install.hostRoot 'config/router.defaults.json') -Raw | ConvertFrom-Json
    Assert-True ($installedDefaults.mode -ceq 'direct' -and $installedDefaults.local_router.enabled -eq $false) '[REAL] R: installed Host defaults remain Direct Mode / Router disabled'
    Assert-True ((Get-UserConfigStamp) -ceq $userConfigBefore -and (Test-Path -LiteralPath (Join-Path $HOME '.codex\multimodel-manager\local-router\runtime\router.pid.json')) -eq $userRuntimeBefore) '[REAL] T: the real user Codex configuration and runtime were not touched'
    foreach ($p in $spawned) { $p.Resume(); $null = $p.WaitExit(90000) }
    Assert-True (@(Get-TestHostProcesses).Count -eq $hostsBefore) '[REAL] every Host this run started has exited (graceful Stop or refused start); none was killed'

    $timer.Stop()
    Write-Host 'STOPPED_LEASE_DEFERRED e2e_composition_uninstall=separate_transaction(validate-router-composition-uninstall) partial_uninstall_recovery=separate_transaction lease_deletion_authority=none upgrade_restore=DEFERRED'
    Write-Host 'STOPPED_LEASE_CLAIMS evidence=exclusive_write_intent_handles_on_complete_host_set pr10b_stop_proof=false all_processes_exited=false arbitrary_assembly_loading=not_covered partial_consumption=not_stop_evidence single_consumption_only=true kills=0 acl_changes=0 lease_uninstall_authority=none threat_model=same-user D5=not-claimed'
    Write-Host "STOPPED_LEASE_SUMMARY PASS=$passes FAIL=$($failures.Count) real_cases=$($script:Real) unit_cases=$($script:Unit) WindowsNative=True real_host_publishes=1 real_host_starts=$($script:HostStarts) publish_seconds=$([int]$publishTimer.Elapsed.TotalSeconds) elapsed_seconds=$([int]$timer.Elapsed.TotalSeconds) mocks=0"
    if ($failures.Count) { exit 1 }
    Write-Host 'Router stopped lease validation PASSED'
}
finally {
    if ($lease) { try { $lease.Dispose() } catch { } }
    # Graceful only: resume anything this run created, then ask every Host this run
    # started to stop through PR10B. Nothing is killed; a survivor fails the run.
    foreach ($p in $spawned) { try { $p.Resume() } catch { } }
    foreach ($h in $startedHomes) {
        if (Test-Path -LiteralPath (Get-OwnerPath $h)) {
            try { $null = Stop-InstalledHost $h } catch { Write-Host "cleanup stop failed for a test home: $($_.Exception.Message)" }
        }
    }
    foreach ($p in $spawned) { try { $null = $p.WaitExit(60000) } catch { } }
    $env:CODEX_HOME = $savedCodexHome
    [Environment]::SetEnvironmentVariable('CODEX_LOCAL_ROUTER_TOKEN', $savedToken, 'Process')
    $survivors = @(Get-TestHostProcesses)
    if ($survivors.Count) { Write-Host "STOPPED_LEASE_CLEANUP host_processes_still_running=$($survivors.Count) (never killed; sandbox kept)" }
    elseif (Test-Path -LiteralPath $temp) {
        foreach ($f in @(Get-ChildItem -LiteralPath $temp -Recurse -File -Force | Where-Object IsReadOnly)) { $f.IsReadOnly = $false }
        Remove-Item -LiteralPath $temp -Recurse -Force
    }
}
