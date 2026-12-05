# Router stopped lease (LR-15)

**Installation-level stopped lease.** This slice implements the PR8 contract
`IRouterLifecycleGuard.AcquireStopped(installRoot, installationId)` /
`IStoppedRouterLease.AssertStopped()` / `Dispose()` for one **complete, verified
composition installation**. It does not open composition uninstall, does not
stop or kill any process, and does not implement upgrade, rollback or
partial-uninstall recovery.

Files: `installer/scripts/router-stopped-lease.cs` (native lease, compiled into
the same assembly as `router-uninstall-safety.cs`) and
`installer/scripts/router-stopped-lease.psm1` (exports only
`New-RouterStoppedLeaseGuard`).

## What a granted lease means

A lease is granted only when, for the exact `InstallRoot` and `InstallationId`:

1. a **fresh BIND1** verification ([install identity](ROUTER_INSTALL_IDENTITY.md))
   proves the installation, its PR7 ownership ledger, the external composition
   digest and every installed `router-host/` file (size, SHA-256, native identity);
2. the lease holds a native handle on **every** Host file of the ledger, opened
   with `GENERIC_READ | DELETE | FILE_WRITE_DATA`, share mode `0`,
   `OPEN_EXISTING | OPEN_REPARSE_POINT` through the PR8 exclusive open;
3. on each held handle the shared PR8 chain re-proves native identity (equal to
   BIND1's), exact path, no reparse point, link count 1, size and SHA-256;
4. the held ownership ledger (opened read/share-read, never written) still has
   BIND1's bytes and native identity, names this installation id, root and
   composition digest, and lists **exactly** the held Host set (no more, no less);
5. the install root and every Host directory are held without
   `FILE_SHARE_DELETE` (no rename or replacement) and every ancestor is pinned
   attribute-only (identity, path and reparse state re-proven);
6. the Host tree contains nothing but the owned files and directories.

`FILE_WRITE_DATA` is used only as an occupancy proof and is never used to write.
A read/delete-only exclusive open succeeds on a running apphost image; the write
intent fails (`ERROR_SHARING_VIOLATION`) while any image section of the file is
in use or any other handle is open. The lease never writes, truncates, changes
attributes or ACLs, or elevates; insufficient access is refused
(`stopped_lease_access_denied`).

**Approved meaning (PM decision 1).** For a supported installation and the
supported start paths, the held complete set is the current-stop and
start-exclusion evidence: while it is held no Host of this installation can run
through PR10B Start, `Router.Host.exe`, `dotnet Router.Host.dll` or any
`CODEX_HOME`, and no such Host (including one created but not yet publishing an
OwnerRecord) was running when it was granted. It does **not** prove that every
related process exited, does **not** cover arbitrary assembly loading (for
example `Assembly.Load(bytes)` from a pre-existing data mapping) and is **not**
a PR10B graceful-stop proof. A known running Host must first be stopped by the
caller through the PR10B Stop; the lease itself never stops or terminates
anything. OwnerRecords, durable `STOPPED` state, mutex absence, process names
and ports are not used as evidence.

## States

`Acquiring → Held → (Broken) → Disposed`.

- **Held** only after every check above passed and a full re-verification
  succeeded with all handles held. A partial acquisition releases every handle
  it took and grants nothing.
- **AssertStopped** re-runs the full verification (ancestors, directories,
  ledger bytes and identity, every held handle's identity, path, links, reparse
  state, size and SHA-256, the Host tree contents, consumed paths absent).
- **Broken** on any lost condition (for example a hard link created to a held
  file, a file added to the Host tree, a closed handle, a reappeared path). It is
  permanent: every later `AssertStopped` and consumption is refused.
- **Dispose** is idempotent, releases only this lease's handles (a Broken lease
  too), never deletes a file, and a holder process that exits without Dispose
  releases everything through the kernel.

Handle exclusion does not prevent every file-system change: the PoC and the
validator show that a hard link and a new file in a held directory can still be
created. Such changes are detected and break the lease; they are not prevented.

## Handle consumption (PM decision 3)

`WindowsOwnedFile` keeps its public path API and contract. Its path and handle
versions share one internal chain (`VerifyOpen`, `DeleteOpen`): identity, size,
SHA-256 read through the caller's handle (no stream owns the handle), identity
again, `AssertStopped`, then `FileDispositionInfo` (class 4 only; no POSIX or
forced delete). The handle versions are `internal`, so only the lease uses them.

The lease exposes controlled consumption on its own handles:
`SnapshotOwned(relativePath)` and `DeleteOwned(relativePath, size, sha256,
identity)`; the caller's values must equal the lease's verified ledger values.
After the first consumption `IsPartiallyConsumed` is true:
`AssertStopped` then proves only that the **remaining** set is held and consumed
paths have not reappeared, and `AssertCompleteInstallationStopped()` refuses
(`stopped_lease_partially_consumed`). A partially consumed lease is never
evidence for the complete installation.

`router-safe-uninstall.ps1` (the PR8 orchestration) is unchanged and is not
wired to the lease; composition uninstall still fails closed.

## Loading

The lease must be compiled together with the PR8 helper. Import
`router-stopped-lease.psm1` before any module that loads
`router-uninstall-safety.cs` alone; otherwise the import refuses with
`stopped_lease_runtime_unavailable` (start a new session).

## Scope limits (PM decision 2) and deferred work

- Only a complete, verified installation is supported. A missing Host file or a
  partially uninstalled installation is refused (BIND1 refuses it first). No
  progress-receipt recovery interface is added and the PR8 recovery contract is
  unchanged.
- **Deferred to the PR8 composition-uninstall integration task (must be solved
  before uninstall is opened):** PR8 trusted progress receipt and lease
  recovery; exclusion continuity across a whole partial deletion; reappearance of
  deleted files; re-creation of every entry and dependency; coordination of
  normal install, upgrade and restore with an uninstall lease; routing every PR8
  Snapshot, read, progress and delete call through the lease's handles.
  Detecting a reappeared deleted path alone does not prove that a whole
  uninstall has no restart race.
- The lease covers the Host files of the ledger only. Non-Host owned files and
  user files in the install root are neither leased nor changed.
- Same-user threat model unchanged; custom `CODEX_HOME` disjointness (D5) is not
  needed by and not claimed by the lease. Windows x64 only.

Validation: `tests/validate-router-stopped-lease.ps1` (Windows x64; one real PR9
publish, real PR7 installations, real Hosts started through PR10B or directly
and stopped only through the PR10B graceful Stop; nothing is killed and no ACL
is changed). It prints `STOPPED_LEASE_SUMMARY`, `STOPPED_LEASE_CLAIMS` and
`STOPPED_LEASE_DEFERRED` and ends with "Router stopped lease validation PASSED".
