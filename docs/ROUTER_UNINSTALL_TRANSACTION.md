# Router composition uninstall transaction (LR-15 PR8)

**Composition Uninstall Transaction v1.** This slice opens PR8 uninstall for a
composed installation (PR6 source package + PR9 Host, bound by the
[release composition](ROUTER_RELEASE_COMPOSITION.md)) through a separate,
explicit transaction. It does **not** relax the
[stopped lease](ROUTER_STOPPED_LEASE.md): the lease keeps its states, its single
consumption and its `AssertStopped` contract, and it is never used to delete
during a composition uninstall. The plain PR6 path of
[safe uninstall](ROUTER_SAFE_UNINSTALL.md) is unchanged.

Files: `installer/scripts/router-uninstall-transaction.cs` (compiled into the
same assembly as `router-uninstall-safety.cs` and `router-stopped-lease.cs`),
the entry `WindowsStoppedLeaseGuard.BeginUninstall` in
`router-stopped-lease.cs`, the partial-uninstall verifier in
`router-stopped-lease.psm1`, and the composition branch of
`router-safe-uninstall.ps1`.

## Entry and caller contract

`Uninstall-RouterOwnedPackage` detects a composition (`release-composition.json`
in `PackageRoot`) and routes it to the transaction; it never falls back to the
PR6 path. A composition uninstall requires:

- the trusted composition (`Get-RouterVerifiedComposition`) and the PR7 ledger
  chain, exactly as before;
- a session that loaded the transaction runtime (`router-stopped-lease.psm1`
  imported first); otherwise `composition_uninstall_runtime_unavailable`;
- a guard that implements `IRouterUninstallTransactionGuard`
  (`New-RouterStoppedLeaseGuard` returns one); otherwise
  `composition_uninstall_transaction_guard_required`;
- `-TrustedDigestStore`: an existing, canonical, caller-owned directory outside
  the installation, the package and the executor
  (`composition_uninstall_digest_store_required` / `_invalid` /
  `_inside_untrusted_tree`). `ExpectedProgressSha256` is refused for a
  composition (`composition_uninstall_digest_argument_refused`): the trusted
  digest lives in the store, not in a caller argument;
- `-Execute` and ShouldProcess approval. Without `-Execute`, or with
  `-WhatIf`, the result is a read-only `DryRun` (mode `Fresh` or `Recovery`)
  that authenticates any existing receipt and writes nothing. A declined
  confirmation returns `Declined` and writes nothing.

The transaction is created only by `BeginUninstall` (no public constructor),
is **not** an `IStoppedRouterLease`, exposes no raw handle, and has its own
identity, resources, order, progress, per-entry authorization and states:
`Acquiring → Active → Terminal → Completed`, or `Broken` (permanent), then
`Disposed`.

## Authorization at acquisition (D3, full verification)

- **Fresh**: a fresh BIND1 verification
  ([install identity](ROUTER_INSTALL_IDENTITY.md)) is the claim. The transaction
  opens the progress receipt name exclusively first (it must not exist), then
  pins ancestors (attribute-only), the install root and every owned directory
  (no `FILE_SHARE_DELETE`), opens the ownership ledger and takes its bytes as
  the deletion order, and opens **every** owned file share-0 through the PR8
  exclusive open (`router-host/` files with write intent, so no image section
  can exist). Identity, path, link count, reparse state, size and SHA-256 are
  proven on each held handle and must equal the claim and the ledger.
- **Recovery**: BIND1 refuses a partial installation by design, so recovery
  authenticates the existing receipt against the trusted store (below),
  reconstructs the transaction id, re-runs the trusted composition and the
  PR7 plan over the **original** ownership record from the receipt with exactly
  the absent paths the receipt authorizes (`MissingOwnedPaths`), and re-hashes
  every remaining file. Any other absence is `uninstall_unauthorized_missing`;
  a consumed path that reappeared is `uninstall_reappeared`. Re-created
  same-name files are never accepted.

## Deletion order and the start anchor (T2)

Composition order (PR6 order is unchanged): every non-Host owned file
(ordinal), every `router-host/` file except `Router.Host.dll` (ordinal), the
ownership ledger `router-install-ownership.json`, and finally
`router-host/Router.Host.dll`, **the absolute last actual deletion**.

`Router.Host.dll` is required by every supported start path (PR10B Start, the
apphost, `dotnet Router.Host.dll`, any `CODEX_HOME`). It stays held share-0 with
write intent from acquisition until its own deletion: it is never released and
reopened and never closed early. While it is held no supported start can run
this installation's Host, even after the ledger and every other file were
deleted and even if they were re-created byte-identically (P8).

Three boundaries are distinguished:

1. **Last-delete linearization point**: closing the anchor handle after
   `FileDispositionInfo`. From here the transaction is `Terminal`: it can
   only verify results, complete the receipt, release its own resources and
   return a status. No deletion authority remains.
2. **Receipt completion / result publication**: the final `done` transition
   through the trusted store, then the result.
3. **Resource release**: directory, ancestor and receipt handles.

After the anchor is released **no continued start exclusion is claimed**
(`start_exclusion=ended_when_start_anchor_was_deleted`). A path that carries an
owned name at terminal verification (including a fully re-created Host set) is
**preserved and reported** (`CompletedWithAnomaly`, `reappeared_paths`), never
deleted.

## Per-deletion authorization (D3, graded)

