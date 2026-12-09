# LR15-BIND1 — Trusted installation identity verification

**Install Identity Verification v1.** A read-only check that one installation
and its Host binary belong to one verified release:

```
ExpectedInstallationId (external)
  → InstallRoot (exact canonical spelling)
  → PR7 ownership record (router-install-ownership.json, 9 fields, unchanged)
  → ExpectedCompositionSha256 (external) → LR15 composition ledger
  → installed router-host/Router.Host.exe and every router-host/ file
  → size, SHA-256 and native Windows file identity (volume:file-id)
```

It depends on the LR15 release composition (PR #115). It reuses PR7
`Get-RouterOwnedRemovalPlan`, the composition and PR9 verifiers, and PR8
`WindowsOwnedFile.Snapshot` (read-only). PR6/PR7/PR8/PR9/PR10A/PR10B code,
PR7 exports and the ownership schema are unchanged.

## API

```powershell
Import-Module installer/scripts/router-install-identity.psm1
Get-RouterVerifiedInstallIdentity -CompositionRoot <composition> -InstallRoot <exact install root> `
  -ExpectedCompositionSha256 <external digest> -ExpectedInstallationId <external GUID>
```

All four inputs are required. The digest and installation id must come from a
trusted, externally retained record (the composition build receipt and the PR7
install receipt). They are never read from the package or the installation.

## Checks (all fail closed)

1. The platform is Windows x64; the digest is 64 lowercase hex; the id is not empty.
2. The InstallRoot string equals its canonical full path exactly. 8.3 short
   names, trailing separators, `..` forms and other spellings are refused, not
   normalized. Case variants are refused by the exact ownership comparison.
3. The composition root holds a composition ledger; a PR6-only package is
   refused. It is fully verified against the external digest.
4. PR7 plan verification: the 9-field record, the exact `installation_id`,
   `install_root`, `package_sha256`, `version` and `source_commit`, and every
   owned file's size and hash. No reparse point is allowed anywhere in the
   installation.
5. The ownership record bytes are read before and after, must be identical, and
   are re-checked field by field.
6. The `router-host/` entries in the ownership record must equal the composed
   Host entries exactly. `router-host/Router.Host.exe` is registered exactly
   once and equals the ledger's Host entry identity.
7. The installed `router-host/` must still be exactly the trusted PR9 release
   (no unregistered file or directory).
8. Every Host file and the ownership record pass the native Snapshot: exact
   size and hash under an exclusive handle, no reparse point, no hard link, and
   a final path equal to the requested path. The entry is proven twice and its
   identity must be stable. A competing open handle fails closed.

## Result

A structured object with `verified`, the identities above, `host_entry`,
`host_files` (each with `file_identity`), `preserved_files` (user files outside
`router-host/`, reported and never touched), and the explicit non-authority
flags `stop_proof`, `lease_granted`, `uninstall_permitted` and
`execution_permitted`, all `false`.

**A verified identity is not a stop proof, not a stopped lease and not
uninstall or execution authority.** Composition uninstall needs the separate
[uninstall transaction](ROUTER_UNINSTALL_TRANSACTION.md), which uses a fresh
result of this verification only as its claim and re-proves it under its own
handles; passing an identity result as a lifecycle guard is refused.

## Known limits

- The ownership record is not signed. Trust comes from the external digest and
  id plus exact consistency with the verified composition.
- Identity is content-addressed: a byte-identical composition at another path
  verifies the same installation.
- A byte-identical replacement of `Router.Host.exe` verifies by content but
  reports a new `file_identity`. BIND2 pins that identity for a running Host.
- Because Snapshot needs an exclusive handle, a running Host cannot be
  identity-verified here: the .NET runtime keeps its own read handles on the
  `Router.*.dll` assemblies (measured: 27 of 33 files refuse an exclusive open).
  This check is deliberately kept exclusive; the running case is covered by
  BIND2 ([runtime binding](ROUTER_RUNTIME_BINDING.md)), which takes this
  result's `host_entry.file_identity` from a stopped Host as its anchor.
- The [stopped lease](ROUTER_STOPPED_LEASE.md) reuses a fresh result of this
  verification as its identity claim and re-proves it under its own handles;
  this result alone still grants nothing.
- Custom `CODEX_HOME` disjointness (D5) and upgrade/rollback remain
  outstanding. A partial installation is refused here by design; the uninstall
  transaction authenticates partial-uninstall recovery separately.

Validation: `tests/validate-router-install-identity.ps1` (Windows x64; one real
PR9 publish per run). It prints `INSTALL_IDENTITY_SUMMARY` and ends with
"Router install identity validation PASSED".
