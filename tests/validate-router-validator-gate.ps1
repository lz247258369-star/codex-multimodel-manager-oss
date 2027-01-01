param([string]$RepositoryRoot=(Get-Location).Path)
# Synthetic transcripts and isolated process controls. Neither product validator
# runs in this regression. Real Windows smoke evidence is required separately.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$RepositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot).Path
$dir = Join-Path $RepositoryRoot 'tests/validator-gate'
$gate = Import-Module (Join-Path $dir 'ValidatorGate.psm1') -PassThru
$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$rejections = 0
function Confirm-Case($Name,$Expected,$Actual) {
    if (!$seen.Add($Name)) { throw 'duplicate_regression_test' }
    if (!$Expected.Equals($Actual)) {
        $reason = if ($Actual -cmatch '\A[a-zA-Z0-9_-]+\z') { $Actual } else { 'unexpected_error' }
        throw "regression_failed $Name expected=$Expected observed=$reason"
    }
    if ($Expected -ne 'accept') { $script:rejections++ }
    Write-Host "PASS  $Name`t$Expected`t$Actual"
}

function New-SyntheticOutput($Kind, [bool]$Windows, $Outcome='complete') {
    $all = Import-Csv (Join-Path $dir "$Kind.tsv") -Delimiter "`t"
    $files = 'README.md,installer/setup.ps1,release-manifest.json,router-install-ownership.json,router-uninstall-progress.json,user.txt'
    $rows = foreach ($item in $all) {
        if (!$Windows -and $item.platform -eq 'windows') { continue }
        switch ($item.id) {
            'SU24' {
                if (!$Windows) { 'UNRUN Windows file-symlink/hardlink/exclusive-handle semantics; Linux backend is FAKE' }
            }
            'SU48' {
                "ROOT_MOVE_STATE before root=original exists=True linked=False files=$files"
                'ROOT_MOVE_STATE before root=saved exists=False linked=False files='
                if ($Outcome -ne 'complete') {
                    $operation = if ($Outcome -eq 'link-error') { 'link' } else { 'move' }
                    "ROOT_MOVE_EXCEPTION operation=$operation type=System.IO.IOException hresult=-2147024864"
                }
                $a = 'ROOT_MOVE_STATE after root=original'; $b = 'ROOT_MOVE_STATE after root=saved'
                switch ($Outcome) {
                    'refused' { "$a exists=True linked=False files=$files"; "$b exists=False linked=False files=" }
                    'partial' {
                        "$a exists=True linked=False files=router-uninstall-progress.json,user.txt"
                        "$b exists=True linked=False files=README.md,installer/setup.ps1,release-manifest.json,router-install-ownership.json"
                    }
                    'complete' { "$a exists=True linked=True files="; "$b exists=True linked=False files=$files" }
                    'link-error' { "$a exists=False linked=False files="; "$b exists=True linked=False files=$files" }
                }
            }
            'SU50' {
                if ($Outcome -eq 'link-error') { $Outcome='complete' }
                "ROOT_MOVE_OUTCOME $Outcome WindowsNative=$Windows"
            }
            'HR40' { 'Router Host release verified: 12 files; installation_permitted=False' }
        }
        "PASS  $($item.assertion)"
    }
    if ($Kind -eq 'safe-uninstall') {
        $count = if ($Windows) { 56 } else { 53 }
        $rows += "Safe uninstall summary: PASS=$count FAIL=0 WindowsNative=$Windows"
        $rows += 'Router safe uninstall validation PASSED cleanup=ok'
    } else {
        if ($Windows) {
            $rows += 'HOST_RELEASE_WINDOWS_SMOKE exit=0 stdout=[local-router] DISABLED: local_router.enabled=false; exiting safely. isolated_home_empty=True'
            $count = 43
        } else {
            $rows += 'UNRUN Windows apphost startup/junction/native file-symlink; Linux performed actual win-x64 cross-publish/integrity checks only'
            $count = 39
        }
        $rows += "HOST_RELEASE_SUMMARY PASS=$count FAIL=0 WindowsNative=$Windows elapsed_seconds=23 files=11"
        $rows += 'Router Host release validation PASSED cleanup=ok'
    }
    return ($rows -join "`n") + "`n"
}

function Test-Record($Name,$Kind,$Body,$Expected,$Code=0,$ErrText='',[bool]$Windows=$true) {
    try {
        $null = & $gate { param($k,$c,$o,$e,$win) Assert-ValidatorTranscript $k $c $o $e $win } $Kind $Code $Body $ErrText $Windows
        $actual = 'accept'
    } catch { $actual = $_.Exception.Message }
    Confirm-Case "$Kind-$Name" $Expected $actual
}

