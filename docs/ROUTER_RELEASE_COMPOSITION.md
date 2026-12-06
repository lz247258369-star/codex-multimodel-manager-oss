# LR-15 Release Composition

**Release Composition Ledger v1.** This stage composes an already built PR6
source package and an already built PR9 Router Host release into one package
that PR7 can own. It does not build, publish, sign, install by itself, start a
Router Host, write Codex user configuration or call any Provider. PR6, PR8 and
PR9 code and schemas are unchanged; PR7 gains only a private dispatch.

## Layout

```
codex-multimodel-manager-composed-<version>-win-x64-<commit8>/
├── release-composition.json   ledger; the external digest anchors these bytes
├── source/                    byte-identical PR6 package (incl. release-manifest.json)
└── router-host/               byte-identical PR9 release (incl. its manifest)
```

The root holds exactly these three entries. Reserved names
(`router-install-ownership.json`, `router-uninstall-progress.json`,
`router-install-binding.json`), stage directories and any other entry are
refused. The Host stays in its own directory because it resolves
`config/router.defaults.json` and `model-catalog.json` from its own base
directory.

## Ledger

`release-composition.json` is compact UTF-8 JSON without BOM, produced and
re-derived by one canonical serializer. Fields (closed set): `schema_version`
(1), `kind` (`codex-multimodel-manager/release-composition`), `product`,
`version` (three-part numeric), `source_commit` (40 hex), `target_runtime`
(`win-x64`), `components.source` {`root`, `manifest_file`, `manifest_sha256`,
`package_sha256`, `source_dirty`=false}, `components.router_host` {`root`,
`manifest_file`, `manifest_sha256`, `package_sha256`, `deployment_mode`,
`entry_file`, `entry_size`, `entry_sha256`}, `file_count`, `files` (ordinal
sorted `{path, size, sha256}`) and `entries_sha256` (SHA-256 of
`cmm-release-composition-v1\n` plus sorted `path:size:sha256\n` lines). There is
no timestamp, absolute path or host name.

The **composition digest** is the SHA-256 of the ledger file bytes. It is the
only trust anchor: the caller supplies it explicitly; code never reads it from
the package or from a file beside it.

## Roles and trust boundaries

| Role | Rule |
|---|---|
| Trusted builder | Builds PR6 and PR9 from the same clean commit, then composes them with this checkout's own scripts, and keeps the receipt (all digests) in a channel separate from the package. |
| External digest | Passed as a parameter only. Uppercase, short, empty or other-artifact digests are refused. |
| Trusted verifier | The modules in a reviewed checkout's `installer/scripts`. It must not be inside or contain the package, the install target or the stage, its path must have no reparse point, and the PowerShell host it re-launches for PR6 must not come from the package. PR9 verification is imported lazily by absolute path from the same directory and called in module scope. |
| Package | Data only: hashed and parsed, never executed, dot-sourced or imported. |
| Install target | Must not exist, must not be under `.codex`, and is created only by an atomic move of a verified stage. |

## Build

```powershell
& pwsh -NoProfile -File installer/scripts/build-router-release-composition.ps1 `
  -SourcePackageRoot <pr6-package> -ExpectedSourcePackageSha256 <pr6 package_sha256> `
  -ExpectedSourceManifestSha256 <sha256 of pr6 release-manifest.json> `
  -HostReleaseRoot <pr9-release> -ExpectedHostManifestSha256 <pr9 manifest sha256> `
  -ExpectedHostPackageSha256 <pr9 payload sha256> -Version 3.8.0 `
  -SourceCommit <40-hex> -OutputRoot <existing disjoint directory>
```

The builder verifies both inputs independently: PR6 through its own verifier
plus the external manifest digest, and PR9 through its verifier with five
external identities. It requires the same version and commit, a clean PR6 source
and win-x64. It refuses overlapping inputs/output, an existing destination,
reparse points and hard links. It then copies each file into a unique stage,
proving the input and copy identities, writes the ledger, fully re-verifies the
stage, moves it atomically and verifies again. A failed stage is retained and
never cleaned. Verify an existing composition with `-Verify -VerifyTarget <dir>
-ExpectedCompositionSha256 <digest>`. Exit codes: 0 success, 6 refused.

## Installation (PR7)

`Install-RouterOwnedPackage -PackageRoot <composition> -ExpectedPackageSha256
<composition digest>` dispatches by layout, but trust is decided only by the
external digest:

- a root with both ledgers is refused;
- a root with `release-composition.json` is fully verified as a composition;
- anything else goes through the unchanged PR6 path.

Composed files enter the unchanged 9-field ownership record (`package_sha256` is
the composition digest, `managed_config` stays empty) only after verification,
and they are copied and re-hashed in an isolated stage. User files added later
are preserved by removal plans. The exported API is still exactly
`Install-RouterOwnedPackage`, `Get-RouterOwnedRemovalPlan` and
`Uninstall-RouterOwnedPackage`.

PR8 uninstall of a composition is the separate
[uninstall transaction](ROUTER_UNINSTALL_TRANSACTION.md): it re-verifies this
ledger through the trusted composition digest, never takes the PR6-only path,
and requires a trusted guard and a caller-owned trusted digest store. The
[stopped lease](ROUTER_STOPPED_LEASE.md) is not used to delete.

## What is and is not proven

| Level | Proven | Not proven |
|---|---|---|
| Content integrity | Every file's size and SHA-256, an exact file and directory set, no links or aliases | — |
| Manifest metadata | PR6 and PR9 manifest bytes via external digests | Whether the trusted builder recorded true values |
| Git source | Both components claim the same clean commit; the builders enforced HEAD at build time | That the packaged bytes equal that commit's tree |
| Publisher identity | Nothing | No code signing, Authenticode, Sigstore/SLSA or third-party attestation |

Reproducibility: the same complete inputs (identical PR6 and PR9 bytes, version,
commit, runtime, composition tool commit and PowerShell 7 major version) produce
a byte-identical ledger. Rebuilding PR6 changes its `built_at_utc`, and therefore
the composition digest. Cross-machine or recompiled Host byte reproducibility is
not claimed.

## Outstanding

Custom `CODEX_HOME` disjointness (D5), the `InstallationId ↔ InstallRoot ↔ Host
binary ↔ RuntimeDirectory ↔ process` binding and PR8 stopped lease, composition
uninstall (now implemented separately, see above), upgrade/rollback, starting the Host from an installation, code
signing, and end-user first-install verifier bootstrap trust. The ledger
reserves `router-host/Router.Host.exe` entry identity for the later binding.

Validation: `tests/validate-router-release-composition.ps1` (Windows x64 only)
performs one real PR9 publish per run and real PR6 builds. It prints
`COMPOSITION_SUMMARY` and ends with "Router release composition validation
PASSED".
