# LR15-BIND2 — Runtime and process identity binding

**Runtime Binding Verification v1.** A read-only check that, at one observed
moment, a **running** Router Host process belongs to one verified installation
and one runtime directory:

```
ExpectedInstallationId + ExpectedCompositionSha256 (external)
  → BIND1 steps 1-7, re-proven now: InstallRoot, PR7 ownership record,
    composition ledger, PR9 verification of the installed router-host/
  → router-host/Router.Host.exe, pinned (no write, rename or delete),
    content = composed entry, native identity = ExpectedHostEntryIdentity
  → the process: handle held, creation time and fingerprint = owner record,
    still running, image currently named exactly that pinned file
  → RuntimeDirectory: pinned, plain local NTFS, kernel identity
    (volume serial + file index), holds that owner record, and the PR10A
    startup gate of exactly that identity is OWNED by that same process
    (kernel owner query; existence of the gate object is not enough)
```

It depends on BIND1 ([install identity](ROUTER_INSTALL_IDENTITY.md)), PR10A
([startup gate](ROUTER_HOST_STARTUP_GATE.md)) and PR10B
([lifecycle controller](ROUTER_HOST_LIFECYCLE.md)). The schema-v1 OwnerRecord,
the PR7 ownership record, the Host, the startup gate, the lifecycle controller
and PR8 are unchanged.

## API

```powershell
Import-Module installer/scripts/router-runtime-binding.psm1
Get-RouterVerifiedRuntimeBinding -CompositionRoot <composition> -InstallRoot <exact install root> `
  -ExpectedCompositionSha256 <external digest> -ExpectedInstallationId <external GUID> `
  -ExpectedHostEntryIdentity <host_entry.file_identity from a BIND1 result taken while the Host was stopped> `
  -CodexHome <explicit, canonical Codex home>