$safe = 'safe-uninstall'; $hostKind = 'host-release'
foreach ($kind in $safe,$hostKind) {
    $body = New-SyntheticOutput $kind $true
    $other = New-SyntheticOutput $kind $false
    $cases = @(Import-Csv (Join-Path $dir "$kind.tsv") -Delimiter "`t")
    $first = "PASS  $($cases[0].assertion)`n"; $second = "PASS  $($cases[1].assertion)`n"
    $badFirst = "assertion_$($cases[0].id)"
    $end = $body.Split("`n")
    $summary = $end[-3] + "`n"; $complete = $end[-2] + "`n"
    Test-Record valid $kind $body accept
    Test-Record crlf $kind ($body.Replace("`n","`r`n")) accept
    Test-Record foreign-valid $kind $other accept 0 '' $false
    Test-Record foreign-on-windows $kind $other $(if ($kind -eq $safe) { 'assertion_SU21' } else { 'assertion_HR36' })
    Test-Record missing-exit $kind $body missing_exit $null
    Test-Record string-zero $kind $body missing_exit '0'
    Test-Record exit-one $kind $body child_exit_1 1
    Test-Record killed $kind $body 'child_exit_-1' (-1)
    Test-Record empty $kind '' incomplete_stream
    Test-Record two-only $kind ($first+$second+$summary+$complete) "assertion_$($cases[2].id)"
    foreach ($case in $cases) {
        $oneMissing = $body.Replace("PASS  $($case.assertion)`n",'')
        Test-Record "omit-$($case.id)" $kind $oneMissing "assertion_$($case.id)"
    }
    Test-Record duplicate $kind ($body.Replace($first,$second)) $badFirst
    Test-Record swapped $kind ($body.Replace($first+$second,$second+$first)) $badFirst
    Test-Record forged $kind ($body.Replace($first,"PASS  fixture`n")) $badFirst
    Test-Record failed $kind ($body.Replace($first,$first.Replace('PASS','FAIL'))) $badFirst
    Test-Record nul $kind ($body.Replace($first,"`0"+$first)) $badFirst
    Test-Record no-summary $kind ($body.Replace($summary,'')) invalid_summary
    Test-Record repeat-summary $kind ($body.Replace($summary,$summary+$summary)) missing_completion
    Test-Record bad-count $kind ($body.Replace('PASS=','PASS=1')) invalid_summary
    Test-Record nonzero-fail $kind ($body.Replace('FAIL=0','FAIL=1')) invalid_summary
    Test-Record missing-native $kind ($body.Replace($summary,$summary.Replace(' WindowsNative=True',''))) invalid_summary
    Test-Record false-native $kind ($body.Replace($summary,$summary.Replace('True','False'))) invalid_summary
    Test-Record no-cleanup $kind ($body.Replace($complete,'')) missing_completion
    Test-Record premature $kind ($body.Replace($summary+$complete,$complete+$summary)) invalid_summary
    Test-Record truncated $kind ($body.Substring(0,$body.Length-1)) incomplete_stream
    Test-Record post-summary $kind ($body+$first) trailing_output
    Test-Record double-marker $kind ($body+$complete) trailing_output
    Test-Record missing-stream $kind $body child_stderr 0 $null
    Test-Record xml-on-stdout $kind ("#< CLIXML`n"+$body) $badFirst
    Test-Record stderr $kind $body child_stderr 0 'unrecognized'
    Test-Record whitespace-stderr $kind $body child_stderr 0 ' '
    Test-Record xml $kind $body child_stderr 0 "#< CLIXML`n<Objs><S S='Error'>fixture</S></Objs>"
}
foreach ($move in 'refused','partial','link-error') {
    Test-Record "root-$move" $safe (New-SyntheticOutput $safe $true $move) accept
}
$partial = New-SyntheticOutput $safe $true partial
Test-Record no-exception $safe ($partial -creplace 'ROOT_MOVE_EXCEPTION .+\n','') root_exception_missing
Test-Record fake-exception $safe ($partial.Replace('type=System','FAIL type=System')) root_exception
Test-Record unexpected-root-error $safe ($partial.Replace('System.IO.IOException','System.InvalidOperationException')) root_exception
Test-Record invalid-hresult $safe ($partial.Replace('-2147024864','-9999999999')) root_exception
Test-Record no-move $safe ($partial.Replace('ROOT_MOVE_OUTCOME','UNKNOWN')) root_outcome
Test-Record wrong-root-platform $safe ($partial.Replace('OUTCOME partial WindowsNative=True','OUTCOME partial WindowsNative=False')) root_outcome
Test-Record wrong-outcome $safe ($partial.Replace('OUTCOME partial','OUTCOME refused')) root_outcome
Test-Record no-before $safe ($partial.Replace('STATE before','STATE missing')) root_before
Test-Record missing-after $safe ($partial.Replace('after root=saved','after root=other')) root_after
Test-Record linked-target $safe ($partial.Replace('after root=saved exists=True linked=False','after root=saved exists=True linked=True')) root_state
Test-Record lost-file $safe ($partial.Replace('files=router-uninstall-progress.json,user.txt','files=router-uninstall-progress.json')) root_files
$win = New-SyntheticOutput $hostKind $true
Test-Record no-smoke $hostKind ($win -creplace 'HOST_RELEASE_WINDOWS_SMOKE .+\n','') windows_smoke
Test-Record wrong-disabled $hostKind ($win.Replace('DISABLED:', 'ENABLED:')) windows_smoke
Test-Record nonempty-home $hostKind ($win.Replace('isolated_home_empty=True','isolated_home_empty=False')) windows_smoke
Test-Record smoke-exit $hostKind ($win.Replace('exit=0','exit=1')) windows_smoke
Test-Record cli-permission $hostKind ($win.Replace('installation_permitted=False','installation_permitted=True')) cli_evidence
Test-Record cli-count $hostKind ($win.Replace('12 files','9 files')) invalid_summary

