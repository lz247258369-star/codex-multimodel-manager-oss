# Independent completion checks for the PR8 and PR9 validators only.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-ValidatorCases([string]$Kind, [bool]$Windows) {
    # The complete, case-sensitive assertion text is its wire identity. The IDs
    # name reviewed rows for diagnostics. Do not learn either from a child run.
    if ($Kind -ceq 'safe-uninstall') {
        $prefix = 'SU'; $total = 56; $native = 21,22,23
    } elseif ($Kind -ceq 'host-release') {
        $prefix = 'HR'; $total = 43; $native = 36,41,42,43
    } else { throw 'validator_kind' }
    $lines = [IO.File]::ReadAllLines((Join-Path $PSScriptRoot "$Kind.tsv"))
    if ($lines.Count -ne ($total + 1) -or !$lines[0].Equals("id`tplatform`tassertion")) { throw 'case_manifest' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    for ($i = 1; $i -le $total; $i++) {
        $fields = $lines[$i].Split("`t")
        $platform = if ($i -in $native) { 'windows' } else { 'all' }
        if ($fields.Count -ne 3 -or !$fields[0].Equals(('{0}{1:00}' -f $prefix,$i)) -or
            !$fields[1].Equals($platform) -or [string]::IsNullOrWhiteSpace($fields[2]) -or
            !$seen.Add($fields[2])) { throw 'case_binding' }
        if ($Windows -or $platform -eq 'all') {
            [pscustomobject]@{ Id=$fields[0]; Assertion=$fields[2] }
        }
    }
}

function Read-RequiredLine($Queue, [string]$Expected, [string]$Reason) {
    if (!$Queue.Count -or !$Queue.Dequeue().Equals($Expected)) { throw $Reason }
}

function Read-RootMoveEvidence($Queue) {
    # Observe the actual swap, separately from the three deterministic controls.
    # Only fixture-relative names are allowed. An open journal can prevent a
    # rename, or leave the original files split across two plain directories.
    $files = 'README.md,installer/setup.ps1,release-manifest.json,router-install-ownership.json,router-uninstall-progress.json,user.txt'
    Read-RequiredLine $Queue "ROOT_MOVE_STATE before root=original exists=True linked=False files=$files" 'root_before'
    Read-RequiredLine $Queue 'ROOT_MOVE_STATE before root=saved exists=False linked=False files=' 'root_before'
    $exception = $Queue.Count -and $Queue.Peek().StartsWith('ROOT_MOVE_EXCEPTION ', [StringComparison]::Ordinal)
    if ($exception) {
        if ($Queue.Dequeue() -cnotmatch '\AROOT_MOVE_EXCEPTION operation=(move|link) type=System\.(IO\.[A-Za-z]+|UnauthorizedAccess|ComponentModel\.Win32|Management\.Automation\.[A-Za-z]+)Exception hresult=(-[1-9][0-9]{0,9})\z' -or
            [long]$Matches[3] -lt [int]::MinValue) { throw 'root_exception' }
        $operation = $Matches[1]
        $typeName = "System.$($Matches[2])Exception"
        $type = $typeName -as [type]
        if (!$type -or !$type.FullName.Equals($typeName) -or $type.IsAbstract -or
            ![Exception].IsAssignableFrom($type)) { throw 'root_exception' }
    }
    $after = @{}
    $observed = [Collections.Generic.List[string]]::new()
    foreach ($role in 'original','saved') {
        if (!$Queue.Count -or $Queue.Dequeue() -cnotmatch "\AROOT_MOVE_STATE after root=$role exists=(True|False) linked=(True|False) files=([a-zA-Z0-9.,/-]*)\z") {
            throw 'root_after'
        }
        $exists = $Matches[1] -ceq 'True'; $linked = $Matches[2] -ceq 'True'; $names = $Matches[3]
        if (($linked -and (!$exists -or $role -eq 'saved')) -or ($names -and (!$exists -or $linked))) { throw 'root_state' }
        if ($names) {
            # Write-RootMoveState emits each plain directory in ordinal order.
            $items = $names.Split(',')
            [Array]::Sort($items, [StringComparer]::Ordinal)
            if (!$names.Equals(($items -join ','))) { throw 'root_files' }
            $observed.AddRange($items)
        }
        $after[$role] = @{ Exists=$exists; Linked=$linked; Files=$names }
    }
    $observed.Sort([StringComparer]::Ordinal)
    if (!$files.Equals(($observed -join ','))) { throw 'root_files' }
    $original = $after.original; $saved = $after.saved
    if ($original.Linked) {
        if ($exception -or !$saved.Exists -or !$saved.Files.Equals($files)) { throw 'root_state' }
        return 'complete'
    }
    if (!$exception) { throw 'root_exception_missing' }
    if ($operation -ceq 'move') {
        if (!$original.Exists) { throw 'root_state' }
        # A failed Move-Item can leave either directory empty. The fixture
        # guarantees one copy of each file, not a particular partition.
        if ($saved.Exists) { return 'partial' }
        if (!$original.Files.Equals($files)) { throw 'root_distribution' }
        return 'refused'
    }
    # 'link' is assigned only AFTER Move-Item returns successfully. All six
    # files must already be in saved. A plain empty remnant of link creation
    # is classified by the validator as partial, an absent root as complete.
    if (!$saved.Exists -or $original.Files.Length -or !$saved.Files.Equals($files)) { throw 'root_distribution' }
    if ($original.Exists) { return 'partial' }
    return 'complete'
}