```

All inputs are required and come from the caller's trusted records. The
environment (`CODEX_HOME`) is never consulted. The RuntimeDirectory is
`<CodexHome>\multimodel-manager\local-router\runtime`, the same derivation the
Host and PR10B use.

## Why a second mode is needed, and why it is safe

BIND1 reads every Host file under an **exclusive** handle. Measured on a real
running Host, the .NET runtime keeps its own read handles on the
`Router.*.dll` assemblies, so an exclusive open fails with a sharing
violation (27 of the 33 published files). BIND1 keeps that check unchanged
and still refuses a running Host.

BIND2 does not remove or relax it. It uses a different, documented mode for the
running case:

| Object | BIND2 handle | What it excludes while held |
|---|---|---|
| Every Host file | read, share **read only** | any write, rename or delete |
| Every ancestor directory and the RuntimeDirectory | list-directory read (as PR10A; an attributes-only handle would not enforce sharing), share read/write, **no delete** | renaming or deleting the directory (path replacement); the Host can still publish files inside it |
| The process | limited query + synchronize | reuse of its PID while held |
| PR10A gate | opened for query-state + synchronize only, never waited on | — (the verifier reads the owner; it never acquires, blocks or releases the gate) |

Startup continuity: the anchor is the entry's native identity proven by BIND1
**while the Host was stopped** (exclusive handle). After READY, BIND2 requires
the pinned entry to have that same identity and the process image to be named
that file now. Windows refuses writes and deletes to a mapped image but allows
renames; the image name reported for a process follows a rename. Because the
pinned file cannot be renamed while pinned, "the image is named P" and "P is the
pinned file with identity X" together mean that the process maps X. A
byte-identical replacement (rename away, copy back) has a new identity and is
refused. A process started from an identical copy elsewhere is refused because
its image is not the installation's entry.

The pre-start identity is only an anchor, never a standing credential:
everything else is observed again on each call, and the result is a
point-in-time observation (`observed_at_utc`, `point_in_time = true`).

## Gate ownership, not gate existence

`WindowsRouterStartupGate.Acquire` (PR10A) creates the gate mutex for the Host's
own runtime directory and **owns** it on a dedicated thread for the Host's
whole lifetime (`RouterHostBootstrap` holds it through drain and archive). The
gate object can, however, exist without being owned (any open handle keeps it
alive), and an unowned or foreign-owned object proves nothing about a process.

BIND2 therefore asks the kernel who owns the gate of the RuntimeDirectory's
identity (`NtQueryMutant`: basic state and owner client id; read-only, opened
for `MUTANT_QUERY_STATE | SYNCHRONIZE`) and requires the owner's process id to
equal the bound PID. With the process handle held (no PID reuse), this ties the
bound process to exactly that runtime directory. It refuses:

- an existing but unowned (or abandoned) gate object → `runtime_gate_not_held`;
- a gate owned by any other process, e.g. a second live Host of the same
  installation whose owner record was copied into this directory →
  `runtime_gate_held_by_other_process`;
- any query failure, including an unsupported information class →
  `gate_unverifiable` (fail closed).

`NtQueryMutant` is an ntdll interface. Its owner class is measured on the
supported Windows versions by the validator; if Windows ever stopped providing
it, the binding refuses rather than falling back to existence.

## Checks (all fail closed)

1. Inputs: identity `volume:fileindex` (8+16 lowercase hex), a canonical,
   absolute CodexHome that does not overlap the InstallRoot.
2. BIND1 steps 1-7 (the shared private core of `router-install-identity.psm1`).
3. RuntimeDirectory and every ancestor: plain directories (no reparse point),
   local fixed NTFS, final path equal to the requested path; pinned.
4. Owner record (`router.pid.json`), at least as strict as the Host's own
   `OwnerRecordValidator` and its JSON contract: a UTF-8 JSON object with
   case-sensitive names and no repeated name; required `schema_version`,
   `pid`, `process_fingerprint`, `process_start_ticks`, `host`, `port`,
   `created_at` and `version` with exact JSON types; `schema_version = 1`,
   `pid >= 1`, ticks > 0, fingerprint 64 lowercase hex and equal to
   SHA-256(`pid:ticks`), `host = 127.0.0.1`, `1 <= port <= 65535`,
   `version >= 1`, a parseable `created_at`; the optional
   `owner_user_sid_hash` and `config_generation` must be strings or null. The
   format is unchanged. It is read with full sharing so the Host is never
   blocked, and its bytes are compared again at the end. A historical
   lifecycle state is never consulted.
5. Process: opened (absent, access denied or any error → refused); creation
   time and fingerprint equal the record; still running.
6. Host entry pinned: size and SHA-256 equal the composed entry, single link,
   no reparse point, final path unaliased, identity stable across the hash and
   equal to `ExpectedHostEntryIdentity`. Every other Host file is pinned and
   content-verified the same way.
7. The process image is named exactly the pinned entry.
8. The PR10A gate of the RuntimeDirectory's kernel identity is owned by the
   bound process (see above). The name is derived exactly as `WindowsRouterStartupGate.Acquire` derives it
   (current user SID, volume serial, file index). The installed
   `Router.State.dll` is never loaded: package data is never executed.
9. Final consistency while everything is still held: the owner record bytes
   are unchanged, the gate is still owned by the bound PID, every pinned file
   and directory is still not a reparse point with the same final path
   (sharing does not cover the metadata-write class, and a read-only verifier
   cannot add PR10A's deny entry), the ownership record bytes are unchanged,
   and the process has the same creation time and image. The process's
   liveness is confirmed **last**, immediately before `observed_at_utc` is
   taken. A process that exits at any point is reported as an exit
   (`process_exited_during_verification`), never as a gate or lookup change.

The checks span an interval under held pins and a held process handle, not
one atomic instant: the result reports `verification_started_at_utc` and
`observed_at_utc` and states `atomic_snapshot = false`. Nothing is claimed
about the process after `observed_at_utc`.

## Result

`verified`, `verification_started_at_utc`, `observed_at_utc`,
`point_in_time`, `atomic_snapshot = false`, the installation identities,
`host_entry` and `host_files` (with `file_identity`),
`host_file_check = shared_read_pinned_no_write_no_delete`,
`runtime_directory`, `runtime_directory_identity`, `startup_gate_held`,
`startup_gate_owner_pid`,
`startup_gate_evidence = kernel_mutant_owner_is_bound_process`,
`owner_record_sha256`, `process` (pid, start ticks, fingerprint, image path),
and the explicit non-authority flags `stop_proof`, `lease_granted`,
`uninstall_permitted`, `upgrade_permitted`, `rollback_permitted` and
`execution_permitted`, all `false`.

**A runtime binding is not a stop proof, not a stopped lease and not uninstall,
upgrade, rollback or execution authority.** A historical `STOPPED` state is
never turned into a binding or a stop. Composition uninstall goes through the
separate [uninstall transaction](ROUTER_UNINSTALL_TRANSACTION.md), which does not
consume a binding, and passing a binding result as a lifecycle guard is refused.

## Threat model and limits

- **Same-user model, unchanged.** The owner record and the gate are produced by
  Host processes of the current user. A malicious process running as the same
  user (or an administrator) can create and own a same-named kernel object,
  forge records, or open processes past their DACL (an elevated verifier's
  .NET runtime enables `SeDebugPrivilege` itself); BIND2 does not claim to
  resist it. It prevents accidental and
  stale cross-installation, cross-directory and PID-reuse confusion.
- The process is bound through its **image** (`Router.Host.exe`, the apphost).
  The other Host files are content-verified and pinned at observation time;
  the identity of each assembly mapped inside the process is not proven.
- A binding is valid only for the moment it was observed. A later stopped
  lease, uninstall, upgrade or rollback must observe again under its own
  exclusion. The [stopped lease](ROUTER_STOPPED_LEASE.md) does not consume a
  binding; upgrade and rollback are not implemented.
- Custom `CODEX_HOME` disjointness (**D5**) is **not** complete: BIND2 only
  refuses a CodexHome that overlaps the InstallRoot. Disjointness from other
  installations, roots and user data remains outstanding.
- Windows x64 only. No signature or publisher identity is claimed.

Validation: `tests/validate-router-runtime-binding.ps1` (Windows x64; one real
PR9 publish and real Host starts through PR10B in isolated private Codex homes;
every Host is stopped through the graceful PR10B Stop and none is killed). It
includes two live Hosts of one installation in separate Codex homes, swapped
owner records (always restored), existing-but-unowned and foreign-owned gate
objects, the owner-record field rules, changes during verification, and an
unreadable process checked by a child verifier that has removed
`SeDebugPrivilege` from its own token (`RUNTIME_BINDING_ENV` lines record the
verifier token state). It
prints `RUNTIME_BINDING_SUMMARY` with separate real and unit counts and ends
with "Router runtime binding validation PASSED".