# Drive the production launcher through a private synthetic repository. No
# command, module or parameter in the real validators is replaced.
$temp = Join-Path ([IO.Path]::GetTempPath()) ('lr15-validator-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $temp
try {
    $null = New-Item -ItemType Directory -Path (Join-Path $temp 'tests')
    $stub = Join-Path $temp 'tests/validate-router-host-release.ps1'
    [IO.File]::WriteAllText((Join-Path $temp 'fixture.txt'), (New-SyntheticOutput $hostKind $IsWindows))
    $preamble = @'
param([string]$RepositoryRoot)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
if ([Console]::In.Read() -ne -1) { exit 9 }
$body = [IO.File]::ReadAllText((Join-Path $RepositoryRoot 'fixture.txt'))
'@
    $emit = '[Console]::Out.Write($body)'
    $controls = @(
        @('valid',$emit,'accept'),
        @('early-zero','exit 0','incomplete_stream'),
        @('exit-one',"$emit; exit 1",'child_exit_1'),
        @('throw','throw "fixture"','child_exit_1'),
        @('stop','Write-Error "fixture" -ErrorAction Stop','child_exit_1'),
        @('finally',"try { $emit } finally { throw 'cleanup' }",'child_exit_1'),
        @('xml',"$emit; [Console]::Error.WriteLine('#< CLIXML'); [Console]::Error.WriteLine('<Objs><S S=""Error"">fixture</S></Objs>'); exit 0",'child_stderr'),
        @('unknown-stderr',"$emit; [Console]::Error.Write('unknown')",'child_stderr'),
        @('large-streams',"[Console]::Error.Write(('x' * 131072)); [Console]::Out.Write(('y' * 131072))",'child_stderr')
    )
    foreach ($control in $controls) {
        $label,$code,$expected = $control
        [IO.File]::WriteAllText($stub, "$preamble`n$code`n")
        $capture = $null
        try {
            $null = Invoke-RouterValidator -Kind host-release -RepositoryRoot $temp -Capture ([ref]$capture)
            $actual = 'accept'
        } catch { $actual = $_.Exception.Message }
        Confirm-Case "process-$label" $expected $actual
        if ($label -eq 'large-streams' -and ($capture.Stdout.Length -ne 131072 -or $capture.Stderr.Length -ne 131072)) { throw 'stream_loss' }
        if ($label -in 'throw','stop','finally' -and !$capture.Stderr) { throw 'missing_error_text' }
        Write-Host "CHILD $label exit=$($capture.ExitCode) stdout_chars=$($capture.Stdout.Length) stderr_chars=$($capture.Stderr.Length)"
    }
    # Exercise the same diagnostic formatter with both errors in one run.
    [IO.File]::WriteAllText($stub, @'
param([string]$RepositoryRoot)
Import-Module (Join-Path $RepositoryRoot 'ValidatorGate.psm1')
try { throw 'private validation detail' }
catch { $primaryError = $_ }
finally { try { throw 'private cleanup detail' } catch { $cleanupError = $_ } }
Write-ValidatorError $primaryError validation
Write-ValidatorError $cleanupError cleanup
exit 1
'@)
    Copy-Item -LiteralPath (Join-Path $dir 'ValidatorGate.psm1') -Destination $temp
    $capture = $null
    try {
        $null = Invoke-RouterValidator -Kind host-release -RepositoryRoot $temp -Capture ([ref]$capture)
        $actual = 'accept'
    } catch { $actual = $_.Exception.Message }
    if ($capture.Stderr -cnotmatch '\AVALIDATOR_ERROR stage=validation [^\r\n]+\r?\nVALIDATOR_ERROR stage=cleanup [^\r\n]+\r?\n\z' -or
        $capture.Stderr.Contains('private') -or $actual -cnotmatch '^child_exit_1_validation_exception_line_[0-9]+_win32_unknown$') { throw 'exception_order' }
    Confirm-Case 'primary-before-cleanup' 'child_exit_1' "child_exit_$($capture.ExitCode)"
    [IO.File]::WriteAllText($stub, "$preamble`nStart-Sleep -Seconds 30")
    try {
        $null = & $gate { param($d,$s) Invoke-ValidatorChild $d $s 1000 } $temp $stub
        $actual = 'accept'
    } catch { $actual = $_.Exception.Message }
    Confirm-Case 'process-timeout' 'child_timeout' $actual

    # Use a local, two-revision fixture. Its detached commit must have no
    # matching branch tip, otherwise Git can silently choose that branch.
    function Invoke-FixtureGit([string[]]$Arguments) {
        $p = [Diagnostics.ProcessStartInfo]::new('git')
        $p.UseShellExecute = $false; $p.WorkingDirectory = $temp
        $p.RedirectStandardOutput = $p.RedirectStandardError = $p.RedirectStandardInput = $true
        foreach ($item in $Arguments) { $p.ArgumentList.Add($item) }
        $child = [Diagnostics.Process]::Start($p)
        try {
            $child.StandardInput.Close()
            $out = $child.StandardOutput.ReadToEndAsync(); $err = $child.StandardError.ReadToEndAsync()
            if (!$child.WaitForExit(60000)) { $child.Kill($true); throw 'git_timeout' }
            [pscustomobject]@{ Code=$child.ExitCode; Out=$out.Result; Err=$err.Result }
        } finally { $child.Dispose() }
    }
    function Get-FixtureGit([string[]]$Arguments) {
        $g = Invoke-FixtureGit $Arguments
        if ($g.Code -ne 0 -or $g.Err.Length) { throw 'git_fixture_failed' }
        $g.Out.Trim()
    }
    $null = Get-FixtureGit @('init','--quiet','source')
    $null = Get-FixtureGit @('-C','source','fetch','--no-tags','--depth=2','--quiet',$RepositoryRoot,'HEAD')
    $null = Get-FixtureGit @('-C','source','switch','--quiet','-c','fixture','FETCH_HEAD')
    $cloneArgs = @('-c','advice.detachedHead=false','clone','--no-hardlinks','--quiet')
    $sourceLine = '& git -c advice.detachedHead=false clone --no-hardlinks --quiet $RepositoryRoot $source'
    $sourceText = [IO.File]::ReadAllText((Join-Path $RepositoryRoot 'tests/validate-router-host-release.ps1'))
    if (!$sourceText.Contains($sourceLine)) { throw 'clone_binding' }
    foreach ($mode in 'ordinary','detached') {
        if ($mode -eq 'detached') { $null = Get-FixtureGit @('-C','source','switch','--quiet','--detach','HEAD^') }
        $sha = Get-FixtureGit @('-C','source','rev-parse','HEAD')
        $null = Get-FixtureGit ($cloneArgs + @('source',$mode))
        $branch = Get-FixtureGit @('-C',$mode,'branch','--show-current')
        if ((Get-FixtureGit @('-C',$mode,'rev-parse','HEAD')) -cne $sha -or
            ([bool]$branch -ne ($mode -eq 'ordinary'))) { throw 'clone_identity' }
        Confirm-Case "clone-$mode" 'accept' 'accept'
    }
    $invalid = Invoke-FixtureGit ($cloneArgs + @('absent','invalid'))
    if (!$invalid.Code -or !$invalid.Err.Length) { throw 'git_error_lost' }
    Confirm-Case clone-invalid 'git_error' 'git_error'
} finally { Remove-Item -LiteralPath $temp -Recurse -Force }

Write-Host "VALIDATOR_GATE_REGRESSION total=$($seen.Count) rejected=$rejections accepted=$($seen.Count-$rejections) failures=0"
