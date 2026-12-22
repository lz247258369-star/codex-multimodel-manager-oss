param([string]$RepositoryRoot = (Get-Location).Path, [string[]]$Cases = @())
# LR15-PR8-COMPOSITION-UNINSTALL: real end-to-end validation of the composition uninstall
# transaction (WindowsUninstallTransaction) integrated into PR8.
#
# Exactly ONE real PR9 win-x64 Host publish per run, a real PR6 package, a real LR15 composition
# and real PR7 installations under this run's temporary directory. Real Router Hosts are started
# ONLY from this run's installations in isolated private CODEX_HOMEs and are stopped ONLY through
# the PR10B graceful Stop. Nothing is ever killed: an interrupted uninstall is a dedicated child
# test process that exits BY ITSELF at a deterministic transaction point. No ACL or system
# permission is changed (the read-only attribute is set only on a test asset). [REAL] cases run
# against actual Windows files, handles, processes and the real trusted digest store; [UNIT] cases
# are static, input-validation or reflection fault-injection checks. Nothing is mocked.
# Synchronization is deterministic (transaction test points, named events), never a fixed delay.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$RepositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot).Path
$timer = [Diagnostics.Stopwatch]::StartNew()
$passes = 0; $failures = [Collections.Generic.List[string]]::new(); $script:Real = 0; $script:Unit = 0
$script:Groups = [ordered]@{}
function Assert-True([bool]$Condition, [string]$Message) {
    if ($Message.StartsWith('[REAL]')) { $script:Real++ } elseif ($Message.StartsWith('[UNIT]')) { $script:Unit++ }
    if ($Message -match '^\[(REAL|UNIT)\] (P9|P10|P11|DS|LH)\b') {
        $g = $Matches[2]; if (-not $script:Groups.Contains($g)) { $script:Groups[$g] = @(0, 0) }
        if ($Condition) { $script:Groups[$g][0]++ } else { $script:Groups[$g][1]++ }
    }
    if ($Condition) { $script:passes++; Write-Host "PASS  $Message" }
    else { $failures.Add($Message); Write-Host "FAIL  $Message" }
}
function Get-Chain($ErrorRecord) {
    $parts = [Collections.Generic.List[string]]::new(); $e = $ErrorRecord.Exception
    while ($e) { $parts.Add($e.Message); $e = $e.InnerException }
    return ($parts -join ' <- ')
}
function Assert-Refused([scriptblock]$Action, [string]$Message, [string]$Reason = '') {
    try { $r = & $Action; if ($r -is [IDisposable]) { $r.Dispose() }; Assert-True $false "$Message (was accepted: $(($r | Select-Object -First 1 | Out-String).Trim()))" }
    catch {
        $text = Get-Chain $_
        $short = ($text -replace '\s+', ' '); if ($short.Length -gt 220) { $short = $short.Substring(0, 220) + '...' }
        Assert-True (-not $Reason -or $text -match $Reason) "$Message [$short]"
    }
}
function Test-Case([string]$Name) { return ($Cases.Count -eq 0 -or $Cases -contains $Name) }
if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [Runtime.InteropServices.Architecture]::X64) {
    Write-Host 'COMPOSITION_UNINSTALL_SUMMARY BLOCKED: the uninstall transaction requires Windows x64; no case was run'
    exit 1
}

$scripts = [IO.Path]::GetFullPath((Join-Path $RepositoryRoot 'installer/scripts'))
$leaseModulePath = Join-Path $scripts 'router-stopped-lease.psm1'
$transactionPath = Join-Path $scripts 'router-uninstall-transaction.cs'
$safetyPath = Join-Path $scripts 'router-uninstall-safety.cs'
$leaseNativePath = Join-Path $scripts 'router-stopped-lease.cs'
$ownershipPath = Join-Path $scripts 'router-install-ownership.psm1'
$compositionPath = Join-Path $scripts 'router-release-composition.psm1'
$hostModulePath = Join-Path $scripts 'router-host-release.psm1'
$lifecycleScript = Join-Path $scripts 'router-lifecycle.ps1'
$pr6Builder = Join-Path $scripts 'build-release-package.ps1'
$pwsh = (Get-Process -Id $PID).Path
$runId = [guid]::NewGuid().ToString('N').Substring(0, 8)

# --- static contract (UNIT) --------------------------------------------------------------
$txText = Get-Content -LiteralPath $transactionPath -Raw
$safetyText = Get-Content -LiteralPath $safetyPath -Raw
$leaseText = Get-Content -LiteralPath $leaseNativePath -Raw
$uninstallText = Get-Content -LiteralPath (Join-Path $scripts 'router-safe-uninstall.ps1') -Raw
Assert-True ($txText -notmatch '(?i)TerminateProcess|CreateProcess|OpenProcess|Process\.Kill|\.Kill\(|SetSecurityInfo|SetNamedSecurityInfo|SetKernelObjectSecurity|AdjustTokenPrivileges|SetFileAttributes|RemoveDirectory|DeleteFileW|Directory\.Delete|(?<![A-Za-z])File\.Delete|new FileStream\(') '[UNIT] transaction source has no terminate, spawn, ACL, privilege, attribute, directory-delete, path-delete or stream-owned-handle primitive'
$sfiCalls = @([regex]::Matches($txText, 'SetFileInformationByHandle\((\w+), (\d+),') | ForEach-Object { "$($_.Groups[1].Value):$($_.Groups[2].Value)" })
Assert-True ($txText -notmatch 'SetFileInformationByHandle\([^,]+, (21|64)' -and $safetyText -notmatch 'SetFileInformationByHandle\([^,]+, (21|64)' -and
    $txText -match 'WindowsOwnedFile\.DeleteOpenAuthorized\(e\.Handle, ' -and @([regex]::Matches($txText, 'DispositionOpen\(')).Count -eq 2 -and $txText -match 'if \(!renamed && identity\.Length > 0\) \{ try \{ DispositionOpen\(h\); \}') '[UNIT] the transaction deletes owned files only through the shared PR8 FileDispositionInfo (class 4) chain, never POSIX/Ex delete'
Assert-True (($sfiCalls -join ',') -ceq 'h:3,h:4' -and $txText -match 'private static void RenameOpen\(SafeFileHandle h, string target\)' -and $txText -match 'private static void DispositionOpen\(SafeFileHandle h\)') "[UNIT] DS: the only other SetFileInformationByHandle uses are on the store's own new temporary handle: its rename commit (class 3) and the removal of its own uncommitted temporary (class 4) [$($sfiCalls -join ',')]"
$authorizedBody = $safetyText.Substring($safetyText.IndexOf('internal static void DeleteOpenAuthorized('))
Assert-True ($authorizedBody.IndexOf('authorize();') -gt 0 -and $authorizedBody.IndexOf('authorize();') -lt $authorizedBody.IndexOf('SetFileInformationByHandle(handle, 4,') -and
    $authorizedBody.IndexOf('CheckContent(handle, size, sha256);') -lt $authorizedBody.IndexOf('authorize();')) '[UNIT] identity, path, links, reparse, size and SHA-256 are re-proven and the transaction authorization runs immediately before FileDispositionInfo on the same handle'
Assert-True ($txText.Contains('WindowsOwnedFile.DeleteOpenAuthorized(e.Handle, e.Full, e.Size, e.Sha256, e.Identity, () => AuthorizeLocked(target));') -and
    ([regex]::Matches($txText, 'DeleteOpenAuthorized\(')).Count -eq 1) '[UNIT] every transaction deletion goes through ONE authorized handle-consumption call'
Assert-True ($txText.Contains('internal const string AnchorPath = "router-host/Router.Host.dll";') -and $txText.Contains('entries.AddRange(nonHost);') -and
    $txText -match 'entries\.AddRange\(host\);\s+entries\.Add\(new Entry \{ Relative = OwnershipFile' -and $txText -match 'IsLedger = true,[^;]+;\s+entries\.Add\(anchor\);') '[UNIT] T2: fixed order non-Host -> Host (except anchor) -> ownership ledger -> Router.Host.dll (anchor last)'
Assert-True ($txText.Contains('private WindowsUninstallTransaction() { }') -and $txText -match 'internal static WindowsUninstallTransaction Begin\(') '[UNIT] a transaction can only be created by verified acquisition'
Assert-True ($leaseText.Contains('public void AssertStopped() { lock (sync) VerifyCompleteInstallationLocked(); }') -and ([regex]::Matches($leaseText, 'VerifyCompleteInstallationLocked\(\);')).Count -eq 4 -and
    $leaseText -notmatch '(?i)SetFileInformationByHandle|WriteFile|RandomAccess\.Write|MoveFile') '[UNIT] the stopped lease contract (complete-set AssertStopped, single consumption, no write primitive) is unchanged'
$compositionText = $uninstallText.Substring([Math]::Max(0, $uninstallText.IndexOf('function Invoke-RouterCompositionUninstall')))
Assert-True ($uninstallText.Contains('function Invoke-RouterCompositionUninstall') -and $compositionText -notmatch '(?i)DeleteOwned|SnapshotOwned|AcquireStopped|IStoppedRouterLease') '[UNIT] the composition path never uses the stopped lease to delete (no AcquireStopped/DeleteOwned/SnapshotOwned chaining)'
Assert-True ($uninstallText -match "Get-RouterVerifiedPackage \`$PackageRoot \`$ExpectedPackageSha256" -and $uninstallText.Contains("if (`$TrustedDigestStore) { throw 'TrustedDigestStore applies only to a composition uninstall' }")) '[UNIT] the PR6 path keeps its own verification; the digest store is refused for PR6'

Import-Module $leaseModulePath -Force
Import-Module (Join-Path $scripts 'router-install-identity.psm1')
Import-Module $ownershipPath -Force
Import-Module $compositionPath -Force
Import-Module $hostModulePath
$txType = [CodexManager.Installation.WindowsUninstallTransaction]
Assert-True (-not [CodexManager.Installation.IStoppedRouterLease].IsAssignableFrom($txType) -and @($txType.GetConstructors()).Count -eq 0) '[UNIT] the transaction is NOT an IStoppedRouterLease and has no public constructor'
$publicMembers = @($txType.GetMembers([Reflection.BindingFlags]'Public,Instance,Static'))
$handleTyped = @($publicMembers | Where-Object { ($_ -is [Reflection.PropertyInfo] -and [Runtime.InteropServices.SafeHandle].IsAssignableFrom($_.PropertyType)) -or
    ($_ -is [Reflection.FieldInfo] -and [Runtime.InteropServices.SafeHandle].IsAssignableFrom($_.FieldType)) -or
    ($_ -is [Reflection.MethodInfo] -and [Runtime.InteropServices.SafeHandle].IsAssignableFrom($_.ReturnType)) })
Assert-True ($handleTyped.Count -eq 0 -and @($txType.GetNestedTypes([Reflection.BindingFlags]'Public')).Count -eq 0 -and $txType.Assembly -eq [CodexManager.Installation.WindowsOwnedFile].Assembly) '[UNIT] the transaction exposes no raw handle and shares the PR8 assembly'
Assert-True ((@((Get-Module router-stopped-lease).ExportedFunctions.Keys) -join ',') -ceq 'New-RouterStoppedLeaseGuard' -and
    ((@((Get-Module router-install-ownership).ExportedFunctions.Keys) | Sort-Object) -join ',') -ceq 'Get-RouterOwnedRemovalPlan,Install-RouterOwnedPackage,Uninstall-RouterOwnedPackage') '[UNIT] module exports are unchanged'
$hookField = $txType.GetField('TestHook', [Reflection.BindingFlags]'NonPublic,Static')
Assert-True ($null -ne $hookField -and $null -eq $hookField.GetValue($null) -and $null -eq $txType.GetField('TestHook', [Reflection.BindingFlags]'Public,Static')) '[UNIT] the test synchronization point is internal (reflection only) and null in production'
function Set-TxHook([scriptblock]$Block) { $hookField.SetValue($null, [Action[string]]$Block) }
function Clear-TxHook { $hookField.SetValue($null, $null) }

