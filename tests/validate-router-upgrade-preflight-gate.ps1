param([string]$RepositoryRoot = (Get-Location).Path)
# R2 synthetic gate regression. No product code or user data is needed.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'upgrade-preflight/UpgradePreflightGate.psm1')
$cases = @(Get-UpgradePreflightCases)
$rows = @(foreach ($case in $cases) { "PASS  $($case.Id)`t$($case.Expected)`t$($case.Reason)`t$($case.Line)" })
$count = $rows.Count
$summary = "UPGRADE_PREFLIGHT_SUMMARY PASS=$count FAIL=0 publishes=2 switches=0 seconds=1"
function New-Stream([string[]]$Lines) { ($Lines -join "`n") + "`n" }
$valid = New-Stream ($rows + $summary)
$rejects = 0
$accepts = 0
function Test-Response($Name, $Expected, [string]$Data, $Code = 0, [string]$Errors = '', [switch]$Spawn) {
    $verdict = 'accept'
    try {
        $actual = if ($Spawn) { Invoke-UpgradePreflightValidation $fixture }
                  else { Assert-UpgradePreflightTranscript $Code $Data $Errors }
        if ($actual -cne $summary) { $verdict = 'bad_return' }
    } catch { $verdict = $_.Exception.Message }
    if ($verdict -cne $Expected) { throw "FAIL $Name expected=$Expected actual=$verdict" }
    if ($Expected -eq 'accept') { $script:accepts++ } else { $script:rejects++ }
    Write-Host "PASS  $Name verdict=$verdict"
}

Test-Response 'two-only' record_count (New-Stream $rows[0..1])
$short = New-Stream ($rows[0..1] + $summary)
Test-Response 'two-claim-all' record_count $short
foreach ($index in 0..($count-1)) {
    $missing = [Collections.Generic.List[string]]::new([string[]]$rows)
    $missing.RemoveAt($index)
    Test-Response "missing-$($cases[$index].Id)" record_count (New-Stream ($missing.ToArray() + $summary))
}
$wrong = $rows.Clone()
$wrong[1] = $rows[0]
Test-Response 'duplicate-in-place' "record_mismatch_$($cases[1].Id)" (New-Stream ($wrong + $summary))
$wrong[1] = $rows[1].Replace($cases[1].Id,'unknown-id')
Test-Response 'unknown-id' "record_mismatch_$($cases[1].Id)" (New-Stream ($wrong + $summary))
$i = [array]::IndexOf($cases.Expected,'deny')
if ($i -lt 0) { throw 'negative cases missing' }
$wrong = $rows.Clone()
$expectedError = "record_mismatch_$($cases[$i].Id)"
$wrong[$i] = $rows[$i].Replace($cases[$i].Reason,'wrong_reason')
Test-Response 'wrong-reason' $expectedError (New-Stream ($wrong + $summary))
$wrong[$i] = $rows[$i].Replace('deny','allow')
Test-Response 'wrong-outcome' $expectedError (New-Stream ($wrong + $summary))
$wrong[$i] = $rows[$i].Replace('PASS','FAIL')
Test-Response 'fail-exit-zero' $expectedError (New-Stream ($wrong + $summary))
$wrong[$i] = $rows[$i].Replace("`t$($cases[$i].Line)","`t999999")
Test-Response 'wrong-source-line' $expectedError (New-Stream ($wrong + $summary))
Test-Response 'early-exit' incomplete_stream ''
Test-Response 'truncated-summary' incomplete_stream ($valid.Substring(0,$valid.Length-5))
Test-Response 'missing-newline' incomplete_stream $valid.TrimEnd()
Test-Response 'missing-summary' record_count (New-Stream $rows)
Test-Response 'duplicate-summary' record_count ($valid + $summary + "`n")
Test-Response 'summary-count' invalid_summary ($valid.Replace("PASS=$count",'PASS=2'))
Test-Response 'summary-failures' invalid_summary ($valid.Replace('FAIL=0','FAIL=1'))
Test-Response 'result-after-summary' record_count ($valid + $rows[0] + "`n")
Test-Response 'noncanonical-summary' invalid_summary ($valid.Replace('seconds=1','seconds=-1'))
$wrong[$i] = 'PASS  incomplete'
Test-Response 'missing-fields' $expectedError (New-Stream ($wrong + $summary))
$wrong[$i] = $rows[$i] + "`textra"
Test-Response 'extra-field' $expectedError (New-Stream ($wrong + $summary))
$wrong[$i] = $rows[$i].Insert(6,[string][char]0xAD)
Test-Response 'invisible-id-change' $expectedError (New-Stream ($wrong + $summary))
$wrong[$i] = ''
Test-Response 'blank-record' $expectedError (New-Stream ($wrong + $summary))
Test-Response 'error-stream' child_stderr $valid 0 'FAIL'
Test-Response 'nonzero-exit' child_exit $valid 1
Test-Response 'missing-exit' child_exit $valid $null
Test-Response 'complete-lf' accept $valid
Test-Response 'complete-crlf' accept ($valid.Replace("`n","`r`n"))

# Exercise the same subprocess entry as validate-repo, including independent stderr and EOF.
for ($part = [IO.DirectoryInfo]::new([IO.Path]::GetTempPath()); $part; $part = $part.Parent) {
    if (!$part.Exists -or ($part.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unsafe fixture ancestor' }
}
$fixture = [IO.Directory]::CreateTempSubdirectory('upgrade gate ').FullName
$testDir = New-Item -ItemType Directory -Path (Join-Path $fixture 'tests')
$child = Join-Path $testDir.FullName 'validate-router-upgrade-preflight.ps1'
$program = @(
    'param([string]$RepositoryRoot)'
    'if ([Console]::In.Read() -ne -1) { exit 9 }'
    '[Console]::Out.Write([IO.File]::ReadAllText((Join-Path $RepositoryRoot "out.txt")))'
    '[Console]::Error.Write([IO.File]::ReadAllText((Join-Path $RepositoryRoot "err.txt")))'
    'exit [int][IO.File]::ReadAllText((Join-Path $RepositoryRoot "code.txt"))'
)
[IO.File]::WriteAllLines($child, $program)
function Test-Child($Name, $Verdict, $Data, $Code, [string]$ErrorText = '') {
    [IO.File]::WriteAllText((Join-Path $fixture 'out.txt'),$Data)
    [IO.File]::WriteAllText((Join-Path $fixture 'err.txt'),$ErrorText)
    [IO.File]::WriteAllText((Join-Path $fixture 'code.txt'),[string]$Code)
    Test-Response $Name $Verdict '' -Spawn
}
Test-Child 'wire-two-claim-all' record_count $short 0
Test-Child 'wire-nonzero' child_exit $valid 4
Test-Child 'wire-stderr' child_stderr $valid 0 'FAIL'
Test-Child 'wire-complete' accept $valid 0
Write-Host "UPGRADE_GATE_REGRESSION cases=$count rejected=$rejects accepted=$accepts failures=0"