function Assert-ValidatorTranscript([string]$Kind, $ExitCode, $Stdout, $Stderr, [bool]$Windows) {
    if ($ExitCode -isnot [int]) { throw 'missing_exit' }
    if ($ExitCode -ne 0) { throw "child_exit_$ExitCode" }
    if ($Stderr -isnot [string] -or $Stderr.Length) { throw 'child_stderr' }
    if ($Stdout -isnot [string] -or !$Stdout.EndsWith("`n", [StringComparison]::Ordinal)) { throw 'incomplete_stream' }
    $lines = $Stdout.Replace("`r`n","`n").Split("`n")
    $queue = [Collections.Generic.Queue[string]]::new($lines)
    $cases = @(Get-ValidatorCases $Kind $Windows)
    foreach ($case in $cases) {
        switch ($case.Id) {
            'SU24' {
                if (!$Windows) {
                    Read-RequiredLine $queue 'UNRUN Windows file-symlink/hardlink/exclusive-handle semantics; Linux backend is FAKE' 'platform_notice'
                }
            }
            'SU48' { $move = Read-RootMoveEvidence $queue }
            'SU50' { Read-RequiredLine $queue "ROOT_MOVE_OUTCOME $move WindowsNative=$Windows" 'root_outcome' }
            'HR40' {
                if (!$queue.Count -or $queue.Dequeue() -cnotmatch '\ARouter Host release verified: ([1-9][0-9]{0,8}) files; installation_permitted=False\z') { throw 'cli_evidence' }
                $cliFiles = [int]$Matches[1]
            }
        }
        Read-RequiredLine $queue "PASS  $($case.Assertion)" "assertion_$($case.Id)"
    }
    if ($Kind -ceq 'safe-uninstall') {
        Read-RequiredLine $queue "Safe uninstall summary: PASS=$($cases.Count) FAIL=0 WindowsNative=$Windows" 'invalid_summary'
        Read-RequiredLine $queue 'Router safe uninstall validation PASSED cleanup=ok' 'missing_completion'
    } else {
        if ($Windows) {
            Read-RequiredLine $queue 'HOST_RELEASE_WINDOWS_SMOKE exit=0 stdout=[local-router] DISABLED: local_router.enabled=false; exiting safely. isolated_home_empty=True' 'windows_smoke'
        } else {
            Read-RequiredLine $queue 'UNRUN Windows apphost startup/junction/native file-symlink; Linux performed actual win-x64 cross-publish/integrity checks only' 'platform_notice'
        }
        # The independent CLI count includes the manifest itself.
        if (!$queue.Count -or $queue.Dequeue() -cnotmatch "\AHOST_RELEASE_SUMMARY PASS=$($cases.Count) FAIL=0 WindowsNative=$Windows elapsed_seconds=(0|[1-9][0-9]{0,8}) files=([1-9][0-9]{0,8})\z" -or
            [int]$Matches[2] -le 6 -or [int]$Matches[2] + 1 -ne $cliFiles) { throw 'invalid_summary' }
        Read-RequiredLine $queue 'Router Host release validation PASSED cleanup=ok' 'missing_completion'
    }
    # Only the empty field after the terminal newline may remain.
    if ($queue.Count -ne 1 -or $queue.Dequeue().Length) { throw 'trailing_output' }
    $lines | Where-Object { $_ -cmatch '^(ROOT_MOVE_|HOST_RELEASE_|Safe uninstall summary:|UNRUN |Router .* PASSED cleanup=ok)' }
}

