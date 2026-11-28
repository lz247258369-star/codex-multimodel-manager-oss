# LR15-COMPOSITION: verified install source dispatch and release composition
# verification. Loaded privately by the ownership module (dot-sourced, like PR8);
# this file only defines functions, so loading it creates no file, process or
# module side effect.
#
# A composed package is DATA. Nothing inside it is ever executed, dot-sourced or
# imported: PR6 verification runs THIS executor's build-release-package.ps1 and
# PR9 verification is imported only from this directory by absolute path. Trust
# comes from the caller's external composition digest alone; no digital
# signature, publisher identity or third-party provenance is claimed.

function Get-RouterBytesSha256([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Test-RouterPathsOverlap([string]$First, [string]$Second) {
    $a = [IO.Path]::GetFullPath($First); $b = [IO.Path]::GetFullPath($Second)
    return ((Test-RouterContainedPath $a $b) -or (Test-RouterContainedPath $b $a))
}

function Assert-RouterCompositionPlatform {
    param(
        [bool]$IsWindowsPlatform = $IsWindows,
        [Runtime.InteropServices.Architecture]$Architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture
    )
    # D3: this phase composes and installs only on Windows x64.
    if (-not $IsWindowsPlatform -or $Architecture -ne [Runtime.InteropServices.Architecture]::X64) {
        throw 'composition_platform_unsupported: release composition requires Windows x64 in this phase'
    }
}

function Assert-RouterTrustedExecutor {
    param([string[]]$UntrustedPaths, [string]$ExecutorRoot = '', [string]$HostProcessPath = '')
    # D4: the verifier must come from an independent location. It may never sit
    # inside (or contain) the package it authenticates or the target it writes,
    # and the PowerShell host it re-launches for PR6 must not come from there.
    if (-not $ExecutorRoot) { $ExecutorRoot = $PSScriptRoot }
    if (-not $HostProcessPath) { $HostProcessPath = (Get-Process -Id $PID).Path }
    $executor = Assert-RouterPlainPath $ExecutorRoot
    $hostProcess = [IO.Path]::GetFullPath($HostProcessPath)
    foreach ($path in @($UntrustedPaths | Where-Object { $_ })) {
        $untrusted = [IO.Path]::GetFullPath($path)
        if (Test-RouterPathsOverlap $executor $untrusted) { throw "verifier_inside_untrusted_tree: $untrusted" }
        if (Test-RouterContainedPath $untrusted $hostProcess) { throw "verifier_host_inside_untrusted_tree: $untrusted" }
    }
}

function Assert-RouterCompositionVersion([string]$Version) {
    if ($Version -cnotmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' -or
        @($Version.Split('.') | Where-Object { [long]$_ -gt 65534 }).Count) { throw 'composition_version_invalid: three-part numeric version required' }
}

function Assert-RouterCompositionSourceIdentity($Release, [string]$Version, [string]$SourceCommit) {
    if ($Release.product -cne 'codex-multimodel-manager') { throw 'composition_source_identity_mismatch: unexpected PR6 product' }
    if ($Release.version -isnot [string] -or $Release.version -cne $Version) { throw 'composition_version_mismatch: PR6 package version differs' }
    if ($Release.source_commit -isnot [string] -or $Release.source_commit -cne $SourceCommit) { throw 'composition_source_commit_mismatch: PR6 package comes from a different commit' }
    # D1: same commit AND a clean source; PR6 records but tolerates a dirty tree.
    if ($null -eq $Release.PSObject.Properties['source_dirty'] -or $Release.source_dirty -isnot [bool] -or $Release.source_dirty) {
        throw 'composition_source_dirty: PR6 package must come from a clean source checkout'
    }
}

function Get-RouterCompositionFileIdentity([string]$Path, [long]$Size, [string]$Sha256) {
    # Native handle check: exact size/hash, no reparse point, no hard link, no
    # path alias. Reuses PR8's read-only Snapshot; never a deletion.
    try { return [CodexManager.Installation.WindowsOwnedFile]::Snapshot([IO.Path]::GetFullPath($Path), $Size, $Sha256) }
    catch { throw "composition_file_identity_refused: ${Path}: $($_.Exception.Message)" }
}

function Get-RouterVerifiedInstallSource([string]$PackageRoot, [string]$ExpectedPackageSha256) {
    $root = Assert-RouterPlainPath $PackageRoot
    Assert-RouterTrustedExecutor @($root)
    $hasRelease = Test-Path -LiteralPath (Join-Path $root 'release-manifest.json')
    $hasComposition = Test-Path -LiteralPath (Join-Path $root 'release-composition.json')
    if ($hasRelease -and $hasComposition) { throw 'install_source_kind_ambiguous: both PR6 and composition ledgers present' }
    # The external digest decides trust; the layout only selects the verifier.
    if ($hasComposition) { return Get-RouterVerifiedComposition -CompositionRoot $root -ExpectedCompositionSha256 $ExpectedPackageSha256 }
    return Get-RouterVerifiedPackage $root $ExpectedPackageSha256
}

function Invoke-RouterHostReleaseVerification {
    param([string]$ReleaseRoot, [string]$ManifestSha256, [string]$PackageSha256, [string]$Version, [string]$SourceCommit)
    # Lazy, absolute-path import of THIS directory's PR9 verifier (never a
    # module resolved by name, never anything shipped inside the package).
    $expected = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'router-host-release.psm1'))
    $hostModule = Import-Module $expected -PassThru
    if (@($hostModule).Count -ne 1 -or -not [string]::Equals([IO.Path]::GetFullPath($hostModule.Path), $expected, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'verifier_module_binding_mismatch'
    }
    $arguments = @{
        ReleaseRoot = $ReleaseRoot; ExpectedManifestSha256 = $ManifestSha256; ExpectedPackageSha256 = $PackageSha256
        ExpectedVersion = $Version; ExpectedSourceCommit = $SourceCommit; ExpectedTargetRuntime = 'win-x64'
    }
    try { return & $hostModule { param($a) Get-VerifiedRouterHostRelease @a } $arguments }
    catch { throw "composition_host_verification_failed: $($_.Exception.Message)" }
}

function New-RouterCompositionLedgerText {
    param(
        [string]$Version, [string]$SourceCommit,
        [object[]]$SourceFiles, [string]$SourceManifestSha256, [string]$SourcePackageSha256,
        [object[]]$HostFiles, [string]$HostManifestSha256, [string]$HostPackageSha256
    )
    # Single canonical serializer for the builder AND the verifier: the
    # verifier re-derives this text from verified components and requires the
    # ledger bytes to be identical. No timestamps, absolute paths or host names.
    $entries = [Collections.Generic.List[object]]::new()
    foreach ($component in @(@{ prefix = 'source/'; files = $SourceFiles }, @{ prefix = 'router-host/'; files = $HostFiles })) {
        foreach ($file in $component.files) {
            $entries.Add([ordered]@{ path = $component.prefix + [string]$file.path; size = [long]$file.size; sha256 = [string]$file.sha256 })
        }
    }
    $items = $entries.ToArray()
    $keys = [string[]]@($items | ForEach-Object { $_.path })
    [Array]::Sort($keys, $items, [StringComparer]::Ordinal)
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $items) {
        Assert-RouterRelativePath $item.path
        if (-not $seen.Add($item.path)) { throw 'composition_path_collision' }
        if ($item.sha256 -cnotmatch '^[0-9a-f]{64}$' -or $item.size -lt 0) { throw 'composition_invalid_file_identity' }
    }
    $entry = @($items | Where-Object { $_.path -ceq 'router-host/Router.Host.exe' })
    if ($entry.Count -ne 1) { throw 'composition_host_entry_missing' }
    $lines = @($items | ForEach-Object { "$($_.path):$($_.size):$($_.sha256)" })
    $entriesSha256 = Get-RouterBytesSha256 ([Text.Encoding]::UTF8.GetBytes("cmm-release-composition-v1`n" + ($lines -join "`n") + "`n"))
    $document = [ordered]@{
        schema_version = 1
        kind = 'codex-multimodel-manager/release-composition'
        product = 'codex-multimodel-manager'
        version = $Version
        source_commit = $SourceCommit
        target_runtime = 'win-x64'
        components = [ordered]@{
            source = [ordered]@{
                root = 'source'; manifest_file = 'source/release-manifest.json'
                manifest_sha256 = $SourceManifestSha256; package_sha256 = $SourcePackageSha256; source_dirty = $false
            }
            router_host = [ordered]@{
                root = 'router-host'; manifest_file = 'router-host/router-host-release-manifest.json'
                manifest_sha256 = $HostManifestSha256; package_sha256 = $HostPackageSha256
                deployment_mode = 'framework-dependent'; entry_file = 'router-host/Router.Host.exe'
                entry_size = [long]$entry[0].size; entry_sha256 = [string]$entry[0].sha256
            }
        }
        file_count = $items.Count
        files = $items
        entries_sha256 = $entriesSha256
    }
    return ($document | ConvertTo-Json -Depth 8 -Compress)
}