# Test-only native helper (separate assembly): probes, suspended spawns, links, identities.
if (-not ('CuTestNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text; using Microsoft.Win32.SafeHandles;
public sealed class CuTestProcess {
    public int Pid; public IntPtr Process, Thread; public bool Suspended;
    public void Resume() { if (Suspended) { CuTestNative.ResumeThread(Thread); Suspended = false; } }
    public bool WaitExit(uint ms) { return CuTestNative.WaitForSingleObject(Process, ms) == 0; }
    public long ExitCode() { uint c; return CuTestNative.GetExitCodeProcess(Process, out c) ? (long)c : -1; }
}
public static class CuTestNative {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct SI { public int cb; public string r, d, t; public int x, y, xs, ys, xc, yc, fa, fl; public short sw, cr; public IntPtr r2, i, o, e; }
    [StructLayout(LayoutKind.Sequential)] struct PI { public IntPtr hp, ht; public int pid, tid; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern SafeFileHandle CreateFileW(string p, uint a, uint s, IntPtr x, uint c, uint f, IntPtr t);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string cwd, ref SI si, out PI pi);
    [DllImport("kernel32.dll")] internal static extern uint ResumeThread(IntPtr t);
    [DllImport("kernel32.dll")] internal static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")] internal static extern bool GetExitCodeProcess(IntPtr h, out uint c);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CreateHardLinkW(string n, string e, IntPtr s);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool MoveFileExW(string a, string b, uint f);
    // BY_HANDLE_FILE_INFORMATION: FILETIME is two 32-bit fields (8 bytes, 4-byte aligned) -> 52 bytes.
    [StructLayout(LayoutKind.Sequential)] public struct FT { public uint lo, hi; }
    [StructLayout(LayoutKind.Sequential)] public struct BHFI { public uint a; public FT c, x, w; public uint v, sh, sl, l, ih, il; }
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetFileInformationByHandle(SafeFileHandle h, out BHFI i);
    public static int Probe(string path, uint access, uint share, bool directory) {
        using (SafeFileHandle h = CreateFileW(path, access, share, IntPtr.Zero, 3, directory ? 0x02200000u : 0x00200000u, IntPtr.Zero)) { return h.IsInvalid ? Marshal.GetLastWin32Error() : 0; }
    }
    public static SafeFileHandle Hold(string path, uint access, uint share) { return CreateFileW(path, access, share, IntPtr.Zero, 3, 0, IntPtr.Zero); }
    public static int Spawn(string app, string cmd, string cwd, bool suspended, out CuTestProcess p) {
        p = null; SI si = new SI(); si.cb = Marshal.SizeOf(typeof(SI)); PI pi;
        if (!CreateProcessW(app, new StringBuilder(cmd), IntPtr.Zero, IntPtr.Zero, false, 0x08000000u | (suspended ? 4u : 0u), IntPtr.Zero, cwd, ref si, out pi)) return Marshal.GetLastWin32Error();
        p = new CuTestProcess { Pid = pi.pid, Process = pi.hp, Thread = pi.ht, Suspended = suspended }; return 0;
    }
    public static int HardLink(string link, string target) { return CreateHardLinkW(link, target, IntPtr.Zero) ? 0 : Marshal.GetLastWin32Error(); }
    public static int Move(string a, string b) { return MoveFileExW(a, b, 0) ? 0 : Marshal.GetLastWin32Error(); }
    public static int Links(string path) {
        using (SafeFileHandle h = CreateFileW(path, 0x00100080u, 7, IntPtr.Zero, 3, 0x02200000u, IntPtr.Zero)) {
            BHFI i; if (h.IsInvalid || !GetFileInformationByHandle(h, out i)) return -1; return (int)i.l;
        }
    }
    public static int StructSize() { return Marshal.SizeOf(typeof(BHFI)); }
    public static int Offset(string f) { return (int)Marshal.OffsetOf(typeof(BHFI), f); }
    // Native identity of any path (attribute-only open, all sharing: observes, never blocks).
    public static string Id(string path) {
        using (SafeFileHandle h = CreateFileW(path, 0x00100080u, 7, IntPtr.Zero, 3, 0x02200000u, IntPtr.Zero)) {
            BHFI i; if (h.IsInvalid || !GetFileInformationByHandle(h, out i)) return "";
            return i.v.ToString("x8") + ":" + i.ih.ToString("x8") + i.il.ToString("x8");
        }
    }
}
'@
}
Assert-True ([CuTestNative]::StructSize() -eq 52 -and [CuTestNative]::Offset('v') -eq 28 -and [CuTestNative]::Offset('l') -eq 40 -and [CuTestNative]::Offset('il') -eq 48) '[UNIT] test BY_HANDLE_FILE_INFORMATION layout is the native one (52 bytes; volume@28, links@40, index-low@48)'

. (Join-Path $PSScriptRoot 'composition-uninstall-isolation.ps1')
Assert-CuDirectory ([IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()))
if ([IO.Path]::GetTempPath().Contains("'") -or $scripts.Contains("'")) { throw 'CU isolation: unsafe script path' }
$temp = Join-Path ([IO.Path]::GetTempPath()) ('lr15-cu-' + $runId)
$null = New-Item -ItemType Directory -Path $temp
$startedHomes = [Collections.Generic.List[string]]::new()
$spawned = [Collections.Generic.List[object]]::new()
$children = [Collections.Generic.List[object]]::new()
$savedCodexHome = $env:CODEX_HOME
$savedToken = [Environment]::GetEnvironmentVariable('CODEX_LOCAL_ROUTER_TOKEN', 'Process')
$script:Counter = 0
$script:HostStarts = 0
$script:ChildExits = 0
function New-Dir([string]$Prefix = 'o') { $script:Counter++; $p = Join-Path $temp ($Prefix + $script:Counter); $null = New-Item -ItemType Directory -Path $p; return $p }
function Get-Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
function Get-FreePort { $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); try { return ([Net.IPEndPoint]$l.LocalEndpoint).Port } finally { $l.Stop() } }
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
function Assert-CuEnvironment {
    Assert-CuHome $temp @($fixtureHome) $env:CODEX_HOME
}
function Invoke-Lifecycle([string]$CodexHome, [string]$Action, [string[]]$Extra = @()) {
    Assert-CuEnvironment
    Assert-CuHome $temp $startedHomes $CodexHome
    $script:Counter++
    $out = Join-Path $temp "lifecycle$($script:Counter).out"; $err = Join-Path $temp "lifecycle$($script:Counter).err"
    $arguments = @('-NonInteractive', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $lifecycleScript + '"'), '-Action', $Action, '-CodexHome', ('"' + $CodexHome + '"'), '-AsJson') + $Extra
    $process = Start-Process -FilePath $pwsh -ArgumentList $arguments -Environment @{ CODEX_HOME = $CodexHome } -PassThru -NoNewWindow -RedirectStandardOutput $out -RedirectStandardError $err
    $null = $process.Handle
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
function Stop-InstalledHost([string]$CodexHome) {
    Assert-CuHome $temp $startedHomes $CodexHome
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
function Start-Direct([string]$Kind, [string]$CodexHome, $Target, [bool]$Suspended = $false) {
    $app = if ($Kind -eq 'apphost') { Join-Path $Target.hostRoot 'Router.Host.exe' } else { $dotnet }
    $cmd = if ($Kind -eq 'apphost') { '"' + $app + '"' } else { '"' + $dotnet + '" "' + (Join-Path $Target.hostRoot 'Router.Host.dll') + '"' }
    $script:HostStarts++
    Assert-CuEnvironment
    $attempt = Invoke-CuWithHome $temp $startedHomes $CodexHome {
        $p = $null
        $err = [CuTestNative]::Spawn($app, $cmd, $Target.hostRoot, $Suspended, [ref]$p)
        [pscustomobject]@{ err = $err; p = $p }
    }
    if ($attempt.p) { $spawned.Add($attempt.p) }
    return $attempt
}
function Wait-Endpoint([string]$CodexHome, $Process) {
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    while (-not (Test-Path -LiteralPath (Get-EndpointPath $CodexHome)) -and [DateTime]::UtcNow -lt $deadline -and -not ($Process -and $Process.WaitExit(0))) { Start-Sleep -Milliseconds 200 }
    return (Test-Path -LiteralPath (Get-EndpointPath $CodexHome))
}
function Get-StartOutcome($Attempt, [string]$CodexHome) {
    if (-not $Attempt.p) { return [pscustomobject]@{ ran = $false; text = "spawn refused (win32 $($Attempt.err))" } }
    $Attempt.p.Resume()
    $exited = $Attempt.p.WaitExit(90000)
    $ran = (-not $exited) -or (Test-Path -LiteralPath (Get-OwnerPath $CodexHome)) -or (Test-Path -LiteralPath (Get-EndpointPath $CodexHome))
    $code = if ($exited) { '0x{0:x8}' -f $Attempt.p.ExitCode() } else { 'running' }
    return [pscustomobject]@{ ran = $ran; text = "exited=$exited code=$code owner_record=$(Test-Path -LiteralPath (Get-OwnerPath $CodexHome))" }
}
function Get-TestHostProcesses {
    @(Get-CimInstance Win32_Process -Filter "Name = 'Router.Host.exe' or Name = 'dotnet.exe'" -ErrorAction SilentlyContinue |
        Where-Object { ($_.ExecutablePath -and $_.ExecutablePath.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase)) -or
            ($_.CommandLine -and $_.CommandLine.Contains($temp) -and $_.CommandLine.Contains('Router.Host.dll')) })
}
# Every supported start path, two CODEX_HOMEs: none may run the installation's Host.
function Assert-NoStarts($Target, [string]$Label) {
    $i = 0
    foreach ($h in @((New-PrivateHome), (New-PrivateHome))) {
        $i++
        $s = Start-InstalledHost $h $Target
        Assert-True ($s.ExitCode -ne 0 -and -not (Test-Path -LiteralPath (Get-OwnerPath $h))) "[REAL] $($Label): PR10B Start refused (CODEX_HOME $i, exit $($s.ExitCode))"
        foreach ($kind in @('apphost', 'muxer')) {
            $a = Start-Direct $kind $h $Target; $o = Get-StartOutcome $a $h
            Assert-True (-not $o.ran) "[REAL] $($Label): direct $kind start (CODEX_HOME $i) cannot run [$($o.text)]"
        }
    }
}

$userDirectory = Join-Path $HOME '.codex'
$userBefore = Get-CuUserStamp $userDirectory
$checkedUser = $false