function Invoke-ValidatorChild([string]$Root, [string]$Script, [int]$TimeoutMs) {
    if (!(Test-Path -LiteralPath $Script -PathType Leaf)) { throw 'validator_missing' }
    $info = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    $info.WorkingDirectory = $Root
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    foreach ($arg in '-NoLogo','-NoProfile','-NonInteractive','-OutputFormat','Text','-File',$Script,'-RepositoryRoot',$Root) {
        $info.ArgumentList.Add($arg)
    }
    $child = [Diagnostics.Process]::new()
    $child.StartInfo = $info
    $out = [IO.MemoryStream]::new(); $err = [IO.MemoryStream]::new()
    try {
        if (!$child.Start()) { throw 'child_start' }
        $child.StandardInput.Close()
        # Read bytes concurrently, including a BOM or whitespace on stderr.
        $stdout = $child.StandardOutput.BaseStream.CopyToAsync($out)
        $stderr = $child.StandardError.BaseStream.CopyToAsync($err)
        if (!$child.WaitForExit($TimeoutMs)) {
            if (!$child.HasExited) { $child.Kill($true); $null = $child.WaitForExit(10000) }
            throw 'child_timeout'
        }
        if (![Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout,$stderr), 30000)) { throw 'incomplete_stream' }
        # Replacement characters cannot match any permitted (ASCII) row.
        # A non-UTF8 native failure must still retain its exit code.
        $utf8 = [Text.Encoding]::UTF8
        [pscustomobject]@{
            Pid=$child.Id; ExitCode=$child.ExitCode
            StartUtc=$child.StartTime.ToUniversalTime(); EndUtc=$child.ExitTime.ToUniversalTime()
            Stdout=$utf8.GetString($out.ToArray()); Stderr=$utf8.GetString($err.ToArray())
        }
    } finally { $out.Dispose(); $err.Dispose(); $child.Dispose() }
}

function Write-ValidatorError([Management.Automation.ErrorRecord]$Record, [ValidateSet('validation','cleanup')]$Stage) {
    # Do not include exception messages, command lines or private fixture paths.
    $exception = $Record.Exception
    $native = 'unknown'
    for ($cause = $exception; $null -ne $cause; $cause = $cause.InnerException) {
        if ($cause -is [ComponentModel.Win32Exception]) { $native = $cause.NativeErrorCode; break }
    }
    $category = if ($Record.FullyQualifiedErrorId -like 'NewItemSymbolicLinkElevationRequired,*') { 'symlink_privilege' } else { 'exception' }
    $line = if ($null -ne $Record.InvocationInfo) { $Record.InvocationInfo.ScriptLineNumber } else { 0 }
    [Console]::Error.WriteLine("VALIDATOR_ERROR stage=$Stage category=$category type=$($exception.GetType().FullName) line=$line hresult=$($exception.HResult) win32=$native")
}

function Invoke-RouterValidator([ValidateSet('safe-uninstall','host-release')]$Kind, [string]$RepositoryRoot, [ref]$Capture) {
    $root = (Resolve-Path -LiteralPath $RepositoryRoot).Path
    $scriptPath = Join-Path $root "tests/validate-router-$Kind.ps1"
    $result = Invoke-ValidatorChild $root $scriptPath (30 * 60 * 1000)
    if ($Capture) { $Capture.Value = $result }
    try {
        Assert-ValidatorTranscript $Kind $result.ExitCode $result.Stdout $result.Stderr $IsWindows
    } catch {
        $reason = $_.Exception.Message
        # Relay only bounded diagnostic fields. Never echo arbitrary child streams.
        if ($result.Stderr -cmatch '\AVALIDATOR_ERROR stage=(validation|cleanup) category=(symlink_privilege|exception) type=[a-zA-Z0-9.]+ line=([0-9]+) hresult=-?[0-9]+ win32=(unknown|-?[0-9]+)\r?\n') {
            $reason += "_$($Matches[1])_$($Matches[2])_line_$($Matches[3])_win32_$($Matches[4])"
        } elseif ($result.ExitCode -ne 0) {
            $records = $result.Stdout.Replace("`r`n","`n").Split("`n")
            foreach ($case in Get-ValidatorCases $Kind $IsWindows) {
                if ($records -ccontains "FAIL  $($case.Assertion)") { $reason += "_assertion_$($case.Id)"; break }
            }
        }
        throw $reason
    }
}

