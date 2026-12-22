# Metadata only. Zero desired access, share read/write/delete. Never open a content stream.
if ($IsWindows -and -not ('CuFileIdentity' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class CuFileIdentity {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr sa,
                                             uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll")]
    static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int kind,
                                                    [Out] byte[] data, uint size);
    public static string Query(string path) {
        using (var h = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
            var id = new byte[24]; // FileIdInfo: volume serial and FILE_ID_128
            if (h.IsInvalid || !GetFileInformationByHandleEx(h, 18, id, 24)) return null;
            return Convert.ToHexString(id);
        }
    }
}
"@
}

function Get-CuUserStamp([string]$Directory) {
    $config = Join-Path $Directory 'config.toml'
    $runtime = Join-Path $Directory 'multimodel-manager/local-router/runtime/router.pid.json'
    $item = if (Test-Path -LiteralPath $config -PathType Leaf -ErrorAction Stop) {
        Get-Item -LiteralPath $config -Force -ErrorAction Stop
    }
    [pscustomobject]@{
        Exists = $null -ne $item
        Length = if ($item) { $item.Length }
        Ticks = if ($item) { $item.LastWriteTimeUtc.Ticks }
        Identity = if ($item -and $IsWindows) { [CuFileIdentity]::Query($config) }
        Runtime = Test-Path -LiteralPath $runtime -ErrorAction Stop
    }
}

function Test-CuUserUnchanged($Before, $After) {
    $existsChanged = $Before.Exists -ne $After.Exists
    $lengthChanged = $Before.Length -ne $After.Length
    $timeChanged = $Before.Ticks -ne $After.Ticks
    $runtimeChanged = $Before.Runtime -ne $After.Runtime
    $known = $Before.Identity -and $After.Identity
    $identityChanged = $known -and $Before.Identity -cne $After.Identity
    $identityFlag = if ($known) { $identityChanged } else { 'UNKNOWN' }
    Write-Host "CU_USER_GUARD config_exists=$($Before.Exists)->$($After.Exists) existence_changed=$existsChanged length_changed=$lengthChanged timestamp_changed=$timeChanged identity_changed=$identityFlag runtime_exists=$($Before.Runtime)->$($After.Runtime) runtime_changed=$runtimeChanged"
    return -not ($existsChanged -or $lengthChanged -or $timeChanged -or $identityChanged -or $runtimeChanged)
}

function Assert-CuDirectory([string]$Path) {
    if (-not [IO.Path]::IsPathFullyQualified($Path) -or $Path -cne [IO.Path]::GetFullPath($Path)) {
        throw 'CU isolation: absolute canonical directory required'
    }
    $default = [IO.Path]::GetFullPath((Join-Path $HOME '.codex'))
    for ($dir = [IO.DirectoryInfo]::new($Path); $dir; $dir = $dir.Parent) {
        if (-not $dir.Exists -or $dir.FullName -eq $default -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'CU isolation: missing, default or redirected directory'
        }
    }
}

function Assert-CuHome([string]$Root, [string[]]$Approved, [string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or $Approved -cnotcontains $Path -or
        -not $Path.StartsWith(($Root + [IO.Path]::DirectorySeparatorChar), [StringComparison]::Ordinal)) {
        throw 'CU isolation: unapproved CODEX_HOME'
    }
    Assert-CuDirectory $Root
    Assert-CuDirectory $Path
}

function Invoke-CuWithHome([string]$Root, [string[]]$Approved, [string]$Path, [scriptblock]$Action) {
    Assert-CuHome $Root $Approved $Path
    $previous = $env:CODEX_HOME
    try {
        $env:CODEX_HOME = $Path
        Assert-CuHome $Root @($Path) $env:CODEX_HOME
        & $Action
    } finally {
        $env:CODEX_HOME = $previous
    }
}