try {
    $fixtureHome = New-Dir 'codex-env'
    $env:CODEX_HOME = $fixtureHome
    Assert-CuEnvironment
    [Environment]::SetEnvironmentVariable('CODEX_LOCAL_ROUTER_TOKEN', 'lr15-composition-uninstall-validator-token', 'Process')
    $hostsBefore = @(Get-TestHostProcesses).Count
    $dotnetCommand = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $dotnet = if ($env:DOTNET_ROOT -and (Test-Path -LiteralPath (Join-Path $env:DOTNET_ROOT 'dotnet.exe'))) { Join-Path $env:DOTNET_ROOT 'dotnet.exe' } elseif ($dotnetCommand) { $dotnetCommand.Source } else { throw 'dotnet host required' }

    $clone = Join-Path $temp 'src'
    Assert-CuEnvironment
    & git clone --no-hardlinks --quiet $RepositoryRoot $clone
    if ($LASTEXITCODE) { throw 'Temporary Git clone failed' }
    Assert-CuEnvironment
    $commit = (& git -C $clone rev-parse HEAD).Trim()
    $publishTimer = [Diagnostics.Stopwatch]::StartNew()
    Assert-CuEnvironment
    $hostReceipt = New-RouterHostRelease -SourceRoot $clone -SourceCommit $commit -OutputRoot (New-Dir 'h') -Version '3.8.0'
    $publishTimer.Stop()
    $pr6Out = New-Dir 'p'
    $command = "& '$pr6Builder' -SourceRoot '$clone' -OutputRoot '$pr6Out' -Version '3.8.0' -Include @('README.md','installer/ONE_CLICK_SETUP.cmd') -EntryPoints @('installer/ONE_CLICK_SETUP.cmd'); exit `$LASTEXITCODE"
    Assert-CuEnvironment
    $null = & $pwsh -NonInteractive -NoLogo -NoProfile -Command $command 2>&1
    if ($LASTEXITCODE -ne 0) { throw 'PR6 fixture build failed' }
    $pr6Root = (Get-ChildItem -LiteralPath $pr6Out -Directory | Select-Object -First 1).FullName
    $pr6Manifest = Get-Content -LiteralPath (Join-Path $pr6Root 'release-manifest.json') -Raw | ConvertFrom-Json
    $composed = New-RouterReleaseComposition -SourcePackageRoot $pr6Root -ExpectedSourcePackageSha256 $pr6Manifest.package_sha256 `
        -ExpectedSourceManifestSha256 (Get-Sha (Join-Path $pr6Root 'release-manifest.json')) -HostReleaseRoot $hostReceipt.release_root `
        -ExpectedHostManifestSha256 $hostReceipt.manifest_sha256 -ExpectedHostPackageSha256 $hostReceipt.package_sha256 -Version '3.8.0' -SourceCommit $commit -OutputRoot (New-Dir)
    $composition = $composed.composition_root; $digest = $composed.composition_sha256
    $guard = New-RouterStoppedLeaseGuard -CompositionRoot $composition -ExpectedCompositionSha256 $digest
    Assert-True ($guard -is [CodexManager.Installation.IRouterUninstallTransactionGuard] -and $guard -is [CodexManager.Installation.IRouterLifecycleGuard]) '[UNIT] the trusted guard offers the stopped lease AND the separate uninstall transaction entry'
    $verify = & (Get-Module router-stopped-lease) { $script:Verify }
    $recover = & (Get-Module router-stopped-lease) { $script:VerifyRecovery }

    function New-Install {
        $root = Join-Path (New-Dir 'i') 'install'
        $receipt = Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot $root -ExpectedPackageSha256 $digest
        $ledger = Get-Content -LiteralPath (Join-Path $root 'router-install-ownership.json') -Raw | ConvertFrom-Json
        $paths = [string[]]@($ledger.files | ForEach-Object { [string]$_.path })
        $nonHost = [string[]]@($paths | Where-Object { -not $_.StartsWith('router-host/') }); [Array]::Sort($nonHost, [StringComparer]::Ordinal)
        $hostOther = [string[]]@($paths | Where-Object { $_.StartsWith('router-host/') -and $_ -cne 'router-host/Router.Host.dll' }); [Array]::Sort($hostOther, [StringComparer]::Ordinal)
        $order = [string[]](@($nonHost) + @($hostOther) + @('router-install-ownership.json', 'router-host/Router.Host.dll'))
        if ($nonHost.Count -lt 2 -or $hostOther.Count -lt 6) { throw "fixture too small for the deterministic test points (non-Host $($nonHost.Count), Host $($hostOther.Count))" }
        return [pscustomobject]@{ root = $root; id = [guid]$receipt.installation_id; hostRoot = (Join-Path $root 'router-host'); order = $order; n = $order.Count; nonHost = $nonHost; hostOther = $hostOther }
    }
    function New-Store { return (New-Dir 'store') }
    function Get-RecordPath($Target, [string]$Store) { Join-Path $Store "router-uninstall-$($Target.id.ToString('D')).digest.json" }
    function Get-Record($Target, [string]$Store) { $p = Get-RecordPath $Target $Store; if (Test-Path -LiteralPath $p) { return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) }; return $null }
    function Get-ReceiptPath($Target) { Join-Path $Target.root 'router-uninstall-progress.json' }
    function Get-Present($Target) { @($Target.order | Where-Object { Test-Path -LiteralPath (Join-Path $Target.root $_) }) }
    function Get-HeldCount($Target) { @(Get-Present $Target | Where-Object { [CuTestNative]::Probe((Join-Path $Target.root $_), 0x80000000u, 7, $false) -eq 32 }).Count }
    function Invoke-Uninstall($Target, [string]$Store, [hashtable]$Extra = @{}) {
        $a = @{ PackageRoot = $composition; InstallRoot = $Target.root; ExpectedPackageSha256 = $digest; ExpectedInstallationId = $Target.id; Execute = $true; LifecycleGuard = $guard; TrustedDigestStore = $Store; Confirm = $false }
        foreach ($k in $Extra.Keys) { $a[$k] = $Extra[$k] }
        Assert-CuEnvironment
        Uninstall-RouterOwnedPackage @a
    }
    function Get-Seq([int]$Index, [string]$State) { if ($State -eq 'pending') { return 2 * $Index + 1 } else { return 2 * $Index + 2 } }
    # A dedicated child test process runs one uninstall; it may exit BY ITSELF at a test point
    # (Environment.Exit, never a kill) or pause there on a named event until released.
    function Start-ChildUninstall($Target, [string]$Store, [string]$ExitAt = '', [string]$PauseAt = '', [switch]$Decline, [string]$ScriptsRoot = $scripts) {
        Assert-CuEnvironment
        $script:Counter++
        $tag = "child$($script:Counter)"
        $file = Join-Path $temp "$tag.ps1"; $out = Join-Path $temp "$tag.out"; $err = Join-Path $temp "$tag.err"; $in = Join-Path $temp "$tag.in"
        $reachedName = "Local\lr15cu-$runId-$tag-r"; $goName = "Local\lr15cu-$runId-$tag-g"
        $confirm = if ($Decline) { '-Confirm' } else { '-Confirm:$false' }
        Set-Content -LiteralPath $file -Encoding utf8NoBOM -Value @"
`$ErrorActionPreference = 'Stop'
if (`$env:CODEX_HOME -cne '$fixtureHome' -or -not [IO.Directory]::Exists(`$env:CODEX_HOME)) { throw 'CU isolation: child CODEX_HOME mismatch' }
Import-Module '$(Join-Path $ScriptsRoot 'router-stopped-lease.psm1')'
Import-Module '$(Join-Path $ScriptsRoot 'router-install-ownership.psm1')'
`$g = New-RouterStoppedLeaseGuard -CompositionRoot '$composition' -ExpectedCompositionSha256 '$digest'
`$script:exitAt = '$ExitAt'; `$script:pauseAt = '$PauseAt'; `$script:reached = `$null; `$script:go = `$null
if (`$script:pauseAt) { `$script:reached = [Threading.EventWaitHandle]::OpenExisting('$reachedName'); `$script:go = [Threading.EventWaitHandle]::OpenExisting('$goName') }
`$field = [CodexManager.Installation.WindowsUninstallTransaction].GetField('TestHook', [Reflection.BindingFlags]'NonPublic,Static')
`$field.SetValue(`$null, [Action[string]]{ param(`$p)
    if (`$script:exitAt -and `$p -like `$script:exitAt) { [Console]::Out.WriteLine('EXIT_AT ' + `$p); [Console]::Out.Flush(); [Environment]::Exit(77) }
    if (`$script:pauseAt -and `$p -like `$script:pauseAt) { `$script:pauseAt = ''; [Console]::Out.WriteLine('PAUSED_AT ' + `$p); [Console]::Out.Flush(); `$null = `$script:reached.Set(); `$null = `$script:go.WaitOne(900000) }
})
try {
    `$r = Uninstall-RouterOwnedPackage -PackageRoot '$composition' -InstallRoot '$($Target.root)' -ExpectedPackageSha256 '$digest' -ExpectedInstallationId '$($Target.id)' -Execute -LifecycleGuard `$g -TrustedDigestStore '$Store' $confirm
    'RESULT ' + (`$r | Select-Object status, mode, final_sequence | ConvertTo-Json -Compress)
    exit 0
}
catch { `$m = `$_.Exception.Message; if (`$_.Exception.InnerException) { `$m += ' <- ' + `$_.Exception.InnerException.Message }; 'ERROR ' + (`$m -replace '\s+', ' '); exit 9 }
"@
        $reached = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $reachedName)
        $go = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $goName)
        $params = @{ Environment = @{ CODEX_HOME = $fixtureHome }; FilePath = $pwsh; ArgumentList = @('-NoProfile', '-File', ('"' + $file + '"')); PassThru = $true; NoNewWindow = $true; RedirectStandardOutput = $out; RedirectStandardError = $err }
        if ($Decline) { Set-Content -LiteralPath $in -Value 'N'; $params.RedirectStandardInput = $in }
        else { $params.ArgumentList = @('-NonInteractive') + $params.ArgumentList }
        Assert-CuEnvironment
        $proc = Start-Process @params
        $null = $proc.Handle
        $child = [pscustomobject]@{ Process = $proc; Out = $out; Err = $err; Reached = $reached; Go = $go; ExitCode = $null; Text = ''; Paused = $false }
        $children.Add($child)
        if ($PauseAt) {
            # Bounded wait on the child's own signal (or its exit); never a fixed delay.
            while (-not $reached.WaitOne(1000) -and -not $proc.HasExited) { }
            $child.Paused = $reached.WaitOne(0)
        }
        return $child
    }
    function Complete-Child($Child) {
        $null = $Child.Go.Set()
        if (-not $Child.Process.WaitForExit(900000)) { throw 'child test process did not exit (never killed)' }
        $Child.ExitCode = $Child.Process.ExitCode
        $Child.Text = (([string](Get-Content -LiteralPath $Child.Out -Raw -ErrorAction SilentlyContinue)) + ' ' + ([string](Get-Content -LiteralPath $Child.Err -Raw -ErrorAction SilentlyContinue))) -replace '\s+', ' '
        if ($Child.ExitCode -eq 77) { $script:ChildExits++ }
        return $Child
    }
    function Invoke-Child($Target, [string]$Store, [string]$ExitAt = '', [switch]$Decline) { Complete-Child (Start-ChildUninstall $Target $Store -ExitAt $ExitAt -Decline:$Decline) }
    function Short([string]$Text) { $t = $Text -replace '\s+', ' '; if ($t.Length -gt 200) { $t.Substring(0, 200) + '...' } else { $t } }

    $installSamples = [Collections.Generic.List[object]]::new()

    # ===================== A-I: complete real uninstall with continuous exclusion =====================
    if (Test-Case 'A-I') {
        $a = New-Install; $installSamples.Add($a)
        Assert-True ($a.n -ge 30 -and @(Get-Present $a).Count -eq $a.n) "[REAL] A: a real PR7 installation of the composition ($($a.n) owned files incl. ledger)"
        $b1 = Get-RouterVerifiedInstallIdentity -CompositionRoot $composition -InstallRoot $a.root -ExpectedCompositionSha256 $digest -ExpectedInstallationId $a.id
        Assert-True ($b1.verified -eq $true -and $b1.uninstall_permitted -eq $false -and $b1.stop_proof -eq $false) '[REAL] B: BIND1 verifies the installation identity (and grants nothing by itself)'
        $hc = New-PrivateHome
        $sc = Start-InstalledHost $hc $a
        Assert-True ($sc.ExitCode -eq 0 -and [string]$sc.Result.state -ceq 'READY') '[REAL] C: the installed Host is READY through PR10B Start'
        $storeA = New-Store
        Assert-Refused { Invoke-Uninstall $a $storeA } '[REAL] D: uninstall is refused while the Host runs' 'uninstall_(identity_unverified|owned_file_in_use)'
        Assert-True (@(Get-Present $a).Count -eq $a.n -and -not (Test-Path -LiteralPath (Get-ReceiptPath $a)) -and @(Get-ChildItem -LiteralPath $storeA -Force).Count -eq 0) '[REAL] D: nothing was deleted, no receipt and no trusted record were written'
        $se = Stop-InstalledHost $hc
        Assert-True ($se.ExitCode -eq 0) '[REAL] E: the Host stopped through the PR10B graceful Stop'
        # I: user and unknown files inside the installation tree.
        $userFile = Join-Path $a.root 'user-notes.txt'; Set-Content -LiteralPath $userFile -Value 'user data'
        $unknownDir = Join-Path $a.root 'user-data'; $null = New-Item -ItemType Directory -Path $unknownDir; Set-Content -LiteralPath (Join-Path $unknownDir 'keep.txt') -Value 'keep'
        $sourceDir = Split-Path -Parent (Join-Path $a.root ($a.nonHost | Where-Object { $_.StartsWith('source/') } | Select-Object -First 1))
        $unknownInOwned = Join-Path $sourceDir 'unknown-extra.txt'; Set-Content -LiteralPath $unknownInOwned -Value 'unknown'
        $userShas = @($userFile, (Join-Path $unknownDir 'keep.txt'), $unknownInOwned | ForEach-Object { Get-Sha $_ })
        $script:H = @{ t = $a; nonHostPoint = $a.nonHost[1]; hostPoint = $a.hostOther[2]; seen = [Collections.Generic.List[string]]::new() }
        Set-TxHook {
            param($p)
            $script:H.seen.Add($p)
            $t = $script:H.t
            if ($p -like "delete.before_disposition|*|$($script:H.nonHostPoint)") {
                Assert-True ([CuTestNative]::Probe((Join-Path $t.hostRoot 'Router.Host.dll'), 0x80000000u, 7, $false) -eq 32 -and (Get-HeldCount $t) -eq @(Get-Present $t).Count) '[REAL] G: during the non-Host phase every remaining owned file (anchor included) is exclusively held'
                Assert-NoStarts $t 'G non-Host phase'
            }
            elseif ($p -like "delete.before_disposition|*|$($script:H.hostPoint)") {
                Assert-True ((Get-HeldCount $t) -eq @(Get-Present $t).Count) '[REAL] G: during the Host phase every remaining owned file is exclusively held'
                Assert-NoStarts $t 'G Host phase'
            }
            elseif ($p -like 'delete.before_disposition|*|router-host/Router.Host.dll') {
                $left = @(Get-Present $t)
                Assert-True ($left.Count -eq 1 -and $left[0] -ceq 'router-host/Router.Host.dll' -and -not (Test-Path -LiteralPath (Join-Path $t.root 'router-install-ownership.json')) -and
                    [CuTestNative]::Probe((Join-Path $t.hostRoot 'Router.Host.dll'), 0x80000000u, 7, $false) -eq 32) '[REAL] G/T2: the ownership ledger is already gone and the held anchor is the ONLY remaining owned file'
                Assert-NoStarts $t 'G ledger deleted, anchor held'
            }
        }
        try { $r = Invoke-Uninstall $a $storeA } finally { Clear-TxHook }
        Assert-True ($r.status -ceq 'Completed' -and $r.mode -ceq 'Fresh' -and @($r.deleted_files).Count -eq $a.n) "[REAL] F: the valid transaction completed ($($a.n) deletions) [status=$($r.status) mode=$($r.mode)]"
        Assert-True ((@($r.deleted_files) -join '|') -ceq ($a.order -join '|')) '[REAL] F/T2: deletions happened in the exact anchor-last order (non-Host, Host, ledger, Router.Host.dll)'
        Assert-True (@(Get-Present $a).Count -eq 0) '[REAL] H: the complete owned set was deleted'
        Assert-True ((Test-Path -LiteralPath $a.hostRoot -PathType Container) -and (Test-Path -LiteralPath $sourceDir -PathType Container) -and (Test-Path -LiteralPath $a.root -PathType Container)) '[REAL] H: every directory was preserved (no directory deletion)'
        Assert-True ((@($userFile, (Join-Path $unknownDir 'keep.txt'), $unknownInOwned | ForEach-Object { Get-Sha $_ }) -join '|') -ceq ($userShas -join '|')) '[REAL] I: user files and unknown files (also inside an owned directory) were preserved byte-for-byte'
        $rec = Get-Record $a $storeA
        Assert-True ($null -ne $rec -and $rec.current_sequence -eq 2 * $a.n -and $rec.next_sequence -eq -1 -and $rec.next_sha256 -ceq '' -and $rec.current_sha256 -ceq $r.progress_sha256 -and
            (Get-Sha (Get-ReceiptPath $a)) -ceq $r.progress_sha256 -and $rec.transaction_id -ceq $r.transaction_id) '[REAL] F: the trusted store holds exactly ONE digest (the final receipt), bound to this transaction'
        $pointsSeen = @($script:H.seen | Where-Object { $_ -like 'receipt.after_write|*' }).Count
        Assert-True ($pointsSeen -eq 2 * $a.n + 1) "[REAL] F: every transition (initial + pending + done per entry = $(2 * $a.n + 1)) was written through the trusted store"
        Write-Host "COMPOSITION_UNINSTALL_TIMING files=$($a.n) acquire_ms=$($r.acquire_ms) execute_ms=$($r.execute_ms) avg_delete_ms=$([Math]::Round($r.average_delete_ms, 1)) max_delete_ms=$($r.max_delete_ms)"
        $script:Completed = [pscustomobject]@{ t = $a; store = $storeA; result = $r }
    }

    # ===================== J-M: identity, content and link refusals =====================
    if (Test-Case 'J-M') {
        $j = New-Install; $storeJ = New-Store
        Assert-Refused { Invoke-Uninstall $j $storeJ @{ ExpectedInstallationId = [guid]::NewGuid() } } '[REAL] J: wrong InstallationId refused' ''
        Assert-CuEnvironment
        Assert-Refused { $guard.BeginUninstall($j.root, [guid]::NewGuid(), $digest, $storeJ) } '[REAL] J: the guard refuses a foreign InstallationId' 'uninstall_identity_unverified'
        Assert-Refused { Invoke-Uninstall $j $storeJ @{ ExpectedPackageSha256 = ('0' * 64) } } '[REAL] K: wrong composition digest refused' 'composition_ledger_digest_mismatch|digest'
        Assert-CuEnvironment
        Assert-Refused { $guard.BeginUninstall($j.root, $j.id, ('1' * 64), $storeJ) } '[REAL] K: the guard refuses a digest other than its trusted composition' 'uninstall_identity_mismatch'
        $other = New-Install
        Assert-Refused { Invoke-Uninstall $j $storeJ @{ InstallRoot = $other.root } } '[REAL] wrong root (another installation) refused' ''
        Assert-CuEnvironment
        Assert-Refused { $guard.BeginUninstall($j.root + '\', $j.id, $digest, $storeJ) } '[REAL] non-canonical install root refused' 'uninstall_input_invalid'
        $src = Join-Path $j.root ($j.nonHost | Where-Object { $_.StartsWith('source/') } | Select-Object -First 1)
        $bytes = [IO.File]::ReadAllBytes($src); $flip = [byte[]]$bytes.Clone(); $flip[0] = [byte]($flip[0] -bxor 0xff); [IO.File]::WriteAllBytes($src, $flip)
        Assert-Refused { Invoke-Uninstall $j $storeJ } '[REAL] L: a same-size content change of a non-Host owned file is refused' 'Missing or modified owned file|owned_file_changed'
        [IO.File]::WriteAllBytes($src, $bytes)
        # TOCTOU after BIND1 and before the native acquisition (hooked trusted verifier).
        $script:H = @{ action = $null }
        $hooked = { param([string]$c, [string]$s, [string]$r, [guid]$i) $identity = & $verify $c $s $r $i; $null = & $script:H.action $r; return $identity }
        $hookGuard = [CodexManager.Installation.WindowsStoppedLeaseGuard]::new([Func[string, string, string, guid, CodexManager.Installation.StoppedLeaseIdentity]]$hooked,
            [Func[string, string, string, guid, string, string[], bool]]$recover, $composition, $digest)
        $script:H.action = { param($r) $p = Join-Path $r 'router-host\Router.Core.dll'; $b = [IO.File]::ReadAllBytes($p); [IO.File]::Delete($p); [IO.File]::WriteAllBytes($p, $b) }
        Assert-Refused { Invoke-Uninstall $j $storeJ @{ LifecycleGuard = $hookGuard } } '[REAL] L: identical Host bytes under a NEW native identity after BIND1 are refused' 'uninstall_owned_file_changed.*native identity'
        $script:H.action = { param($r) $p = Join-Path $r ($script:H.src); $b = [IO.File]::ReadAllBytes($p); $b[$b.Length - 1] = [byte]($b[$b.Length - 1] -bxor 0xff); [IO.File]::WriteAllBytes($p, $b) }
        $script:H.src = [IO.Path]::GetRelativePath($j.root, $src)
        Assert-Refused { Invoke-Uninstall $j $storeJ @{ LifecycleGuard = $hookGuard } } '[REAL] L: a non-Host content change after BIND1 is refused by the handle-side SHA-256' 'uninstall_owned_file_changed.*hash'
        [IO.File]::WriteAllBytes($src, $bytes)
        Assert-True (@(Get-Present $j).Count -eq $j.n -and -not (Test-Path -LiteralPath (Get-ReceiptPath $j)) -and @(Get-ChildItem -LiteralPath $storeJ -Force).Count -eq 0 -and (Get-HeldCount $j) -eq 0) '[REAL] J-L: every refusal deleted nothing, wrote no receipt or trusted record and left no handle'
        # M: hard link and reparse point.
        $link = Join-Path $j.root 'alias-link.bin'
        $le = [CuTestNative]::HardLink($link, $src)
        Assert-Refused { Invoke-Uninstall $j $storeJ } "[REAL] M: an owned file with a second hard link is refused (link win32 $le)" 'hard link'
        [IO.File]::Delete($link)
        $srcDir = Join-Path $j.root 'source'; $moved = Join-Path (Split-Path -Parent $j.root) 'source-moved'
        [IO.Directory]::Move($srcDir, $moved); $null = New-Item -ItemType Junction -Path $srcDir -Target $moved
        Assert-Refused { Invoke-Uninstall $j $storeJ } '[REAL] M: an owned directory replaced by a junction is refused' '(?i)reparse|link'
        [IO.Directory]::Delete($srcDir); [IO.Directory]::Move($moved, $srcDir)
        Assert-True (@(Get-Present $j).Count -eq $j.n -and @(Get-ChildItem -LiteralPath $storeJ -Force).Count -eq 0) '[REAL] M: nothing was deleted by refused link cases'
        # M during the transaction: a hard link created while held breaks it before the next deletion.
        $script:H = @{ t = $j; point = $j.order[2]; target = $j.order[5] }
        Set-TxHook { param($p) if ($p -like "delete.before_disposition|*|$($script:H.point)") { $script:H.err = [CuTestNative]::HardLink((Join-Path $script:H.t.root 'late-alias.bin'), (Join-Path $script:H.t.root $script:H.target)) } }
        try { Assert-Refused { Invoke-Uninstall $j $storeJ } '[REAL] M: a hard link created during the transaction breaks it (Broken, no further deletion)' 'uninstall_transaction_broken.*hard link' } finally { Clear-TxHook }
        Assert-True (@(Get-Present $j).Count -eq $j.n - 2 -and (Get-HeldCount $j) -eq 0) "[REAL] M: exactly the 2 entries before the break were deleted; the rest is preserved and released (link win32 $($script:H.err))"
        [IO.File]::Delete((Join-Path $j.root 'late-alias.bin'))
        $r2 = Invoke-Uninstall $j $storeJ
        Assert-True ($r2.status -ceq 'Completed' -and $r2.mode -ceq 'Recovery' -and @(Get-Present $j).Count -eq 0) '[REAL] T: after the link is removed, trusted recovery completes the same transaction'
    }

    # ===================== N/O: start races and reappearance during partial deletion =====================
    if (Test-Case 'N-O') {
        $n1 = New-Install; $storeN = New-Store
        $script:H = @{ t = $n1; point = $n1.hostOther[3]; recreated = [Collections.Generic.List[string]]::new() }
        Set-TxHook {
            param($p)
            if ($p -like "delete.before_disposition|*|$($script:H.point)") {
                $t = $script:H.t
                foreach ($rel in $t.hostOther[0..2]) { $dst = Join-Path $t.root $rel; [IO.File]::Copy((Join-Path $composition $rel), $dst, $false); $script:H.recreated.Add($dst) }
                Assert-NoStarts $t 'N deleted Host dependencies re-created mid-transaction'
            }
        }
        try { Assert-Refused { Invoke-Uninstall $n1 $storeN } '[REAL] O: re-created Host dependencies are detected before the next deletion (Broken)' 'uninstall_transaction_broken.*(reappeared|unexpected file)' } finally { Clear-TxHook }
        Assert-True (@($script:H.recreated | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 3 -and (Test-Path -LiteralPath (Join-Path $n1.root $n1.hostOther[3])) -and (Get-HeldCount $n1) -eq 0) '[REAL] O: the re-created files are preserved (never deleted) and the not-yet-deleted entry is intact'
        Assert-Refused { Invoke-Uninstall $n1 $storeN } '[REAL] O: recovery refuses while deleted paths have reappeared' 'uninstall_reappeared'
        foreach ($f in $script:H.recreated) { [IO.File]::Delete($f) }
        $script:H = @{ t = $n1; point = $n1.hostOther[5]; first = $n1.nonHost[0] }
        Set-TxHook { param($p) if ($p -like "delete.before_disposition|*|$($script:H.point)") { [IO.File]::Copy((Join-Path $composition $script:H.first), (Join-Path $script:H.t.root $script:H.first), $false) } }
        try { Assert-Refused { Invoke-Uninstall $n1 $storeN } '[REAL] O: a re-created non-Host file breaks the recovery transaction too' 'uninstall_transaction_broken.*reappeared' } finally { Clear-TxHook }
        [IO.File]::Delete((Join-Path $n1.root $n1.nonHost[0]))
        $r3 = Invoke-Uninstall $n1 $storeN
        Assert-True ($r3.status -ceq 'Completed' -and @(Get-Present $n1).Count -eq 0) '[REAL] T: repeated trusted recovery completes once the reappeared test files are gone'
    }

    # ===================== R-U + P/Q + P9-P11: interruptions, tamper and trusted digest persistence =====================
    if (Test-Case 'R-U') {
        # R: exit after pending is durable, before the delete.
        $rt = New-Install; $storeR = New-Store; $rIdx = 4; $rRel = $rt.order[$rIdx]
        $c = Invoke-Child $rt $storeR -ExitAt "delete.before_disposition|*|$rRel"
        $rec = Get-Record $rt $storeR
        Assert-True ($c.ExitCode -eq 77 -and (Test-Path -LiteralPath (Join-Path $rt.root $rRel)) -and $rec.current_sequence -eq (Get-Seq $rIdx 'pending') -and (Get-HeldCount $rt) -eq 0) '[REAL] R/Z: the test process exited by itself after pending was durable and before the delete; the file is intact and no handle survives'
        # P: receipt tamper (well-formed and torn) refused; restore -> accepted.
        $rp = Get-ReceiptPath $rt; $orig = [IO.File]::ReadAllBytes($rp)
        $text = [Text.Encoding]::UTF8.GetString($orig)
        [IO.File]::WriteAllBytes($rp, [Text.Encoding]::UTF8.GetBytes(($text -replace '"pending"', '"done"   ')))
        Assert-Refused { Invoke-Uninstall $rt $storeR } '[REAL] P: a well-formed but altered receipt (pending->done) is refused' 'uninstall_progress_unauthenticated'
        [IO.File]::WriteAllBytes($rp, [byte[]]$orig[0..($orig.Length - 40)])
        Assert-Refused { Invoke-Uninstall $rt $storeR } '[REAL] P/P11: a torn receipt is refused' 'uninstall_progress_unauthenticated'
        [IO.File]::WriteAllBytes($rp, $orig)
        # Q: missing, wrong or foreign trusted digest.
        $recPath = Get-RecordPath $rt $storeR; $recBytes = [IO.File]::ReadAllBytes($recPath)
        Assert-Refused { Invoke-Uninstall $rt (New-Store) } '[REAL] Q: recovery without the trusted digest (empty store) is refused' 'uninstall_digest_unavailable'
        Assert-Refused { Invoke-Uninstall $rt $storeR @{ ExpectedProgressSha256 = (Get-Sha $rp) } } '[REAL] Q: a bare digest argument is never accepted for a composition' 'composition_uninstall_digest_argument_refused'
        $forged = (Get-Content -LiteralPath $recPath -Raw) -replace '"current_sha256":"[0-9a-f]{64}"', ('"current_sha256":"' + ('a' * 64) + '"')
        [IO.File]::WriteAllText($recPath, $forged)
        Assert-Refused { Invoke-Uninstall $rt $storeR } '[REAL] Q: a wrong trusted digest is refused' 'uninstall_progress_unauthenticated'
        [IO.File]::WriteAllBytes($recPath, $recBytes)
        Assert-Refused { Invoke-Uninstall $rt $storeR @{ TrustedDigestStore = $rt.root } } '[REAL] Q: a digest store inside the installation is refused' 'digest_store_inside'
        Assert-Refused { Invoke-Uninstall $rt $storeR @{ TrustedDigestStore = $composition } } '[REAL] Q: the package directory is not a digest store' 'digest_store_inside'
        Assert-True ((Test-Path -LiteralPath (Join-Path $rt.root $rRel)) -and (Get-Record $rt $storeR).current_sequence -eq (Get-Seq $rIdx 'pending')) '[REAL] P/Q: every refused recovery deleted nothing and changed no trusted record'
        $rr = Invoke-Uninstall $rt $storeR
        Assert-True ($rr.status -ceq 'Completed' -and $rr.mode -ceq 'Recovery' -and @($rr.deleted_files)[0] -ceq $rRel -and @(Get-Present $rt).Count -eq 0) '[REAL] R/T: trusted recovery re-verified and deleted the pending entry, then completed'

        # S: exit after the delete, before done (handle closed; and disposition set but still open).
        foreach ($point in @('delete.after_close', 'delete.after_disposition')) {
            $st = New-Install; $storeS = New-Store; $sIdx = $st.n - 6; $sRel = $st.order[$sIdx]
            $c = Invoke-Child $st $storeS -ExitAt "$point|*|$sRel"
            Assert-True ($c.ExitCode -eq 77 -and -not (Test-Path -LiteralPath (Join-Path $st.root $sRel)) -and (Get-Record $st $storeS).current_sequence -eq (Get-Seq $sIdx 'pending')) "[REAL] S: exit at $point (Host entry $sRel): the file is gone, the receipt still says pending"
            $sr = Invoke-Uninstall $st $storeS
            Assert-True ($sr.status -ceq 'Completed' -and @($sr.recovered_absent_files) -contains $sRel -and @($sr.deleted_files) -notcontains $sRel -and @(Get-Present $st).Count -eq 0) "[REAL] S/T: recovery accepted exactly the authorized absent entry (no deletion for it) and completed"
        }

        # U / P9: the ownership ledger before and after its deletion while the anchor remains.
        $u = New-Install; $storeU = New-Store; $lIdx = $u.n - 2
        $c = Invoke-Child $u $storeU -ExitAt "receipt.after_write|$(Get-Seq $lIdx 'pending')|*"
        $rec = Get-Record $u $storeU
        Assert-True ($c.ExitCode -eq 77 -and (Test-Path -LiteralPath (Join-Path $u.root 'router-install-ownership.json')) -and $rec.current_sequence -eq (Get-Seq $lIdx 'pending') - 1 -and $rec.next_sequence -eq (Get-Seq $lIdx 'pending')) '[REAL] U/P11: exit after the ledger-pending receipt was written but before the trusted advance (store holds current + next)'
        $ur = Invoke-Uninstall $u $storeU
        Assert-True ($ur.status -ceq 'Completed' -and (@($ur.deleted_files) -join '|') -ceq 'router-install-ownership.json|router-host/Router.Host.dll') '[REAL] U: recovery before the ledger deletion accepted the trusted NEXT digest, deleted the ledger and then the anchor last'
        foreach ($case in @(@('delete.after_close', 'P9 ledger deleted, done not written'), @('store.after_advance', 'P9 ledger done, anchor ready'))) {
            $p9 = New-Install; $storeP9 = New-Store
            $pattern = if ($case[0] -eq 'delete.after_close') { 'delete.after_close|*|router-install-ownership.json' } else { "store.after_advance|$(Get-Seq $lIdx 'done')|*" }
            $anchorPath = Join-Path $p9.hostRoot 'Router.Host.dll'; $anchorId = [CuTestNative]::Id($anchorPath)
            $c = Invoke-Child $p9 $storeP9 -ExitAt $pattern
            $left = @(Get-Present $p9)
            $receiptJson = Get-Content -LiteralPath (Get-ReceiptPath $p9) -Raw | ConvertFrom-Json
            $anchorEntry = @($receiptJson.entries)[-1]
            Assert-True ($c.ExitCode -eq 77 -and $left.Count -eq 1 -and $left[0] -ceq 'router-host/Router.Host.dll' -and -not (Test-Path -LiteralPath (Join-Path $p9.root 'router-install-ownership.json'))) "[REAL] P9: $($case[1]): only the anchor remains, the ledger is gone"
            Assert-True ($anchorEntry.path -ceq 'router-host/Router.Host.dll' -and $anchorEntry.identity -ceq $anchorId -and [CuTestNative]::Id($anchorPath) -ceq $anchorId -and
                (Get-Sha $anchorPath) -ceq (@((Get-Content -LiteralPath (Join-Path $composition 'release-composition.json') -Raw | ConvertFrom-Json).files | Where-Object path -ceq 'router-host/Router.Host.dll')[0].sha256)) "[REAL] P9: $($case[1]): the anchor's native identity is the one recorded in the trusted receipt and its content is the composed one"
            $ins = $txType::Inspect($p9.root, $p9.id, $digest, $storeP9)
            $ownSha = [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($ins.OwnershipJson))).Replace('-', '').ToLowerInvariant()
            Assert-True ($ins.Mode -ceq 'Recovery' -and @($ins.MissingPaths).Count -eq $p9.n - 1 -and @($ins.MissingPaths) -notcontains 'router-host/Router.Host.dll' -and $ownSha -ceq $receiptJson.ownership_sha256 -and
                ($ins.OwnershipJson | ConvertFrom-Json).installation_id -ceq $p9.id.ToString('D')) "[REAL] P9: $($case[1]): the original ledger is proven by the authenticated receipt (digest-bound), and the authorized missing set is exactly every entry except the anchor"
            Assert-Refused { Invoke-Uninstall $p9 (New-Store) } "[REAL] P9: $($case[1]): without the trusted digest the recovery is refused" 'uninstall_digest_unavailable'
            $pr = Invoke-Uninstall $p9 $storeP9
            Assert-True ($pr.status -ceq 'Completed' -and (@($pr.deleted_files) -join '|') -ceq 'router-host/Router.Host.dll' -and @(Get-Present $p9).Count -eq 0) "[REAL] P9: $($case[1]): recovery safely completed the final anchor deletion"
        }
        $p9n = New-Install; $storeP9n = New-Store
        $c = Invoke-Child $p9n $storeP9n -ExitAt "store.after_advance|$(Get-Seq $lIdx 'done')|*"
        $anchorPath = Join-Path $p9n.hostRoot 'Router.Host.dll'; $ab = [IO.File]::ReadAllBytes($anchorPath); [IO.File]::Delete($anchorPath); [IO.File]::WriteAllBytes($anchorPath, $ab)
        Assert-Refused { Invoke-Uninstall $p9n $storeP9n } '[REAL] P9: an anchor re-created with identical bytes (new native identity) after the ledger deletion is refused' 'uninstall_owned_file_changed.*native identity'
        Assert-True ((Test-Path -LiteralPath $anchorPath) -and (Get-HeldCount $p9n) -eq 0) '[REAL] P9: the foreign anchor is preserved, nothing is held'

        # P10: final anchor boundary.
        $aIdx = $null
        $p10 = New-Install; $storeP10 = New-Store; $aIdx = $p10.n - 1
        $c = Invoke-Child $p10 $storeP10 -ExitAt 'delete.before_disposition|*|router-host/Router.Host.dll'
        Assert-True ($c.ExitCode -eq 77 -and @(Get-Present $p10).Count -eq 1 -and (Get-Record $p10 $storeP10).current_sequence -eq (Get-Seq $aIdx 'pending')) '[REAL] P10: anchor pending durable, not deleted'
        $pr = Invoke-Uninstall $p10 $storeP10
        Assert-True ($pr.status -ceq 'Completed' -and (@($pr.deleted_files) -join '|') -ceq 'router-host/Router.Host.dll') '[REAL] P10: recovery deleted the pending anchor (only it) and completed'
        $p10b = New-Install; $storeP10b = New-Store
        $c = Invoke-Child $p10b $storeP10b -ExitAt 'delete.after_close|*|router-host/Router.Host.dll'
        Assert-True ($c.ExitCode -eq 77 -and @(Get-Present $p10b).Count -eq 0 -and (Get-Record $p10b $storeP10b).current_sequence -eq (Get-Seq $aIdx 'pending')) '[REAL] P10: anchor deleted, done not yet written'
        $script:H = @{ seen = [Collections.Generic.List[string]]::new() }
        Set-TxHook { param($p) $script:H.seen.Add($p) }
        try { $pr = Invoke-Uninstall $p10b $storeP10b } finally { Clear-TxHook }
        Assert-True ($pr.status -ceq 'Completed' -and @($pr.deleted_files).Count -eq 0 -and (@($pr.recovered_absent_files) -join '|') -ceq 'router-host/Router.Host.dll' -and
            @($script:H.seen | Where-Object { $_ -like 'delete.*' }).Count -eq 0) '[REAL] P10: the anchor-missing terminal state is completed by receipt recovery only (no deletion authority, no delete call)'
        $p10c = New-Install; $storeP10c = New-Store
        $c = Invoke-Child $p10c $storeP10c -ExitAt "receipt.after_write|$(2 * $p10c.n)|*"
        Assert-True ($c.ExitCode -eq 77 -and (Get-Record $p10c $storeP10c).next_sequence -eq 2 * $p10c.n) '[REAL] P10/P11: exit after the final done receipt was written, before the trusted advance'
        $pr = Invoke-Uninstall $p10c $storeP10c
        Assert-True ($pr.status -ceq 'Completed' -and @($pr.deleted_files).Count -eq 0 -and (Get-Record $p10c $storeP10c).current_sequence -eq 2 * $p10c.n) '[REAL] P10: anchor done saved: recovery only advances the trusted digest'
        # Anchor path reappears after the deletion (crash first): never deleted, fail closed.
        $p10d = New-Install; $storeP10d = New-Store
        $c = Invoke-Child $p10d $storeP10d -ExitAt 'delete.after_close|*|router-host/Router.Host.dll'
        $anchorPath = Join-Path $p10d.hostRoot 'Router.Host.dll'
        [IO.File]::Copy((Join-Path $composition 'router-host/Router.Host.dll'), $anchorPath, $false)
        Assert-Refused { Invoke-Uninstall $p10d $storeP10d } '[REAL] P10: a re-created anchor after the deletion is refused (foreign identity), never deleted' 'uninstall_owned_file_changed.*native identity'
        Assert-True (Test-Path -LiteralPath $anchorPath) '[REAL] P10: the re-created anchor is preserved'
        # In-process: anchor path and then the whole Host set re-created right after the anchor deletion.
        foreach ($variant in @('anchor', 'full Host set')) {
            $p10e = New-Install; $storeP10e = New-Store
            $script:H = @{ t = $p10e; full = ($variant -ne 'anchor') }
            Set-TxHook {
                param($p)
                if ($p -like 'delete.after_close|*|router-host/Router.Host.dll') {
                    $t = $script:H.t
                    $set = if ($script:H.full) { @($t.hostOther) + @('router-host/Router.Host.dll') } else { @('router-host/Router.Host.dll') }
                    foreach ($rel in $set) { [IO.File]::Copy((Join-Path $composition $rel), (Join-Path $t.root $rel), $false) }
                }
            }
            try { $pr = Invoke-Uninstall $p10e $storeP10e } finally { Clear-TxHook }
            $expected = if ($variant -eq 'anchor') { 1 } else { $p10e.hostOther.Count + 1 }
            Assert-True ($pr.status -ceq 'CompletedWithAnomaly' -and @($pr.reappeared_paths).Count -eq $expected -and @($pr.deleted_files).Count -eq $p10e.n -and
                @(Get-Present $p10e).Count -eq $expected -and (Get-Record $p10e $storeP10e).current_sequence -eq 2 * $p10e.n) "[REAL] P10: $variant re-created after the anchor deletion: reported as an anomaly ($expected paths), never deleted, receipt completed"
        }
        Assert-True ($txText.Contains('StartExclusion = "ended_when_start_anchor_was_deleted"')) '[UNIT] P10: the result states that start exclusion ended at the anchor deletion (no continued exclusion is claimed)'
        # Anchor missing while other entries remain: fail closed.
        $p10f = New-Install; $storeP10f = New-Store
        $c = Invoke-Child $p10f $storeP10f -ExitAt "delete.before_disposition|*|$($p10f.hostOther[1])"
        $anchorPath = Join-Path $p10f.hostRoot 'Router.Host.dll'; $anchorBytes = [IO.File]::ReadAllBytes($anchorPath); [IO.File]::Delete($anchorPath)
        Assert-Refused { Invoke-Uninstall $p10f $storeP10f } '[REAL] P10: a missing anchor while other owned files remain is refused (no new deletion authority)' 'uninstall_unauthorized_missing'
        Assert-True (@(Get-Present $p10f).Count -eq $p10f.n - ($p10f.nonHost.Count + 1) - 1 -and (Get-HeldCount $p10f) -eq 0) '[REAL] P10: nothing further was deleted'

        # P11: trusted digest persistence windows (each in a fresh installation).
        $windows = @(
            @('store.before_persist|1|*', 'before the external save of the first pending digest'),
            @('store.after_persist|1|*', 'after the external save, before its acknowledgement'),
            @('receipt.before_write|1|*', 'after the acknowledgement, before the receipt write'),
            @('receipt.after_write|1|*', 'after the receipt write, before the trusted advance'),
            @('store.before_persist|0|*', 'before the initial external save'),
            @('receipt.before_create|0|*', 'after the initial external save, before the receipt exists'),
            @('receipt.created|0|*', 'after the empty receipt was created, before its content')
        )
        foreach ($w in $windows) {
            $p11 = New-Install; $storeP11 = New-Store
            $c = Invoke-Child $p11 $storeP11 -ExitAt $w[0]
            $present = @(Get-Present $p11).Count
            $pr = $null; $err = ''
            try { $pr = Invoke-Uninstall $p11 $storeP11 } catch { $err = Get-Chain $_ }
            Assert-True ($c.ExitCode -eq 77 -and $present -eq $p11.n -and $pr -and $pr.status -ceq 'Completed' -and @(Get-Present $p11).Count -eq 0) "[REAL] P11: exit $($w[1]): nothing was deleted and the next run completes [$(Short $err)]"
        }
        # Receiver rejection (real): the store cannot create its temporary record (a directory already
        # carries the exact temporary name this write announced).
        $p11r = New-Install; $storeRej = New-Store
        $script:H = @{ done = $false }
        Set-TxHook { param($p) if (-not $script:H.done -and $p -like 'store.temp_create|0|*') { $script:H.done = $true; $null = New-Item -ItemType Directory -Path $p.Split('|')[2] } }
        try { Assert-Refused { Invoke-Uninstall $p11r $storeRej } '[REAL] P11: a trusted store that cannot persist stops the transaction before any receipt or deletion' 'uninstall_transaction_broken.*digest store write refused' } finally { Clear-TxHook }
        Assert-True (@(Get-Present $p11r).Count -eq $p11r.n -and -not (Test-Path -LiteralPath (Get-ReceiptPath $p11r)) -and (Get-HeldCount $p11r) -eq 0) '[REAL] P11: after the rejection nothing was deleted, no receipt exists and nothing is held'
        # Receiver rejects mid-way (fault injection at the persistence point).
        $p11m = New-Install; $storeM = New-Store
        $script:H = @{ point = "store.before_persist|$(Get-Seq 3 'pending')|*" }
        Set-TxHook { param($p) if ($p -like $script:H.point) { throw 'test: trusted receiver refuses' } }
        try { Assert-Refused { Invoke-Uninstall $p11m $storeM } '[UNIT] P11: a receiver refusal mid-way stops all further deletion (fault injection)' 'uninstall_transaction_broken.*trusted receiver refuses' } finally { Clear-TxHook }
        Assert-True (@(Get-Present $p11m).Count -eq $p11m.n - 3 -and (Get-Record $p11m $storeM).current_sequence -eq (Get-Seq 2 'done')) '[REAL] P11: exactly the 3 completed entries are gone; the trusted record is unchanged'
        # Progress write failure (fault injection after the acknowledgement).
        $script:H = @{ point = "receipt.before_write|$(Get-Seq 4 'pending')|*" }
        Set-TxHook { param($p) if ($p -like $script:H.point) { throw 'test: receipt write fails' } }
        try { Assert-Refused { Invoke-Uninstall $p11m $storeM } '[UNIT] P11: a progress write failure stops all further deletion (fault injection)' 'uninstall_transaction_broken.*receipt write fails' } finally { Clear-TxHook }
        $rec = Get-Record $p11m $storeM
        Assert-True (@(Get-Present $p11m).Count -eq $p11m.n - 4 -and $rec.next_sequence -eq (Get-Seq 4 'pending')) '[REAL] P11: the receipt was not written; the trusted record holds current + staged next'
        # Old digest replay and cross-transaction replacement.
        $oldRecord = [IO.File]::ReadAllBytes((Get-RecordPath $p11m $storeM)); $oldReceipt = [IO.File]::ReadAllBytes((Get-ReceiptPath $p11m))
        $c = Invoke-Child $p11m $storeM -ExitAt "store.after_advance|$(Get-Seq 6 'done')|*"
        $newRecord = [IO.File]::ReadAllBytes((Get-RecordPath $p11m $storeM)); $newReceipt = [IO.File]::ReadAllBytes((Get-ReceiptPath $p11m))
        [IO.File]::WriteAllBytes((Get-RecordPath $p11m $storeM), $oldRecord)
        Assert-Refused { Invoke-Uninstall $p11m $storeM } '[REAL] P11: replaying an old trusted record is refused' 'uninstall_progress_unauthenticated'
        [IO.File]::WriteAllBytes((Get-RecordPath $p11m $storeM), $newRecord); [IO.File]::WriteAllBytes((Get-ReceiptPath $p11m), $oldReceipt)
        Assert-Refused { Invoke-Uninstall $p11m $storeM } '[REAL] P11: replaying an old receipt is refused' 'uninstall_progress_unauthenticated'
        [IO.File]::WriteAllBytes((Get-ReceiptPath $p11m), $newReceipt)
        $foreign = New-Install; $storeF = New-Store
        $c2 = Invoke-Child $foreign $storeF -ExitAt "store.after_advance|$(Get-Seq 6 'done')|*"
        $foreignRecord = Get-Content -LiteralPath (Get-RecordPath $foreign $storeF) -Raw
        [IO.File]::WriteAllText((Get-RecordPath $p11m $storeM), $foreignRecord)
        Assert-Refused { Invoke-Uninstall $p11m $storeM } '[REAL] P11: another installation''s trusted record is refused' 'uninstall_digest_binding_mismatch'
        $crossTx = (([Text.Encoding]::UTF8.GetString($newRecord)) -replace '"transaction_id":"[0-9a-f]{64}"', ('"transaction_id":"' + (Get-Sha (Get-ReceiptPath $foreign)) + '"'))
        [IO.File]::WriteAllText((Get-RecordPath $p11m $storeM), $crossTx)
        Assert-Refused { Invoke-Uninstall $p11m $storeM } '[REAL] P11: a record naming another transaction is refused' 'uninstall_progress_foreign_transaction'
        [IO.File]::WriteAllBytes((Get-RecordPath $p11m $storeM), $newRecord)
        $pr = Invoke-Uninstall $p11m $storeM
        Assert-True ($c.ExitCode -eq 77 -and $c2.ExitCode -eq 77 -and $pr.status -ceq 'Completed' -and @(Get-Present $p11m).Count -eq 0) '[REAL] P11: with the genuine record and receipt restored, recovery completes'
        $fr = Invoke-Uninstall $foreign $storeF
        Assert-True ($fr.status -ceq 'Completed') '[REAL] P11: the other installation completes with its own record'
    }

    # ===================== DS / LH: digest-store temporary file and ledger handle release =====================
    if (Test-Case 'DS-LH') {
        # Native state of any object at a path: identity, link count, attributes, link type/target and
        # content digest (files) or listing (directories). Observes without blocking.
        function Get-ObjState([string]$Path) {
            $i = Get-Item -LiteralPath $Path -Force
            $dir = ($i.Attributes -band [IO.FileAttributes]::Directory) -ne 0
            $content = if ($dir) { @(Get-ChildItem -LiteralPath $Path -Force -Name) -join '|' } else { Get-Sha $Path }
            "id=$([CuTestNative]::Id($Path)) links=$([CuTestNative]::Links($Path)) attr=$([int]$i.Attributes) link=$($i.LinkType) target=$(@($i.Target) -join ',') content=$content"
        }
        function Get-StoreTemps([string]$Store) { @(Get-ChildItem -LiteralPath $Store -Force -Filter '*.tmp') }
        $txSource = Get-Content -LiteralPath $transactionPath -Raw
        Assert-True ($txSource -notmatch '\.pending"' -and $txSource -notmatch 'WriteThroughReplace' -and $txSource -match 'CreateFileW\(temp, 0xC0010000u, 0, IntPtr\.Zero, 1, ' -and $txSource -match 'RenameOpen\(h, path\)') '[UNIT] DS: the store writes only a NEW per-write temporary file (CREATE_NEW, share 0) and commits it by its own handle; no fixed .pending name, no CREATE_ALWAYS'

        # Unknown objects planted at the exact temporary name a write announces (deterministic race point).
        $victimDir = New-Dir 'victim'
        $victimFile = Join-Path $victimDir 'victim.bin'; [IO.File]::WriteAllBytes($victimFile, [byte[]](1..200))
        Set-Content -LiteralPath (Join-Path $victimDir 'keep.txt') -Value 'victim directory content'
        $plants = @(
            @{ name = 'an unknown plain temporary file'; seq = '0'; plant = { param($tp) [IO.File]::WriteAllText($tp, 'unknown temporary file') } },
            @{ name = 'a hard link to an unrelated file'; seq = "$(Get-Seq 2 'pending')"; plant = { param($tp) $null = [CuTestNative]::HardLink($tp, $victimFile) } },
            @{ name = 'a reparse point (junction to an unrelated directory)'; seq = "$(Get-Seq 1 'done')"; plant = { param($tp) $null = New-Item -ItemType Junction -Path $tp -Target $victimDir } }
        )
        # The unrelated objects: identity and content (the hard-link plant adds a second NAME to the
        # victim file by design; its link count is checked separately at the end).
        function Get-VictimState { "file_id=$([CuTestNative]::Id($victimFile)) file_sha=$(Get-Sha $victimFile) dir=$(Get-ObjState $victimDir)" }
        foreach ($pl in $plants) {
            $d = New-Install; $storeD = New-Store
            $victimBefore = Get-VictimState
            $script:H = @{ done = $false; point = "store.temp_create|$($pl.seq)|*"; plant = $pl.plant; path = ''; before = '' }
            Set-TxHook { param($p) if (-not $script:H.done -and $p -like $script:H.point) { $script:H.done = $true; $script:H.path = $p.Split('|')[2]; & $script:H.plant $script:H.path; $script:H.before = Get-ObjState $script:H.path } }
            try { Assert-Refused { Invoke-Uninstall $d $storeD } "[REAL] DS: $($pl.name) at the announced temporary name refuses the write (CREATE_NEW) and breaks the transaction" 'uninstall_transaction_broken.*digest store write refused' } finally { Clear-TxHook }
            $deleted = [int][Math]::Floor([int]$pl.seq / 2)
            $after = Get-ObjState $script:H.path
            Assert-True ($script:H.before.Length -gt 0 -and $after -ceq $script:H.before -and (Get-VictimState) -ceq $victimBefore) "[REAL] DS: $($pl.name): its identity, links, attributes, target and content are unchanged, and so is the unrelated object [$after]"
            Assert-True (@(Get-Present $d).Count -eq $d.n - $deleted -and (Get-HeldCount $d) -eq 0 -and [CuTestNative]::Probe($storeD, 0x10000u, 7, $true) -eq 0) "[REAL] DS: $($pl.name): nothing beyond the $deleted completed entries was deleted and every handle (incl. the store pins) was released"
            $dr = $null; $err = ''
            try { $dr = Invoke-Uninstall $d $storeD } catch { $err = Get-Chain $_ }
            $storeNames = @(Get-ChildItem -LiteralPath $storeD -Force -Name | Sort-Object)
            Assert-True ($dr -and $dr.status -ceq 'Completed' -and @(Get-Present $d).Count -eq 0 -and (Get-ObjState $script:H.path) -ceq $script:H.before -and $storeNames.Count -eq 2 -and @(Get-StoreTemps $storeD | Where-Object { $_.FullName -ne $script:H.path }).Count -eq 0) "[REAL] DS: $($pl.name): the next run ($(if ($deleted) { 'recovery' } else { 'fresh' })) completes and leaves the unknown object exactly as it was; no temporary file of its own remains [$(Short $err)]"
        }
        $victimLinks = [CuTestNative]::Links($victimFile)

        # A legacy fixed-name entry (old .pending path) and an unrelated temporary file in the store.
        $dl = New-Install; $storeL = New-Store
        $legacy = (Get-RecordPath $dl $storeL) + '.pending'; [IO.File]::WriteAllText($legacy, 'legacy pending file')
        $foreignTmp = (Get-RecordPath $dl $storeL) + '.0123456789abcdef0123456789abcdef.tmp'; [IO.File]::WriteAllText($foreignTmp, 'someone else''s temporary file')
        $legacyBefore = Get-ObjState $legacy; $foreignBefore = Get-ObjState $foreignTmp
        $lr = Invoke-Uninstall $dl $storeL
        $rec = Get-RecordPath $dl $storeL
        Assert-True ($lr.status -ceq 'Completed' -and (Get-ObjState $legacy) -ceq $legacyBefore -and (Get-ObjState $foreignTmp) -ceq $foreignBefore) '[REAL] DS: pre-existing unknown files in the store (old fixed .pending name, another temporary file) are neither truncated nor replaced nor deleted'
        Assert-True (@(Get-ChildItem -LiteralPath $storeL -Force).Count -eq 3 -and [CuTestNative]::Links($rec) -eq 1 -and (Get-Record $dl $storeL).current_sequence -eq 2 * $dl.n -and (Get-Record $dl $storeL).next_sequence -eq -1) '[REAL] DS: normal persistence leaves exactly one single-link record (final sequence, nothing staged) and no temporary file of its own'

        # Interrupted between the temporary write and its commit: the orphan stays untouched.
        $dc = New-Install; $storeC = New-Store
        $c = Invoke-Child $dc $storeC -ExitAt "store.temp_written|$(Get-Seq 1 'pending')|*"
        $orphans = @(Get-StoreTemps $storeC)
        $orphanBefore = if ($orphans.Count -eq 1) { Get-ObjState $orphans[0].FullName } else { '' }
        $recC = Get-Record $dc $storeC
        Assert-True ($c.ExitCode -eq 77 -and $orphans.Count -eq 1 -and $recC.current_sequence -eq (Get-Seq 0 'done') -and $recC.next_sequence -eq -1 -and @(Get-Present $dc).Count -eq $dc.n - 1) "[REAL] DS: an exit after the temporary write and before its commit leaves the trusted record unchanged (current $($recC.current_sequence), nothing staged) and one orphan temporary file"
        $cr = $null; $err = ''
        try { $cr = Invoke-Uninstall $dc $storeC } catch { $err = Get-Chain $_ }
        Assert-True ($cr -and $cr.status -ceq 'Completed' -and $cr.mode -ceq 'Recovery' -and @(Get-Present $dc).Count -eq 0 -and $orphans.Count -eq 1 -and (Test-Path -LiteralPath $orphans[0].FullName) -and (Get-ObjState $orphans[0].FullName) -ceq $orphanBefore -and @(Get-StoreTemps $storeC).Count -eq 1) "[REAL] DS: recovery completes with fresh temporary names; the orphan of the interrupted write (ownership no longer provable) is left untouched [$(Short $err)]"

        # Store boundary: the store directory and its parent cannot be renamed during the transaction.
        $db = New-Install; $storeB = Join-Path (New-Dir 'sp') 'store'; $null = New-Item -ItemType Directory -Path $storeB
        $script:H = @{ done = $false; point = "delete.before_disposition|*|$($db.order[2])"; store = $storeB; res = $null }
        Set-TxHook { param($p) if (-not $script:H.done -and $p -like $script:H.point) { $script:H.done = $true; $s = $script:H.store; $sp = Split-Path -Parent $s
            $script:H.res = [ordered]@{ rename_store = [CuTestNative]::Move($s, $s + '-moved'); rename_store_parent = [CuTestNative]::Move($sp, $sp + '-moved') } } }
        $br = $null; $err = ''
        try { $br = Invoke-Uninstall $db $storeB } catch { $err = Get-Chain $_ } finally { Clear-TxHook }
        $storeText = if ($script:H.res) { ($script:H.res.GetEnumerator() | ForEach-Object { "$($_.Key)=win32 $($_.Value)" }) -join ' ' } else { 'not reached' }
        Write-Host "COMPOSITION_UNINSTALL_STORE $storeText"
        Assert-True ($br -and $br.status -ceq 'Completed' -and $script:H.res -and @($script:H.res.Values | Where-Object { $_ -eq 0 }).Count -eq 0 -and (Test-Path -LiteralPath (Get-RecordPath $db $storeB))) "[REAL] DS: the pinned store directory and its parent cannot be renamed while the transaction writes to it; the record stays inside the verified store [$storeText] [$(Short $err)]"

        # LH: the ownership ledger handle is released deterministically when its verification fails.
        $lh = New-Install; $storeLh = New-Store
        $ledgerPath = Join-Path $lh.root 'router-install-ownership.json'; $alias = Join-Path $lh.root 'ledger-alias.json'
        $script:H = @{ done = $false; ledger = $ledgerPath; alias = $alias; err = $null }
        Set-TxHook { param($p) if (-not $script:H.done -and $p -like 'acquire.ledger_opened|*') { $script:H.done = $true; $script:H.err = [CuTestNative]::HardLink($script:H.alias, $script:H.ledger) } }
        try { Assert-Refused { Invoke-Uninstall $lh $storeLh } '[REAL] LH: a hard link to the ownership ledger created right after its exclusive open fails the ledger verification' 'hard link' } finally { Clear-TxHook }
        $probe = [CuTestNative]::Probe($ledgerPath, 0x80000000u, 0, $false)   # exclusive open: fails (32) while any handle survives
        Assert-True ($script:H.err -eq 0 -and $probe -eq 0 -and (Get-HeldCount $lh) -eq 0 -and [CuTestNative]::Probe($lh.root, 0x10000u, 7, $true) -eq 0 -and [CuTestNative]::Probe($storeLh, 0x10000u, 7, $true) -eq 0) "[REAL] LH: immediately after that failure the ledger can be opened exclusively (no surviving handle, no GC involved), and no file, directory or store pin is held (exclusive probe win32 $probe)"
        [IO.File]::Delete($alias)
        Set-TxHook { param($p) if ($p -like 'acquire.ledger_opened|*') { throw 'test: ledger verification fails' } }
        try { Assert-Refused { Invoke-Uninstall $lh $storeLh } '[UNIT] LH: a failure injected between the ledger open and its registration refuses the transaction (fault injection)' 'ledger verification fails' } finally { Clear-TxHook }
        $probe = [CuTestNative]::Probe($ledgerPath, 0x80000000u, 0, $false)
        Assert-True ($probe -eq 0 -and (Get-HeldCount $lh) -eq 0 -and @(Get-Present $lh).Count -eq $lh.n -and @(Get-ChildItem -LiteralPath $storeLh -Force).Count -eq 0) "[REAL] LH: after the injected failure the ledger is not held (exclusive probe win32 $probe), nothing was deleted and nothing was written"
        $c = Invoke-Child $lh $storeLh -ExitAt "delete.before_disposition|*|$($lh.order[1])"
        Set-TxHook { param($p) if ($p -like 'acquire.ledger_opened|*') { throw 'test: recovery ledger verification fails' } }
        try { Assert-Refused { Invoke-Uninstall $lh $storeLh } '[UNIT] LH: the same failure during a recovery acquisition refuses the transaction (fault injection)' 'recovery ledger verification fails' } finally { Clear-TxHook }
        $probe = [CuTestNative]::Probe($ledgerPath, 0x80000000u, 0, $false)
        Assert-True ($c.ExitCode -eq 77 -and $probe -eq 0 -and (Get-HeldCount $lh) -eq 0 -and [CuTestNative]::Probe($storeLh, 0x10000u, 7, $true) -eq 0) "[REAL] LH: after the recovery failure no ledger, file or store handle survives (exclusive probe win32 $probe)"
        $lr2 = Invoke-Uninstall $lh $storeLh
        Assert-True ($lr2.status -ceq 'Completed' -and $lr2.mode -ceq 'Recovery' -and @(Get-Present $lh).Count -eq 0) '[REAL] LH: the next trusted run recovers and completes'
        Assert-True ($victimLinks -eq 2) "[REAL] DS: the unrelated hard-linked file still has exactly its two names (links $victimLinks); nothing was unlinked from it"
    }

    # ===================== V-Z: repeat, races, ShouldProcess, abnormal exit =====================
    if (Test-Case 'V-Z') {
        # V: repeat after completion.
        $v = New-Install; $storeV = New-Store
        $null = Invoke-Uninstall $v $storeV
        $again = Invoke-Uninstall $v $storeV
        Assert-True ($again.status -ceq 'Completed' -and $again.mode -ceq 'Recovery' -and @($again.deleted_files).Count -eq 0) '[REAL] V: repeating a completed uninstall is a verified no-op'
        $re = Join-Path $v.root $v.nonHost[0]; [IO.File]::Copy((Join-Path $composition $v.nonHost[0]), $re, $false)
        Assert-Refused { Invoke-Uninstall $v $storeV } '[REAL] V: after completion a reappeared owned path is refused and preserved' 'uninstall_reappeared'
        Assert-True (Test-Path -LiteralPath $re) '[REAL] V: the reappeared file was not deleted'
        # W/X: concurrent uninstall, recovery and install at deterministic points.
        $w = New-Install; $storeW = New-Store
        $script:H = @{ t = $w; store = $storeW; point = $w.order[3]; anchorDone = $false }
        Set-TxHook {
            param($p)
            $t = $script:H.t
            if ($p -like "delete.before_disposition|*|$($script:H.point)") {
                $c1 = Invoke-Child $t $script:H.store
                Assert-True ($c1.ExitCode -eq 9 -and $c1.Text -match 'uninstall_(progress_in_use|identity_unverified|owned_file_in_use)') "[REAL] W: a second uninstall (same trusted store) racing the active transaction is refused [$(Short $c1.Text)]"
                $c2 = Invoke-Child $t (New-Store)
                Assert-True ($c2.ExitCode -eq 9) "[REAL] W: a second uninstall with another store is refused [$(Short $c2.Text)]"
                Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot $t.root -ExpectedPackageSha256 $digest } '[REAL] X: install into the root under uninstall is refused' 'already exists'
            }
            elseif ($p -like 'delete.before_disposition|*|router-host/Router.Host.dll') {
                Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot $t.root -ExpectedPackageSha256 $digest } '[REAL] X: install is refused just before the anchor release' 'already exists'
                $c3 = Invoke-Child $t $script:H.store
                Assert-True ($c3.ExitCode -eq 9) "[REAL] X: a recovery attempt racing the final anchor step is refused [$(Short $c3.Text)]"
            }
        }
        try { $wr = Invoke-Uninstall $w $storeW } finally { Clear-TxHook }
        Assert-True ($wr.status -ceq 'Completed' -and @(Get-Present $w).Count -eq 0) '[REAL] W: the original transaction completed after every racer was refused'
        Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot $w.root -ExpectedPackageSha256 $digest } '[REAL] X: install after the anchor release is refused (root retained, never adopted)' 'already exists'
        # Recovery vs install / uninstall (the recovery transaction is paused in a child).
        $x = New-Install; $storeX = New-Store
        $c = Invoke-Child $x $storeX -ExitAt "delete.before_disposition|*|$($x.order[2])"
        $paused = Start-ChildUninstall $x $storeX -PauseAt "delete.before_disposition|*|$($x.hostOther[0])"
        Assert-True ($c.ExitCode -eq 77 -and $paused.Paused) '[REAL] X: a recovery transaction is paused at a deterministic point in another process'
        Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot $x.root -ExpectedPackageSha256 $digest } '[REAL] X: install racing the recovery is refused' 'already exists'
        Assert-Refused { Invoke-Uninstall $x $storeX } '[REAL] X: a second recovery racing the first is refused' 'uninstall_(progress_in_use|identity_unverified|owned_file_in_use)'
        Assert-NoStarts $x 'X during recovery'
        $paused = Complete-Child $paused
        Assert-True ($paused.ExitCode -eq 0 -and $paused.Text -match '"status":"Completed"' -and @(Get-Present $x).Count -eq 0) "[REAL] X: the paused recovery then completed [$(Short $paused.Text)]"
        # PR7 commit race: the target appears after PR7's existence check and before the atomic move.
        $raceRoot = Join-Path (New-Dir 'i') 'install'
        $own = Get-Module router-install-ownership
        $script:H = @{ root = $raceRoot }
        & $own {
            param($h)
            $script:Pr7RaceRoot = $h.root
            $script:Pr7RealPlan = ${function:Get-RouterOwnedRemovalPlanCore}
            # Deterministic race point only: the real PR7 plan still runs; the target directory is
            # created between PR7's existence check and its atomic commit.
            function script:Get-RouterOwnedRemovalPlanCore {
                [CmdletBinding()] param([string]$PackageRoot, [string]$InstallRoot, [string]$ExpectedPackageSha256, [guid]$ExpectedInstallationId,
                    [string]$RecordedInstallRoot = '', [string]$OwnershipJson = '', [string[]]$MissingOwnedPaths = @())
                if ($RecordedInstallRoot -and $script:Pr7RaceRoot) { $null = New-Item -ItemType Directory -Path $script:Pr7RaceRoot; $script:Pr7RaceRoot = '' }
                & $script:Pr7RealPlan @PSBoundParameters
            }
        } $script:H
        try { Assert-Refused { Install-RouterOwnedPackage -PackageRoot $composition -InstallRoot $raceRoot -ExpectedPackageSha256 $digest } '[REAL] X: PR7 commit refused when the target appears after its existence check (atomic move, no adoption)' '' }
        finally { & $own { Set-Item function:script:Get-RouterOwnedRemovalPlanCore $script:Pr7RealPlan } }
        Assert-True ((Test-Path -LiteralPath $raceRoot -PathType Container) -and @(Get-ChildItem -LiteralPath $raceRoot -Force).Count -eq 0) '[REAL] X: the racing target is untouched (nothing merged into it)'
        # Y: DryRun / WhatIf / ShouldProcess declined.
        $y = New-Install; $storeY = New-Store
        Assert-CuEnvironment
        $dry = Uninstall-RouterOwnedPackage -PackageRoot $composition -InstallRoot $y.root -ExpectedPackageSha256 $digest -ExpectedInstallationId $y.id -TrustedDigestStore $storeY
        Assert-CuEnvironment
        $wi = Uninstall-RouterOwnedPackage -PackageRoot $composition -InstallRoot $y.root -ExpectedPackageSha256 $digest -ExpectedInstallationId $y.id -TrustedDigestStore $storeY -Execute -LifecycleGuard $guard -WhatIf
        Assert-True ($dry.status -ceq 'DryRun' -and $dry.mode -ceq 'Fresh' -and @($dry.plan.delete_files).Count -eq $y.n -and $wi.status -ceq 'DryRun') '[REAL] Y: DryRun and -WhatIf return the plan only'
        $dc = Invoke-Child $y $storeY -Decline
        Assert-True ($dc.ExitCode -eq 0 -and $dc.Text -match '"status":"Declined"') "[REAL] Y: a declined ShouldProcess returns Declined [$(Short $dc.Text)]"
        Assert-True (@(Get-Present $y).Count -eq $y.n -and -not (Test-Path -LiteralPath (Get-ReceiptPath $y)) -and @(Get-ChildItem -LiteralPath $storeY -Force).Count -eq 0 -and (Get-HeldCount $y) -eq 0) '[REAL] Y: DryRun, WhatIf and Declined deleted nothing and wrote no receipt or trusted record'
        Assert-Refused { Invoke-Uninstall $y $storeY @{ LifecycleGuard = ([pscustomobject]@{ State = 'Stopped' }) } } '[REAL] Y: a status object is not a transaction guard' 'composition_uninstall_transaction_guard_required'
        $leaseOnly = [CodexManager.Installation.WindowsStoppedLeaseGuard]::new([Func[string, string, string, guid, CodexManager.Installation.StoppedLeaseIdentity]]$verify, $composition, $digest)
        Assert-CuEnvironment
        $lease = $leaseOnly.AcquireStopped($y.root, $y.id)
        try {
            Assert-True ($lease.State -ceq 'Held' -and -not ($lease -is [CodexManager.Installation.IRouterUninstallTransactionGuard])) '[REAL] the unchanged stopped lease is still granted for a complete installation'
        } finally { $lease.Dispose() }
        Assert-Refused { Invoke-Uninstall $y $storeY @{ TrustedDigestStore = '' } } '[REAL] a composition uninstall without a trusted digest store is refused' 'composition_uninstall_digest_store_required'
        $mid = Invoke-Child $y $storeY -ExitAt "delete.before_disposition|*|$($y.nonHost[1])"
        Assert-CuEnvironment
        $dryRec = Uninstall-RouterOwnedPackage -PackageRoot $composition -InstallRoot $y.root -ExpectedPackageSha256 $digest -ExpectedInstallationId $y.id -TrustedDigestStore $storeY
        Assert-True ($mid.ExitCode -eq 77 -and $dryRec.status -ceq 'DryRun' -and $dryRec.mode -ceq 'Recovery' -and @($dryRec.plan.delete_files).Count -eq $y.n) '[REAL] Y: a recovery DryRun authenticates the receipt and plans without writing'
        # Z: abnormal exit releases every resource; a Host started from the partial installation blocks recovery until stopped.
        Assert-True ((Get-HeldCount $y) -eq 0 -and [CuTestNative]::Probe($y.root, 0x10000u, 7, $true) -eq 0) '[REAL] Z: after the abnormal exit no file or directory handle survives (kernel release)'
        $hz = New-PrivateHome
        $sz = Start-InstalledHost $hz $y
        Assert-True ($sz.ExitCode -eq 0 -and [string]$sz.Result.state -ceq 'READY') '[REAL] Z: the exclusion ended with the process: a Host can run from the partial installation (documented boundary)'
        Assert-Refused { Invoke-Uninstall $y $storeY } '[REAL] Z: recovery is refused while that Host runs' 'uninstall_owned_file_in_use'
        Assert-True ((Stop-InstalledHost $hz).ExitCode -eq 0) '[REAL] Z: the Host stopped through PR10B'
        $zr = Invoke-Uninstall $y $storeY
        Assert-True ($zr.status -ceq 'Completed' -and @(Get-Present $y).Count -eq 0) '[REAL] Z: recovery then completed'
    }

    # ===================== extra cases =====================
    if (Test-Case 'extra') {
        $e = New-Install; $storeE = New-Store
        # Delete failure (read-only attribute on a test asset: FileDispositionInfo is refused).
        $roRel = $e.order[3]; $ro = Join-Path $e.root $roRel
        Set-ItemProperty -LiteralPath $ro -Name IsReadOnly -Value $true
        try { Assert-Refused { Invoke-Uninstall $e $storeE } '[REAL] a real delete failure (read-only file) breaks the transaction' 'uninstall_transaction_broken' }
        finally { Set-ItemProperty -LiteralPath $ro -Name IsReadOnly -Value $false }
        Assert-True ((Test-Path -LiteralPath $ro) -and @(Get-Present $e).Count -eq $e.n - 3 -and (Get-Record $e $storeE).current_sequence -eq (Get-Seq 3 'pending')) '[REAL] the failed entry stays pending and intact; nothing after it was deleted'
        $er = Invoke-Uninstall $e $storeE
        Assert-True ($er.status -ceq 'Completed') '[REAL] trusted recovery completes after the failure cause is removed'
        # Partial acquisition failure: another holder of one owned file.
        $pa = New-Install; $storePa = New-Store
        $holder = [CuTestNative]::Hold((Join-Path $pa.root $pa.nonHost[0]), 0x80000000u, 1)  # a non-Host file: BIND1 passes, the transaction opens it LAST (genuine partial acquisition)
        try {
            Assert-Refused { Invoke-Uninstall $pa $storePa } '[REAL] a competing open of one owned file refuses the whole transaction' 'uninstall_owned_file_in_use'
            Assert-True ((Get-HeldCount $pa) -eq 0 -and [CuTestNative]::Probe($pa.root, 0x10000u, 7, $true) -eq 0 -and @(Get-ChildItem -LiteralPath $storePa -Force).Count -eq 0) '[REAL] a partial acquisition released every handle it took (only the other holder remains)'
        } finally { $holder.Dispose() }
        # Early handle close (reflection fault injection) and directory/ancestor identity.
        $script:H = @{ t = $pa; point = $pa.order[2]; done = $false }
        Set-TxHook {
            param($p)
            if (-not $script:H.done -and $p -like "delete.before_disposition|*|$($script:H.point)") {
                $script:H.done = $true
                $t = $script:H.t
                $parent = Split-Path -Parent $t.root
                $script:H.ancestors = [ordered]@{
                    rename_install_root = [CuTestNative]::Move($t.root, $t.root + '-moved')
                    rename_parent = [CuTestNative]::Move($parent, $parent + '-moved')
                    rename_owned_dir = [CuTestNative]::Move((Join-Path $t.root 'source'), (Join-Path $t.root 'source-moved'))
                    rename_host_dir = [CuTestNative]::Move($t.hostRoot, $t.hostRoot + '-moved')
                }
            }
        }
        try { $pr = Invoke-Uninstall $pa $storePa } finally { Clear-TxHook }
        $ancestorText = ($script:H.ancestors.GetEnumerator() | ForEach-Object { "$($_.Key)=win32 $($_.Value)" }) -join ' '
        Write-Host "COMPOSITION_UNINSTALL_DIRECTORIES $ancestorText"
        Assert-True ($pr.status -ceq 'Completed' -and @($script:H.ancestors.Values | Where-Object { $_ -eq 0 }).Count -eq 0) "[REAL] the install root, its parent, owned and Host directories cannot be renamed during the transaction [$ancestorText]"
        $hc2 = New-Install; $storeHc = New-Store
        Assert-CuEnvironment
        $tx = $guard.BeginUninstall($hc2.root, $hc2.id, $digest, $storeHc)
        try {
            $entriesField = $txType.GetField('entries', [Reflection.BindingFlags]'NonPublic,Instance')
            $entry = $entriesField.GetValue($tx)[5]
            $entry.GetType().GetField('Handle').GetValue($entry).Dispose()
            Assert-Refused { $tx.Execute() } '[UNIT] a transaction handle closed early (reflection fault injection) breaks the transaction before any deletion' 'uninstall_transaction_broken.*handle closed'
            Assert-True ($tx.State -ceq 'Broken') '[UNIT] Broken is permanent'
            Assert-Refused { $tx.Execute() } '[UNIT] a Broken transaction refuses to run again' 'uninstall_transaction_not_active: Broken'
        } finally { $tx.Dispose() }
        Assert-True ((Get-HeldCount $hc2) -eq 0 -and $tx.State -ceq 'Disposed') '[REAL] Dispose of a Broken transaction released every handle'
        Assert-Refused { $tx.Execute() } '[UNIT] a disposed transaction refuses to run' 'uninstall_transaction_not_active: Disposed'
        $hcr = Invoke-Uninstall $hc2 $storeHc
        Assert-True ($hcr.status -ceq 'Completed' -and $hcr.mode -ceq 'Recovery') '[REAL] the broken transaction is recovered by a new trusted transaction'
        # The transaction is not a stopped lease and cannot be used as one.
        $q = New-Install; $storeQ = New-Store
        Assert-CuEnvironment
        $tx = $guard.BeginUninstall($q.root, $q.id, $digest, $storeQ)
        try {
            $snap = Join-Path (New-Dir 'q') 'owned.bin'; [IO.File]::WriteAllBytes($snap, [byte[]](1..64)); $snapSha = Get-Sha $snap
            $snapId = [CodexManager.Installation.WindowsOwnedFile]::Snapshot($snap, 64, $snapSha)
            Assert-Refused { [CodexManager.Installation.WindowsOwnedFile]::Delete($snap, 64, $snapSha, $snapId, $tx) } '[UNIT] the transaction cannot stand in for a stopped lease in the PR8 path API' ''
            Assert-True ((Test-Path -LiteralPath $snap) -and $tx.State -ceq 'Active' -and $tx.Mode -ceq 'Fresh' -and (Get-HeldCount $q) -eq $q.n) '[REAL] an Active transaction holds every owned file exclusively (and deleted nothing yet)'
        } finally { $tx.Dispose() }
        Assert-True ((Get-HeldCount $q) -eq 0 -and @(Get-Present $q).Count -eq $q.n -and @(Get-ChildItem -LiteralPath $storeQ -Force).Count -eq 0) '[REAL] Dispose before Execute deletes nothing and writes nothing'
        Assert-CuEnvironment
        Assert-Refused { $guard.BeginUninstall($q.root, [guid]::Empty, $digest, $storeQ) } '[UNIT] empty InstallationId refused' 'uninstall_(input_invalid|identity)'
        Assert-Refused { $txType::Inspect($q.root, $q.id, 'xyz', $storeQ) } '[UNIT] malformed package digest refused' 'uninstall_input_invalid'
        Assert-CuEnvironment
        Assert-Refused { $guard.BeginUninstall($q.root, $q.id, $digest, (Join-Path $temp 'no-such-store')) } '[UNIT] a missing digest store is refused' 'uninstall_input_invalid'
        # Package and executor inside the uninstall tree.
        $inside = Join-Path $q.root 'pkg-copy'
        Copy-Item -LiteralPath $composition -Destination $inside -Recurse
        Assert-CuEnvironment
        Assert-Refused { Uninstall-RouterOwnedPackage -PackageRoot $inside -InstallRoot $q.root -ExpectedPackageSha256 $digest -ExpectedInstallationId $q.id -TrustedDigestStore $storeQ -Execute -LifecycleGuard $guard -Confirm:$false } '[REAL] a package inside the uninstall tree is refused' 'outside the uninstall tree|overlap|inside_untrusted'
        $execCopy = Join-Path $q.root 'executor'
        Copy-Item -LiteralPath $scripts -Destination $execCopy -Recurse
        $ce = Complete-Child (Start-ChildUninstall $q $storeQ -ScriptsRoot $execCopy)
        Assert-True ($ce.ExitCode -eq 9 -and $ce.Text -match 'outside the uninstall tree|verifier_inside_untrusted_tree') "[REAL] an executor inside the uninstall tree is refused [$(Short $ce.Text)]"
        Assert-True (@(Get-Present $q).Count -eq $q.n) '[REAL] nothing was deleted by the refused package/executor placements'
        # Old PR8 standalone (PR6) package: unchanged path; the digest store is refused for it.
        $pr6Install = Join-Path (New-Dir 'i') 'install'
        $pr6Receipt = Install-RouterOwnedPackage -PackageRoot $pr6Root -InstallRoot $pr6Install -ExpectedPackageSha256 $pr6Manifest.package_sha256
        Assert-CuEnvironment
        $pr6Dry = Uninstall-RouterOwnedPackage -PackageRoot $pr6Root -InstallRoot $pr6Install -ExpectedPackageSha256 $pr6Manifest.package_sha256 -ExpectedInstallationId $pr6Receipt.installation_id
        Assert-True ($pr6Dry.status -ceq 'DryRun' -and -not ($pr6Dry.PSObject.Properties.Name -contains 'mode')) '[REAL] the PR6 (standalone PR8) package keeps its unchanged dry-run path'
        Assert-CuEnvironment
        Assert-Refused { Uninstall-RouterOwnedPackage -PackageRoot $pr6Root -InstallRoot $pr6Install -ExpectedPackageSha256 $pr6Manifest.package_sha256 -ExpectedInstallationId $pr6Receipt.installation_id -TrustedDigestStore $storeQ } '[REAL] the trusted digest store is refused for a PR6 package' 'applies only to a composition'
        Assert-CuEnvironment
        Assert-Refused { Uninstall-RouterOwnedPackage -PackageRoot $pr6Root -InstallRoot $pr6Install -ExpectedPackageSha256 $pr6Manifest.package_sha256 -ExpectedInstallationId $pr6Receipt.installation_id -Execute -Confirm:$false -LifecycleGuard $guard } '[REAL] PR6 execution with the real guard still requires a stopped lease (BIND1 refuses a non-composition)' 'stopped_lease_refused'
    }

    # --- environment ------------------------------------------------------------------------
    $installedDefaults = Get-Content -LiteralPath (Join-Path $composition 'router-host/config/router.defaults.json') -Raw | ConvertFrom-Json
    Assert-True ($installedDefaults.mode -ceq 'direct' -and $installedDefaults.local_router.enabled -eq $false) '[REAL] R: composed Host defaults remain Direct Mode / Router disabled'
    $unchanged = Test-CuUserUnchanged $userBefore (Get-CuUserStamp $userDirectory)
    $checkedUser = $true
    Assert-True $unchanged '[REAL] the real user Codex configuration and runtime were not touched'
    foreach ($p in $spawned) { $p.Resume(); $null = $p.WaitExit(90000) }
    Assert-True (@(Get-TestHostProcesses).Count -eq $hostsBefore) '[REAL] every Host this run started has exited (graceful Stop or refused start); none was killed'

    $timer.Stop()
    $feasibility = ($script:Groups.GetEnumerator() | ForEach-Object { "$($_.Key)=$(if ($_.Value[1] -eq 0 -and $_.Value[0] -gt 0) { 'PASS' } else { 'FAIL' })($($_.Value[0])/$($_.Value[0] + $_.Value[1]))" }) -join ' '
    Write-Host "COMPOSITION_UNINSTALL_FEASIBILITY $feasibility"
    Write-Host 'COMPOSITION_UNINSTALL_CLAIMS order=non_host,host,ownership_ledger,router_host_dll exclusion=exclusive_handles_until_anchor_deleted exclusion_after_anchor=not_claimed full_recreation_after_anchor=detected_not_prevented stop_proof=false stopped_lease_changed=false receipt_schema=pr8_v1 digest_store=external_write_through_readback kills=0 acl_changes=0 threat_model=same-user D5=not-claimed real_user_uninstall=not_performed'
    Write-Host "COMPOSITION_UNINSTALL_SUMMARY PASS=$passes FAIL=$($failures.Count) real_cases=$($script:Real) unit_cases=$($script:Unit) WindowsNative=True real_host_publishes=1 real_host_starts=$($script:HostStarts) self_exiting_test_processes=$($script:ChildExits) publish_seconds=$([int]$publishTimer.Elapsed.TotalSeconds) elapsed_seconds=$([int]$timer.Elapsed.TotalSeconds) mocks=0"
    if ($failures.Count) { exit 1 }
    Write-Host 'Router composition uninstall validation PASSED'
}
finally {
    try {
        Clear-TxHook
        foreach ($c in $children) { try { $null = $c.Go.Set() } catch { } }
        foreach ($c in $children) { try { $null = $c.Process.WaitForExit(120000) } catch { } }
        foreach ($p in $spawned) { try { $p.Resume() } catch { } }
        foreach ($h in $startedHomes) {
            if (Test-Path -LiteralPath (Get-OwnerPath $h)) {
                try { $null = Stop-InstalledHost $h } catch { Write-Host "cleanup stop failed for a test home: $($_.Exception.Message)" }
            }
        }
        foreach ($p in $spawned) { try { $null = $p.WaitExit(60000) } catch { } }
    } finally {
        $env:CODEX_HOME = $savedCodexHome
        [Environment]::SetEnvironmentVariable('CODEX_LOCAL_ROUTER_TOKEN', $savedToken, 'Process')
        if (-not $checkedUser -and -not (Test-CuUserUnchanged $userBefore (Get-CuUserStamp $userDirectory))) {
            throw 'CU_USER_GUARD changed during exceptional exit'
        }
    }
    $survivors = @(Get-TestHostProcesses)
    $liveChildren = @($children | Where-Object { -not $_.Process.HasExited })
    if ($survivors.Count -or $liveChildren.Count) { Write-Host "COMPOSITION_UNINSTALL_CLEANUP host_processes_still_running=$($survivors.Count) test_processes_still_running=$($liveChildren.Count) (never killed; sandbox kept)" }
    elseif (Test-Path -LiteralPath $temp) {
        foreach ($f in @(Get-ChildItem -LiteralPath $temp -Recurse -File -Force | Where-Object IsReadOnly)) { $f.IsReadOnly = $false }
        foreach ($j in @(Get-ChildItem -LiteralPath $temp -Recurse -Directory -Force | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint })) { [IO.Directory]::Delete($j.FullName) }
        Remove-Item -LiteralPath $temp -Recurse -Force
    }
}
