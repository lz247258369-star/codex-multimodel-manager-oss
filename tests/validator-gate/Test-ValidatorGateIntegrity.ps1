# Separate tests of the two parsers. The unmodified 195-case producer does
# not call this script or read the regression policy.
param(
    [string]$RepositoryRoot = (Get-Location).Path,
    [string]$TranscriptPath
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$gate = Import-Module (Join-Path $PSScriptRoot 'ValidatorGate.psm1') -PassThru
$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$accepted = 0

function Confirm-Decision([string]$Id, [string]$Expected, [string]$Actual) {
    if (!$seen.Add($Id)) { throw 'duplicate_mutation' }
    if (!$Expected.Equals($Actual)) {
        if ($Actual -cnotmatch '\A[a-zA-Z0-9_-]+\z') { $Actual = 'unexpected_exception' }
        throw "mutation_failed $Id expected=$Expected actual=$Actual"
    }
    if ($Actual -ceq 'accept') { $script:accepted++ }
    Write-Host "PASS  $Id`t$Expected`t$Actual"
}

# The sample is only a mutation target. The required identities, decisions
# and child rules are versioned separately from the producer.
if ($TranscriptPath) {
    $sample = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $TranscriptPath).Path)
} else {
    $capture = $null
    $null = Invoke-ValidatorGateRegression -RepositoryRoot $RepositoryRoot -Capture ([ref]$capture)
    $sample = $capture.Stdout
}
function Test-RegressionInput($Id,$Expected,$Body,$Code=0,$ErrText='') {
    if ($Id -ne 'valid' -and $Code -is [int] -and $Code -eq 0 -and !$ErrText -and $sample.Equals($Body)) {
        throw "empty_mutation_$Id"
    }
    try {
        $null = & $gate { param($c,$o,$e) Assert-ValidatorGateTranscript $c $o $e $IsWindows } $Code $Body $ErrText
        $actual = 'accept'
    } catch { $actual = $_.Exception.Message }
    Confirm-Decision "A-$Id" $Expected $actual
}

Test-RegressionInput valid accept $sample
$policy = Import-Csv -LiteralPath (Join-Path $PSScriptRoot 'regression-cases.tsv') -Delimiter "`t"
foreach ($case in $policy) {
    $id = $case.id
    $prefix = "PASS  $id`t"
    Test-RegressionInput "replace-$id" regression_identity ($sample.Replace($prefix,"PASS  unregistered`t"))
    if ($case.expected -ceq 'reject') {
        # Keep both columns equal, the decision negative and all counts intact.
        $wrong = if ($case.reason -ceq 'assertion_SU20') { 'assertion_SU21' } else { 'assertion_SU20' }
        $pair = "$prefix$($case.reason)`t$($case.reason)"
        Test-RegressionInput "reason-$id" regression_reason ($sample.Replace($pair,"$prefix$wrong`t$wrong"))
    }
}
Test-RegressionInput omit-all-children regression_child_record ($sample -creplace '(?m)^CHILD [^\r\n]+\r?\n','')
foreach ($name in 'valid','early-zero','exit-one','throw','stop','finally','xml','unknown-stderr','large-streams') {
    $row = [regex]::Match($sample,"(?m)^CHILD $name [^\r\n]+\r?\n").Value
    if (!$row) { throw "missing_sample_$name" }
    Test-RegressionInput "omit-$name" regression_child_record ($sample.Replace($row,''))
    Test-RegressionInput "duplicate-$name" regression_identity ($sample.Replace($row,$row+$row))
    Test-RegressionInput "substitute-$name" regression_child_identity ($sample.Replace($row,$row.Replace("CHILD $name ","CHILD unknown ")))
    foreach ($field in 'exit','stdout','stderr') {
        $key = if ($field -eq 'exit') { 'exit=' } else { $field + '_chars=' }
        $mutant = $row -creplace "($key)([0-9]+)", { $_.Groups[1].Value + $(if ($_.Groups[2].Value -eq '0') { '1' } else { '0' }) }
        Test-RegressionInput "$field-$name" "regression_child_$field" ($sample.Replace($row,$mutant))
    }
}
$first = "PASS  safe-uninstall-valid`taccept`taccept"
$second = "PASS  safe-uninstall-crlf`taccept`taccept"
# Preserve row counts and non-empty streams. Check identity/order and exact
# fixture lengths even when a zero/non-zero check would see no difference.
Test-RegressionInput swap-valid-rows regression_identity ($sample.Replace($first,'_swap_').Replace($second,$first).Replace('_swap_',$second))
Test-RegressionInput substitute-sibling regression_child_identity ($sample.Replace('CHILD throw ','CHILD stop '))
Test-RegressionInput short-stdout regression_child_stdout ($sample.Replace('stdout_chars=131072','stdout_chars=131071'))
Test-RegressionInput short-stderr regression_child_stderr ($sample.Replace('stderr_chars=131072','stderr_chars=131071'))
$wrongXmlSize = if ($IsWindows) { 48 } else { 50 }
Test-RegressionInput xml-newlines regression_child_stderr ($sample -creplace '(?m)(^CHILD xml [^\r\n]+ stderr_chars=)[0-9]+', { $_.Groups[1].Value + $wrongXmlSize })
Test-RegressionInput duplicate-id regression_identity ($sample.Replace($first,$second))
Test-RegressionInput accept-as-reject regression_reason ($sample.Replace($first,"PASS  safe-uninstall-valid`tchild_exit_1`tchild_exit_1"))
Test-RegressionInput wrong-actual regression_reason ($sample.Replace($first,"PASS  safe-uninstall-valid`taccept`tchild_exit_1"))
Test-RegressionInput invalid-child-number regression_child_record ($sample.Replace('CHILD valid exit=0','CHILD valid exit=00'))
Test-RegressionInput overflow-child-length regression_child_stderr ($sample -creplace '(?m)^CHILD stop exit=1 stdout_chars=0 stderr_chars=[0-9]+','CHILD stop exit=1 stdout_chars=0 stderr_chars=2147483648')
Test-RegressionInput append-child regression_incomplete ($sample+"CHILD valid exit=0 stdout_chars=0 stderr_chars=0`n")
Test-RegressionInput missing-summary regression_incomplete ($sample -creplace '(?m)^VALIDATOR_GATE_REGRESSION .+\n','')
Test-RegressionInput duplicate-summary regression_incomplete ($sample -creplace '(?m)(^VALIDATOR_GATE_REGRESSION .+\n)','$1$1')
Test-RegressionInput bad-summary regression_incomplete ($sample.Replace('rejected=183','rejected=182'))
Test-RegressionInput truncated regression_incomplete ($sample.TrimEnd())
Test-RegressionInput missing-exit regression_process $sample $null
Test-RegressionInput nonzero-exit regression_process $sample 1
Test-RegressionInput unexpected-stderr regression_process $sample 0 'x'

