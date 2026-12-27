# LR15-UPGRADE-PREFLIGHT-01-R2. The reviewed TSV is independent of child output.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-UpgradePreflightCases {
    $manifest = Join-Path $PSScriptRoot 'required-cases.tsv'
    $validator = Join-Path $PSScriptRoot '../validate-router-upgrade-preflight.ps1'
    $text = [IO.File]::ReadAllLines($manifest)
    if ($text.Count -lt 2 -or !$text[0].Equals("id`tscenario`texpected`treason`tline")) { throw 'manifest_header' }
    # Bind each ID to a distinct literal assertion call, including the call site of fixture helpers.
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($validator, [ref]$null, [ref]$errors)
    if ($errors.Count) { throw 'validator_syntax' }
    $calls = $ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -in 'Confirm-Check','Confirm-Result','Confirm-AlteredLedger','Confirm-Public' -and
            $node.CommandElements.Count -ge 2 -and
            $node.CommandElements[1] -is [Management.Automation.Language.StringConstantExpressionAst]
    }, $true)
    if ($calls.Count -ne $text.Count - 1) { throw 'manifest_binding_count' }
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $cases = foreach ($i in 1..($text.Count - 1)) {
        $fields = $text[$i].Split("`t")
        if ($fields.Count -ne 5) { throw 'manifest_fields' }
        $id,$scenario,$expected,$reason,$line = $fields
        if ($id -cnotmatch '\A[a-z][a-z0-9-]+\z' -or !$ids.Add($id) -or
            [string]::IsNullOrWhiteSpace($scenario) -or $expected -cnotmatch '\A(allow|deny|check)\z' -or
            $reason -cnotmatch '\A(-|[a-z][a-z0-9_]+)\z' -or
            (($expected -eq 'check') -ne ($reason -eq '-')) -or
            (($expected -eq 'allow') -ne ($reason -eq 'eligible'))) { throw 'manifest_invalid' }
        $call = $calls[$i - 1]
        if (!$id.Equals($call.CommandElements[1].Value) -or !$line.Equals([string]$call.Extent.StartLineNumber)) {
            throw "manifest_binding_mismatch_row_$i"
        }
        [pscustomobject]@{ Id=$id; Scenario=$scenario; Expected=$expected; Reason=$reason; Line=$line }
    }
    return $cases
}

function Assert-UpgradePreflightRecords([string]$Stdout) {
    # Full, ordinal comparison of each row also rejects FAIL, extra fields, aliases and reordering.
    if (!$Stdout.EndsWith("`n")) { throw 'incomplete_stream' }
    $lines = $Stdout.Replace("`r`n","`n").Split("`n")
    $cases = @(Get-UpgradePreflightCases)
    if ($lines.Count -ne $cases.Count + 2) { throw 'record_count' }
    for ($i = 0; $i -lt $cases.Count; $i++) {
        $item = $cases[$i]
        $expected = "PASS  $($item.Id)`t$($item.Expected)`t$($item.Reason)`t$($item.Line)"
        if (!$lines[$i].Equals($expected)) { throw "record_mismatch_$($item.Id)" }
    }
    $summary = $lines[$cases.Count]
    $prefix = "UPGRADE_PREFLIGHT_SUMMARY PASS=$($cases.Count) FAIL=0 publishes=2 switches=0 seconds="
    if (!$summary.StartsWith($prefix, [StringComparison]::Ordinal) -or
        $summary.Substring($prefix.Length) -cnotmatch '\A(0|[1-9][0-9]{0,8})\z') { throw 'invalid_summary' }
    return $summary
}

function Assert-UpgradePreflightTranscript($ExitCode, [string]$Stdout, [string]$Stderr) {
    if ($ExitCode -isnot [int] -or $ExitCode -ne 0) { throw 'child_exit' }
    if ($Stderr.Length) { throw 'child_stderr' }
    Assert-UpgradePreflightRecords $Stdout
}

function Invoke-UpgradePreflightValidation([string]$RepositoryRoot) {
    $root = (Resolve-Path -LiteralPath $RepositoryRoot).Path
    $validator = Join-Path $root 'tests/validate-router-upgrade-preflight.ps1'
    if (!(Test-Path -LiteralPath $validator -PathType Leaf)) { throw 'upgrade_validator_missing' }
    $info = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    $info.WorkingDirectory = $root
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    foreach ($arg in '-NoLogo','-NoProfile','-NonInteractive','-File',$validator,'-RepositoryRoot',$root) {
        $info.ArgumentList.Add($arg)
    }
    $child = [Diagnostics.Process]::Start($info)
    try {
        $child.StandardInput.Close()
        $out = $child.StandardOutput.ReadToEndAsync()
        $err = $child.StandardError.ReadToEndAsync()
        if (!$child.WaitForExit(45 * 60 * 1000)) {
            $child.Kill($true)
            throw 'upgrade_validator_timeout'
        }
        $streams = [Threading.Tasks.Task[]]@($out,$err)
        if (![Threading.Tasks.Task]::WaitAll($streams, 30000)) { throw 'incomplete_stream' }
        Assert-UpgradePreflightTranscript $child.ExitCode $out.Result $err.Result
    } finally { $child.Dispose() }
}

Export-ModuleMember -Function Get-UpgradePreflightCases,Assert-UpgradePreflightRecords,Assert-UpgradePreflightTranscript,Invoke-UpgradePreflightValidation