function Get-RouterVerifiedComposition {
    param([string]$CompositionRoot, [string]$ExpectedCompositionSha256)
    Assert-RouterCompositionPlatform
    if ($ExpectedCompositionSha256 -cnotmatch '^[0-9a-f]{64}$') { throw 'expected_composition_digest_required' }
    $root = Assert-RouterPlainPath $CompositionRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { throw 'composition_missing' }
    Assert-RouterTrustedExecutor @($root)
    $actualFiles = @(Get-RouterTreeFiles $root)

    $top = [string[]]@(Get-ChildItem -LiteralPath $root -Force | ForEach-Object { $(if ($_.PSIsContainer) { 'd:' } else { 'f:' }) + $_.Name })
    [Array]::Sort($top, [StringComparer]::Ordinal)
    if (($top -join '|') -cne 'd:router-host|d:source|f:release-composition.json') { throw 'composition_unexpected_root_entry' }

    # Read the ledger ONCE: hash these bytes, then parse the same bytes.
    $ledgerPath = Join-Path $root 'release-composition.json'
    $bytes = [IO.File]::ReadAllBytes($ledgerPath)
    if ((Get-RouterBytesSha256 $bytes) -cne $ExpectedCompositionSha256) { throw 'composition_ledger_digest_mismatch: ledger differs from the external trusted digest' }
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { throw 'composition_ledger_not_canonical: byte order mark' }
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    try { $ledger = $text | ConvertFrom-Json } catch { throw 'composition_ledger_invalid_json' }
    Assert-RouterObjectFields $ledger @('schema_version', 'kind', 'product', 'version', 'source_commit', 'target_runtime', 'components', 'file_count', 'files', 'entries_sha256')
    Assert-RouterObjectFields $ledger.components @('source', 'router_host')
    $source = $ledger.components.source; $hostComponent = $ledger.components.router_host
    Assert-RouterObjectFields $source @('root', 'manifest_file', 'manifest_sha256', 'package_sha256', 'source_dirty')
    Assert-RouterObjectFields $hostComponent @('root', 'manifest_file', 'manifest_sha256', 'package_sha256', 'deployment_mode', 'entry_file', 'entry_size', 'entry_sha256')
    foreach ($value in @($ledger.kind, $ledger.product, $ledger.version, $ledger.source_commit, $ledger.target_runtime, $ledger.entries_sha256,
            $source.manifest_sha256, $source.package_sha256, $hostComponent.manifest_sha256, $hostComponent.package_sha256)) {
        if ($value -isnot [string]) { throw 'composition_ledger_identity_invalid: string identity required' }
    }
    if (($ledger.schema_version -isnot [int] -and $ledger.schema_version -isnot [long]) -or $ledger.schema_version -ne 1 -or
        $ledger.kind -cne 'codex-multimodel-manager/release-composition' -or $ledger.product -cne 'codex-multimodel-manager') { throw 'composition_ledger_identity_invalid' }
    Assert-RouterCompositionVersion $ledger.version
    if ($ledger.source_commit -cnotmatch '^[0-9a-f]{40}$') { throw 'composition_ledger_identity_invalid: source_commit' }
    if ($ledger.target_runtime -cne 'win-x64') { throw 'composition_target_runtime_mismatch' }
    foreach ($digest in @($source.manifest_sha256, $source.package_sha256, $hostComponent.manifest_sha256, $hostComponent.package_sha256)) {
        if ($digest -cnotmatch '^[0-9a-f]{64}$') { throw 'composition_ledger_identity_invalid: component digest' }
    }
    if ($source.source_dirty -isnot [bool] -or $source.source_dirty) { throw 'composition_source_dirty' }
    if ($ledger.files -isnot [array] -or $ledger.files.Count -eq 0) { throw 'composition_ledger_identity_invalid: files' }

    # Exact tree: every file and directory on disk is registered; nothing else.
    $expected = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $folded = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $directories = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in @($ledger.files) + @([pscustomobject]@{ path = 'release-composition.json'; size = [long]$bytes.Length; sha256 = $ExpectedCompositionSha256 })) {
        Assert-RouterObjectFields $entry @('path', 'size', 'sha256')
        if ($entry.path -isnot [string] -or $entry.sha256 -isnot [string] -or ($entry.size -isnot [int] -and $entry.size -isnot [long])) { throw 'composition_ledger_identity_invalid: file identity type' }
        Assert-RouterRelativePath $entry.path
        if ($entry.path -cne 'release-composition.json' -and -not ($entry.path.StartsWith('source/', [StringComparison]::Ordinal) -or $entry.path.StartsWith('router-host/', [StringComparison]::Ordinal))) {
            throw "composition_unregistered_component_path: $($entry.path)"
        }
        if (-not $folded.Add($entry.path) -or -not $expected.Add($entry.path)) { throw "composition_path_collision: $($entry.path)" }
        $parts = $entry.path.Split('/')
        for ($i = 1; $i -lt $parts.Count; $i++) { $null = $directories.Add(($parts[0..($i - 1)] -join '/')) }
    }
    $actualFolded = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $actualFiles) {
        $relative = [IO.Path]::GetRelativePath($root, $file).Replace('\', '/')
        if (-not $actualFolded.Add($relative)) { throw "composition_path_collision: $relative" }
        if (-not $expected.Contains($relative)) { throw "composition_unregistered_file: $relative" }
    }
    if ($actualFiles.Count -ne $expected.Count) { throw 'composition_missing_file' }
    foreach ($directory in Get-ChildItem -LiteralPath $root -Directory -Recurse -Force) {
        $relative = [IO.Path]::GetRelativePath($root, $directory.FullName).Replace('\', '/')
        if (-not $directories.Contains($relative)) { throw "composition_unregistered_directory: $relative" }
    }

    # Independent component verification with ledger-anchored identities.
    $sourceManifest = Join-Path $root 'source/release-manifest.json'
    if ((Get-FileHash -LiteralPath $sourceManifest -Algorithm SHA256).Hash.ToLowerInvariant() -cne $source.manifest_sha256) { throw 'composition_source_manifest_digest_mismatch' }
    $sourceVerified = Get-RouterVerifiedPackage (Join-Path $root 'source') $source.package_sha256
    Assert-RouterCompositionSourceIdentity $sourceVerified.release $ledger.version $ledger.source_commit
    if ((Get-FileHash -LiteralPath $sourceManifest -Algorithm SHA256).Hash.ToLowerInvariant() -cne $source.manifest_sha256) { throw 'composition_source_manifest_digest_mismatch' }
    $hostVerified = Invoke-RouterHostReleaseVerification (Join-Path $root 'router-host') $hostComponent.manifest_sha256 $hostComponent.package_sha256 $ledger.version $ledger.source_commit

    $canonical = New-RouterCompositionLedgerText -Version $ledger.version -SourceCommit $ledger.source_commit `
        -SourceFiles $sourceVerified.files -SourceManifestSha256 $source.manifest_sha256 -SourcePackageSha256 $source.package_sha256 `
        -HostFiles $hostVerified.files -HostManifestSha256 $hostComponent.manifest_sha256 -HostPackageSha256 $hostComponent.package_sha256
    if (-not [string]::Equals($canonical, $text, [StringComparison]::Ordinal)) { throw 'composition_ledger_not_canonical: ledger differs from the one derived from the verified components' }

    $files = @(
        foreach ($entry in $ledger.files) {
            $null = Get-RouterCompositionFileIdentity (Join-Path $root $entry.path) ([long]$entry.size) ([string]$entry.sha256)
            [pscustomobject]@{ path = [string]$entry.path; size = [long]$entry.size; sha256 = [string]$entry.sha256 }
        }
    )
    $null = Get-RouterCompositionFileIdentity $ledgerPath ([long]$bytes.Length) $ExpectedCompositionSha256
    $files += [pscustomobject]@{ path = 'release-composition.json'; size = [long]$bytes.Length; sha256 = $ExpectedCompositionSha256 }
    return [pscustomobject]@{
        root = $root
        kind = 'composition'
        release = [pscustomobject]@{ product = 'codex-multimodel-manager'; version = $ledger.version; source_commit = $ledger.source_commit; package_sha256 = $ExpectedCompositionSha256 }
        files = $files
        host_entry = 'router-host/Router.Host.exe'
    }
}