# Compose the ROOT_MOVE segment independently of New-SyntheticOutput and
# of the parser. Exercise the full transcript, including ROOT_MOVE_OUTCOME.
$labels = Import-Csv -LiteralPath (Join-Path $PSScriptRoot 'safe-uninstall.tsv') -Delimiter "`t"
function Test-Swap($Id,$Expected,$Exception,$Original,$Saved,$Outcome) {
    $rows = foreach ($case in $labels) {
        if ($case.id -eq 'SU48') {
            "ROOT_MOVE_STATE before root=original $full"
            "ROOT_MOVE_STATE before root=saved $absent"
            if ($Exception) { "ROOT_MOVE_EXCEPTION $Exception" }
            "ROOT_MOVE_STATE after root=original $Original"
            "ROOT_MOVE_STATE after root=saved $Saved"
        }
        if ($case.id -eq 'SU50') { "ROOT_MOVE_OUTCOME $Outcome WindowsNative=True" }
        "PASS  $($case.assertion)"
    }
    $rows += 'Safe uninstall summary: PASS=56 FAIL=0 WindowsNative=True'
    $rows += 'Router safe uninstall validation PASSED cleanup=ok'
    $body = ($rows -join "`n") + "`n"
    try {
        $null = & $gate { param($s) Assert-ValidatorTranscript 'safe-uninstall' 0 $s '' $true } $body
        $actual = 'accept'
    } catch { $actual = $_.Exception.Message }
    Confirm-Decision "B-$Id" $Expected $actual
}

$absent = 'exists=False linked=False files='
$linked = 'exists=True linked=True files='
$plain = 'exists=True linked=False files='
$four = 'README.md,installer/setup.ps1,release-manifest.json,router-install-ownership.json'
$two = 'router-uninstall-progress.json,user.txt'
$full = "$plain$four,$two"
$move = 'operation=move type=System.IO.IOException hresult=-2147024864'
$link = $move.Replace('operation=move','operation=link')
Test-Swap refused accept $move $full $absent refused
Test-Swap partial accept $move "$plain$two" "$plain$four" partial
Test-Swap reversed-partition accept $move "$plain$four" "$plain$two" partial
Test-Swap empty-saved accept $move $full $plain partial
Test-Swap empty-original-during-move accept $move $plain $full partial
Test-Swap complete accept '' $linked $full complete
Test-Swap link-failed accept $link $absent $full complete
Test-Swap empty-original-after-link accept $link $plain $full partial
Test-Swap phase-only root_distribution $link "$plain$two" "$plain$four" partial
Test-Swap wrong-partition root_distribution $link "$plain$four" "$plain$two" partial
Test-Swap unmoved-at-link root_distribution $link $full $plain partial
Test-Swap link-with-no-destination root_distribution $link $full $absent refused
Test-Swap missing-original-during-move root_state $move $absent $full complete
Test-Swap link-after-move-error root_state $move $linked $full complete
Test-Swap linked-despite-error root_state $link $linked $full complete
Test-Swap missing-link-and-error root_exception_missing '' $absent $full complete
Test-Swap absent-with-files root_state $move "$absent$two" "$plain$four" partial
Test-Swap linked-with-files root_state '' "$linked$two" "$plain$four" complete
Test-Swap nonexistent-link root_state '' 'exists=False linked=True files=' $full complete
Test-Swap saved-link root_state $move $full $linked partial
Test-Swap one-twice-one-missing root_files $move "$plain$two" ($plain + 'installer/setup.ps1,release-manifest.json,router-install-ownership.json,user.txt') partial
Test-Swap unsorted root_files $move "${plain}user.txt,router-uninstall-progress.json" "$plain$four" partial
Test-Swap injected-exception root_exception ($move.Replace('IOException','InventedException')) "$plain$two" "$plain$four" partial
Test-Swap wrong-operation root_exception ($move.Replace('operation=move','operation=other')) "$plain$two" "$plain$four" partial
Test-Swap completed-as-partial root_outcome '' $linked $full partial
Test-Swap failed-link-as-refused root_outcome $link $absent $full refused
Test-Swap link-remnant-as-complete root_outcome $link $plain $full complete
Test-Swap partial-as-complete root_outcome $move "$plain$two" "$plain$four" complete

if ($seen.Count -ne 480 -or $accepted -ne 9) { throw 'incomplete_mutation_suite' }
Write-Host "VALIDATOR_INTEGRITY_SUMMARY total=$($seen.Count) rejected=$($seen.Count-$accepted) accepted=$accepted failures=0"