Before each deletion the transaction re-checks: its state, that the sequence
authorizes exactly this entry, the receipt and the trusted record, every
remaining handle (validity, native identity, final path, link count, reparse
state), directory and ancestor identity, that no consumed path reappeared,
that the anchor is still exclusively held, and the exact Host tree. The target
is re-hashed in full (size and SHA-256) on its handle. Before the ledger
deletion every remaining file is re-hashed in full; before the anchor deletion
every other entry must be complete. The authorization runs inside
`WindowsOwnedFile.DeleteOpenAuthorized` immediately before
`FileDispositionInfo` (class 4 only) on the same handle. Nothing is skipped for
performance; the validator records the real timings.

Any failed check breaks the transaction (`uninstall_transaction_broken`):
nothing further is deleted, every handle is released, and the trusted record
and receipt stay as the last durable evidence.

## Progress receipt and the trusted digest store (T1 option B)

The receipt keeps the PR8 schema v1 (`router-uninstall-progress.json`; same
fields). A composition receipt is serialized at a fixed length (trailing JSON
whitespace) so every transition is one positional write; this is a
serialization detail, not a schema change. Sequence `0` is all `ready`;
`2i+1` marks entry `i` `pending`; `2i+2` marks it `done`; the final sequence is
`2n`. The transaction id is the SHA-256 of the sequence-0 receipt.

The store keeps **one** record per installation,
`router-uninstall-<InstallationId>.digest.json`, binding the installation id,
the exact install root, the composition digest, the transaction id, the entry
count, the current sequence and digest, and at most one staged next sequence
and digest. No history, no digest sets, no cross-installation or
cross-transaction digests. The disk receipt never authorizes itself.

Store boundary and write path:

- While a transaction exists, the store directory is pinned without
  `FILE_SHARE_DELETE` (it cannot be renamed or replaced) and its ancestors are
  pinned attribute-only. Their identity, final path and reparse state are
  re-checked before every record read and around every write. Pins are
  released with the transaction's other resources.
- Each write creates a **new** temporary file private to that write
  (`<record>.<random>.tmp`) with `CREATE_NEW`, share 0, write-through, without
  following links. An existing object at that name (an unknown file, a hard
  link, a reparse point or a directory) refuses the write and is never
  opened, truncated, replaced or deleted. No fixed or reusable temporary name
  exists.
- On the held handle the temporary file must be a plain, single-link,
  non-reparse file on the store volume whose final path is exactly its name.
  It is written, flushed, re-checked, renamed over the record **through that
  same handle** (no name is resolved again) and flushed again. The record is
  then read back: it must be the same native file and the same bytes. The
  acknowledgement is the digest of the bytes read back, and the transaction
  re-reads and compares the full record.
- A failed write removes only its own uncommitted temporary file, through its
  own handle. A temporary file left by an interrupted process cannot be proven
  to be this transaction's any more: it is never reused, overwritten or
  deleted, and recovery simply writes under new names.

Every transition: verify current progress and state → build the exact next
receipt → compute both digests → stage next in the store → durable read-back
acknowledgement → write the receipt → `Flush(true)` and re-verify → perform the
authorized action → advance the store to the new digest and retire the old one.
A receiver failure, refusal, digest mismatch or write failure stops before any
further deletion.

### Interrupted transitions

| Exit point | State found | Recovery |
| --- | --- | --- |
| before the initial stage | no record, no receipt | a fresh run starts |
| after the initial stage, before/at the empty receipt | record staged next=0, receipt absent or empty | reused only while current is `-1` |
| after the ack, before the progress write | staged next, receipt still current | the staged digest is retired |
| after the progress write, before the advance | receipt equals staged next | the advance is completed |
| `pending` durable, before the delete | entry present | re-verified in full, then deleted |
| after the delete, before `done` | entry absent | accepted only as that single pending entry |
| anchor deleted, `done` not written | only the anchor absent | no-delete receipt completion only |

Corrupt, torn, unauthenticated, replayed (old record or old receipt) or foreign
(other installation or transaction) records and receipts fail closed. Arbitrary
power-loss recovery is not claimed.

## Concurrency

Reused mechanisms only: directory pins, share-0 file handles, the exclusively
held receipt, PR7's target-must-not-exist rule and its atomic commit. A second
uninstall or recovery is refused while one runs (`uninstall_progress_in_use` or
an exclusive-open refusal); an install into the root is refused while it
exists. After the anchor is released, an install racing into the emptied root
is refused by PR7 because the root still exists (directories are preserved).
No upgrade or rollback is implemented.

## Limits and residual risk

- Windows x64 only; same-user threat model; D5 is not claimed; R-8 unchanged.
- No real user installation was uninstalled; validation uses isolated roots.
- Handle exclusion detects but does not prevent hard links and new files in
  held directories; they break the transaction before the next deletion.
- Re-creation after the anchor deletion is detected and reported, not
  prevented.
- The store is trusted caller state: a same-user process that can write both
  the store and the installation is outside the trust boundary.
- Directories, the completed receipt and the store record are retained. An
  interrupted store write can leave one orphan `*.tmp` file in the store; it
  is reported by its presence only and never removed automatically.

## Validation

`tests/validate-router-composition-uninstall.ps1` (one real PR9 publish, real
PR7 installations, Hosts stopped only through the PR10B graceful Stop; crash
windows use dedicated child test processes that exit by themselves; nothing is
killed and no ACL is changed). It prints `COMPOSITION_UNINSTALL_FEASIBILITY`,
`_TIMING`, `_DIRECTORIES`, `_CLAIMS` and `_SUMMARY`, and is wired into
`tests/validate-repo.ps1`.
