# LR15-COMPOSITION: release composition builder. Composes an already built PR6
# package and an already built PR9 Host release into one ledgered package. It
# never builds, publishes, signs, installs or starts anything, never reads a
# digest from a package, and never writes Codex user configuration.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Policy = Import-Module (Join-Path $PSScriptRoot 'router-install-ownership.psm1') -PassThru

function Copy-RouterCompositionFile([string]$Source, [string]$Target, [long]$Size, [string]$Sha256) {
    # Input identity first (content, no link/alias), then a fresh copy whose own
    # identity is proven again: a changed input never reaches the ledger.
    & $script:Policy { param($p, $s, $h) $null = Get-RouterCompositionFileIdentity $p $s $h } $Source $Size $Sha256
    $null = New-Item -ItemType Directory -Force -Path ([IO.Path]::GetDirectoryName($Target))
    [IO.File]::Copy($Source, $Target, $false)
    & $script:Policy { param($p, $s, $h) $null = Get-RouterCompositionFileIdentity $p $s $h } $Target $Size $Sha256
}

function New-RouterReleaseComposition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourcePackageRoot,
        [Parameter(Mandatory)][string]$ExpectedSourcePackageSha256,
        [Parameter(Mandatory)][string]$ExpectedSourceManifestSha256,
        [Parameter(Mandatory)][string]$HostReleaseRoot,
        [Parameter(Mandatory)][string]$ExpectedHostManifestSha256,
        [Parameter(Mandatory)][string]$ExpectedHostPackageSha256,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$SourceCommit,
        [Parameter(Mandatory)][string]$OutputRoot,
        [string]$TargetRuntime = 'win-x64'
    )
    & $script:Policy { Assert-RouterCompositionPlatform }
    foreach ($digest in @($ExpectedSourcePackageSha256, $ExpectedSourceManifestSha256, $ExpectedHostManifestSha256, $ExpectedHostPackageSha256)) {
        if ($digest -cnotmatch '^[0-9a-f]{64}$') { throw 'expected_component_digest_required: four external component digests are required' }
    }
    if ($SourceCommit -cnotmatch '^[0-9a-f]{40}$') { throw 'composition_source_commit_invalid' }
    if ($TargetRuntime -cne 'win-x64') { throw 'composition_target_runtime_unsupported: only win-x64 is composed in this phase' }
    & $script:Policy { param($v) Assert-RouterCompositionVersion $v } $Version

    $paths = & $script:Policy {
        param($s, $h, $o)
        [pscustomobject]@{ source = (Assert-RouterPlainPath $s); host = (Assert-RouterPlainPath $h); output = (Assert-RouterPlainPath $o) }
    } $SourcePackageRoot $HostReleaseRoot $OutputRoot
    if (-not (Test-Path -LiteralPath $paths.output -PathType Container) -or $paths.output -match '(?i)(^|[\\/])\.codex([\\/]|$)') {
        throw 'composition_output_parent_required: an existing isolated output directory is required'
    }
    foreach ($pair in @(@($paths.source, $paths.host), @($paths.source, $paths.output), @($paths.host, $paths.output))) {
        if (& $script:Policy { param($a, $b) Test-RouterPathsOverlap $a $b } $pair[0] $pair[1]) { throw 'composition_paths_overlap: inputs and output must be disjoint' }
    }
    & $script:Policy { param($p) Assert-RouterTrustedExecutor $p } @($paths.source, $paths.host, $paths.output)

    # PR6: external manifest digest (metadata) + external package digest (content).
    $sourceManifest = Join-Path $paths.source 'release-manifest.json'
    if (-not (Test-Path -LiteralPath $sourceManifest -PathType Leaf) -or
        (Get-FileHash -LiteralPath $sourceManifest -Algorithm SHA256).Hash.ToLowerInvariant() -cne $ExpectedSourceManifestSha256) {
        throw 'composition_source_manifest_digest_mismatch: PR6 manifest differs from the external trusted digest'
    }
    $source = & $script:Policy { param($r, $d) Get-RouterVerifiedPackage $r $d } $paths.source $ExpectedSourcePackageSha256
    & $script:Policy { param($r, $v, $c) Assert-RouterCompositionSourceIdentity $r $v $c } $source.release $Version $SourceCommit
    if ((Get-FileHash -LiteralPath $sourceManifest -Algorithm SHA256).Hash.ToLowerInvariant() -cne $ExpectedSourceManifestSha256) {
        throw 'composition_source_manifest_digest_mismatch: PR6 manifest changed during verification'
    }
    # PR9: independent Host verification with external manifest/payload digests.
    $hostRelease = & $script:Policy {
        param($r, $m, $p, $v, $c) Invoke-RouterHostReleaseVerification $r $m $p $v $c
    } $paths.host $ExpectedHostManifestSha256 $ExpectedHostPackageSha256 $Version $SourceCommit

    $final = Join-Path $paths.output ("codex-multimodel-manager-composed-$Version-win-x64-" + $SourceCommit.Substring(0, 8))
    if (Test-Path -LiteralPath $final) { throw 'composition_output_exists: an existing composition is never overwritten or adopted' }
    $stage = Join-Path $paths.output ('.router-composition-stage-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $stage
    # A failed stage is retained, never recursively deleted.
    try {
        foreach ($component in @(@{ root = $paths.source; prefix = 'source'; files = $source.files }, @{ root = $paths.host; prefix = 'router-host'; files = $hostRelease.files })) {
            foreach ($file in $component.files) {
                Copy-RouterCompositionFile (Join-Path $component.root $file.path) (Join-Path (Join-Path $stage $component.prefix) $file.path) ([long]$file.size) ([string]$file.sha256)
            }
        }
        $text = & $script:Policy {
            param($v, $c, $sf, $sm, $sp, $hf, $hm, $hp)
            New-RouterCompositionLedgerText -Version $v -SourceCommit $c -SourceFiles $sf -SourceManifestSha256 $sm -SourcePackageSha256 $sp -HostFiles $hf -HostManifestSha256 $hm -HostPackageSha256 $hp
        } $Version $SourceCommit $source.files $ExpectedSourceManifestSha256 $ExpectedSourcePackageSha256 $hostRelease.files $ExpectedHostManifestSha256 $ExpectedHostPackageSha256
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($text)
        $stream = [IO.FileStream]::new((Join-Path $stage 'release-composition.json'), [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) }
        finally { $stream.Dispose() }
        $digest = & $script:Policy { param($b) Get-RouterBytesSha256 $b } $bytes
        $null = & $script:Policy { param($r, $d) Get-RouterVerifiedComposition $r $d } $stage $digest
        $null = & $script:Policy { param($p) Assert-RouterPlainPath $p } $final
        [IO.Directory]::Move($stage, $final)
        $verified = & $script:Policy { param($r, $d) Get-RouterVerifiedComposition $r $d } $final $digest
        $entry = @($verified.files | Where-Object { $_.path -ceq 'router-host/Router.Host.exe' })[0]
        # The receipt is for the trusted builder to retain externally; it is
        # never written into or beside the package and grants nothing by itself.
        return [pscustomobject]@{
            composition_root = $final; composition_sha256 = $digest; version = $Version; source_commit = $SourceCommit; target_runtime = 'win-x64'
            source_package_sha256 = $ExpectedSourcePackageSha256; source_manifest_sha256 = $ExpectedSourceManifestSha256
            host_manifest_sha256 = $ExpectedHostManifestSha256; host_package_sha256 = $ExpectedHostPackageSha256
            host_entry_sha256 = $entry.sha256; signature = 'none'
        }
    }
    catch { $_.Exception.Data['composition_stage'] = $stage; $_.Exception.Data['composition_root'] = $final; throw }
}

Export-ModuleMember -Function New-RouterReleaseComposition