# FIX02: the producer never supplies the oracle. These two reviewed tables
# describe the 195 cases and the nine real child records, in emission order.
function Get-RegressionContract([bool]$Windows) {
    $cases = [IO.File]::ReadAllLines((Join-Path $PSScriptRoot 'regression-cases.tsv'))
    $children = [IO.File]::ReadAllLines((Join-Path $PSScriptRoot 'regression-children.tsv'))
    if ($cases.Count -ne 196 -or !$cases[0].Equals("id`texpected`treason") -or
        $children.Count -ne 10 -or !$children[0].Equals("child`texit`tstdout_windows`tstderr_windows`tstdout_other`tstderr_other")) {
        throw 'regression_manifest'
    }
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $accepted = 0; $nextChild = 1
    for ($i = 1; $i -lt $cases.Count; $i++) {
        $fields = $cases[$i].Split("`t")
        if ($fields.Count -ne 3) { throw 'regression_manifest' }
        $id,$verdict,$reason = $fields
        if ($id -cnotmatch '\A[A-Za-z0-9-]+\z' -or !$ids.Add($id)) { throw 'regression_manifest' }
        if ($verdict.Equals('accept') -and $reason.Equals('-')) {
            $accepted++; $reason = 'accept'
        } elseif (!$verdict.Equals('reject') -or $reason -cnotmatch '\A[a-z][A-Za-z0-9_-]*\z' -or $reason -eq 'accept') {
            throw 'regression_manifest'
        }
        $child = $null
        # process-timeout has no completed child. Its required case is still checked.
        if ($id.StartsWith('process-', [StringComparison]::Ordinal) -and !$id.Equals('process-timeout')) {
            if ($nextChild -ge $children.Count) { throw 'child_manifest' }
            $rule = $children[$nextChild].Split("`t")
            $nextChild++
            if ($rule.Count -ne 6 -or !$id.Equals("process-$($rule[0])") -or $rule[1] -cnotmatch '\A[01]\z' -or
                ($rule[2..5] -cnotmatch '\A(0|[1-9][0-9]{0,9}|positive)\z').Count) { throw 'child_manifest' }
            # Host fixture text uses LF on both platforms (2695/2438 chars).
            # The two XML WriteLine calls use system newlines (50/48 chars).
            $index = if ($Windows) { 2 } else { 4 }
            $child = @{ Label=$rule[0]; Exit=$rule[1]; Out=$rule[$index]; Err=$rule[$index+1] }
        }
        [pscustomobject]@{ Id=$id; Reason=$reason; Child=$child }
    }
    if ($accepted -ne 12 -or $nextChild -ne $children.Count) { throw 'regression_manifest' }
}

function Assert-RegressionChild([string]$Line, $Rule) {
    if ($Line -cnotmatch '\ACHILD ([a-z-]+) exit=([01]) stdout_chars=(0|[1-9][0-9]{0,9}) stderr_chars=(0|[1-9][0-9]{0,9})\z') {
        throw 'regression_child_record'
    }
    if (!$Rule.Label.Equals($Matches[1])) { throw 'regression_child_identity' }
    if (!$Rule.Exit.Equals($Matches[2])) { throw 'regression_child_exit' }
    if (!$Rule.Out.Equals($Matches[3])) { throw 'regression_child_stdout' }
    # Only the localized exception report has variable length.
    if ($Rule.Err.Equals('positive')) {
        if ([long]$Matches[4] -lt 1 -or [long]$Matches[4] -gt [int]::MaxValue) { throw 'regression_child_stderr' }
    } elseif (!$Rule.Err.Equals($Matches[4])) { throw 'regression_child_stderr' }
}

function Assert-ValidatorGateTranscript($ExitCode, $Stdout, $Stderr, [bool]$Windows) {
    if ($ExitCode -isnot [int] -or $ExitCode -ne 0 -or $Stderr -isnot [string] -or $Stderr.Length) { throw 'regression_process' }
    if ($Stdout -isnot [string] -or !$Stdout.EndsWith("`n", [StringComparison]::Ordinal)) { throw 'regression_incomplete' }
    $rows = $Stdout.Replace("`r`n","`n").Split("`n")
    $position = 0
    foreach ($case in Get-RegressionContract $Windows) {
        $prefix = "PASS  $($case.Id)`t"
        if ($position -ge $rows.Count -or !$rows[$position].StartsWith($prefix,[StringComparison]::Ordinal)) { throw 'regression_identity' }
        if (!$rows[$position].Equals("$prefix$($case.Reason)`t$($case.Reason)")) { throw 'regression_reason' }
        $position++
        if ($case.Child) {
            if ($position -ge $rows.Count) { throw 'regression_child_record' }
            Assert-RegressionChild $rows[$position] $case.Child
            $position++
        }
    }
    if ($rows.Count -ne ($position + 2) -or $rows[-1].Length -or
        !$rows[$position].Equals('VALIDATOR_GATE_REGRESSION total=195 rejected=183 accepted=12 failures=0')) { throw 'regression_incomplete' }
    return $rows[$position]
}

function Invoke-ValidatorGateRegression([string]$RepositoryRoot, [ref]$Capture) {
    $root = (Resolve-Path -LiteralPath $RepositoryRoot).Path
    $result = Invoke-ValidatorChild $root (Join-Path $root 'tests/validate-router-validator-gate.ps1') 300000
    if ($Capture) { $Capture.Value = $result }
    Assert-ValidatorGateTranscript $result.ExitCode $result.Stdout $result.Stderr $IsWindows
}

Export-ModuleMember -Function Invoke-RouterValidator,Invoke-ValidatorGateRegression,Write-ValidatorError
