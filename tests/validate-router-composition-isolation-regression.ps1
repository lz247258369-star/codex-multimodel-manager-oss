# Synthetic composition isolation regression. No Host, install or uninstall.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'composition-uninstall-isolation.ps1')
$passed = 0
function Confirm-Case([bool]$Ok, [string]$Label) {
    if (-not $Ok) { throw "FAIL $Label" }
    $script:passed++
    Write-Host "PASS $Label"
}
function Confirm-Refusal([string]$Path, [string]$Label) {
    $blocked = $false
    try { Invoke-CuWithHome $root @($approved) $Path { throw 'unexpected launch' } }
    catch { if ($_.Exception.Message -notlike 'CU isolation:*') { throw }; $blocked = $true }
    Confirm-Case $blocked $Label
}
function Confirm-Change($Before, [string]$Flag) {
    $result = @(Test-CuUserUnchanged $Before (Get-CuUserStamp $approved) 6>&1)
    Confirm-Case ($result[-1] -eq $false -and "$($result[0])" -match "$Flag=True") $Flag
}

Assert-CuDirectory ([IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()))
$root = [IO.Directory]::CreateTempSubdirectory('cu-guard-').FullName
$saved = $env:CODEX_HOME
try {
    $approved = [IO.Directory]::CreateDirectory((Join-Path $root 'private home')).FullName
    $env:CODEX_HOME = $null
    Confirm-Refusal $env:CODEX_HOME 'missing CODEX_HOME'
    $env:CODEX_HOME = ''
    Confirm-Refusal $env:CODEX_HOME 'empty CODEX_HOME'
    Confirm-Refusal (Join-Path $root 'other') 'unapproved home'
    Confirm-Refusal (Join-Path $approved '../other') 'traversal'
    $env:CODEX_HOME = $root
    $failed = $false
    try {
        Invoke-CuWithHome $root @($approved) $approved {
            $psi = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            $psi.UseShellExecute = $false
            $psi.RedirectStandardInput = $true
            foreach ($arg in '-NoProfile','-NonInteractive','-Command','if ($env:CODEX_HOME -cne $env:CU_EXPECTED) { exit 4 }; exit 77') {
                $psi.ArgumentList.Add($arg)
            }
            $psi.Environment['CU_EXPECTED'] = Join-Path $root 'private home'
            $child = [Diagnostics.Process]::Start($psi)
            try {
                $child.StandardInput.Close()
                Confirm-Case ($child.WaitForExit(30000) -and $child.ExitCode -eq 77) 'isolated child inherited home and exited 77'
            } finally { $child.Dispose() }
            throw 'synthetic exception'
        }
    } catch { if ($_.Exception.Message -ne 'synthetic exception') { throw }; $failed = $true }
    Confirm-Case ($failed -and $env:CODEX_HOME -ceq $root) 'restored after exception'
    $config = Join-Path $approved 'config.toml'
    $empty = Get-CuUserStamp $approved
    Confirm-Case (Test-CuUserUnchanged $empty (Get-CuUserStamp $approved)) 'stable absent'
    [IO.File]::WriteAllText($config, '# synthetic')
    Confirm-Change $empty 'existence_changed'
    $stamp = Get-CuUserStamp $approved
    Confirm-Case (Test-CuUserUnchanged $stamp (Get-CuUserStamp $approved)) 'stable present'
    [IO.File]::AppendAllText($config, '!')
    [IO.File]::SetLastWriteTimeUtc($config, [datetime]::new($stamp.Ticks, [DateTimeKind]::Utc))
    Confirm-Change $stamp 'length_changed'
    $stamp = Get-CuUserStamp $approved
    [IO.File]::SetLastWriteTimeUtc($config, [datetime]::UtcNow.AddHours(-2))
    Confirm-Change $stamp 'timestamp_changed'
    $stamp = Get-CuUserStamp $approved
    if ($IsWindows) {
        [IO.File]::Move($config, (Join-Path $approved 'old.toml'))
        [IO.File]::WriteAllText($config, '# synthetic!')
        [IO.File]::SetLastWriteTimeUtc($config, [datetime]::new($stamp.Ticks, [DateTimeKind]::Utc))
        Confirm-Change $stamp 'identity_changed'
    }
    $stamp = Get-CuUserStamp $approved
    $runtime = [IO.Directory]::CreateDirectory((Join-Path $approved 'multimodel-manager/local-router/runtime'))
    [IO.File]::WriteAllText((Join-Path $runtime.FullName 'router.pid.json'), '{}')
    Confirm-Change $stamp 'runtime_changed'
    if ((Resolve-Path -LiteralPath $approved).ProviderPath -cne (Join-Path $root 'private home')) { throw 'unsafe cleanup' }
    Remove-Item -LiteralPath $approved -Recurse -Force
    Confirm-Refusal $approved 'approved directory disappeared'
    Write-Host "CU_ISOLATION_REGRESSION PASS=$passed FAIL=0"
} finally {
    $env:CODEX_HOME = $saved
    if ((Resolve-Path -LiteralPath $root).ProviderPath -eq $root -and
        (Split-Path $root -Leaf) -like 'cu-guard-*') {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
