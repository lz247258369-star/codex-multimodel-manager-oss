# Router upgrade and rollback preflight

`Get-RouterUpgradePreflight` in `installer/scripts/router-upgrade-preflight.psm1`
reports whether two releases satisfy the observable conditions for a proposed
change on Windows x64. **No result authorizes a switch.** It issues no lease,
removal plan or progress receipt. It never launches or stops a Host.

## Trusted inputs

Supply the following values from an independent controller with a trusted
copy of the verifier and PowerShell. Obtain both lowercase SHA-256 pins
out of band. A digest copied from a package under inspection cannot establish
trust. The caller must identify the actual external PR8 store and all relevant
homes. A different empty directory cannot establish the absence of a transaction.

| Parameter | Contract |
|---|---|
| `Mode` | Exactly `Upgrade` or `Rollback` |
| `InstallRoot`, `ExpectedInstallationId` | Existing PR7 installation and its external nonempty GUID in D format |
| `CompositionRoot`, `ExpectedCompositionSha256` | Original composition and trusted SHA-256 of its ledger |
| `CandidateRoot`, `ExpectedCandidateSha256` | Independent composition and trusted SHA-256 of its ledger |
| `ExpectedCandidateSourceCommit`, `ExpectedCandidateVersion` | Expected full lowercase Git SHA and canonical three-part release number |
| `TargetRoot` | Absent sibling or other disjoint destination with an existing parent |
| `TrustedDigestStore` | Existing external directory used for this installation by PR8 |
| `CodexHome` | Optional extra isolated home. The Windows profile default and process `CODEX_HOME` remain protected. |

All paths use absolute local Windows spelling on fixed NTFS volumes. Use
canonical names without trailing separators. Preflight checks roots in pairs
with PR7, rejects reserved paths, aliases and reparse points, and pins existing
directories or ancestors with the BIND2 probe. These D5 checks apply only to
the paths in this observation. They do not certify the global D5 requirement.

## Reading the result

The single schema-v1 object contains `mode`, verified `current_version` and
`candidate_version` (null until verified), `current_identity_verified`,
`candidate_identity_verified`, `isolation_verified`, `conflict_check`, `passed`
and a first refusal `reason`. Both identity flags include integrity checks.
A false flag can mean that an earlier refusal prevented the check. No raw
paths, PIDs, hashes, record contents or exception messages are returned.

| Observation | Decision |
|---|---|
| Missing pins, malformed versions or invalid mode | `external_identity_required`, `invalid_version` or `invalid_mode` |
| Unsafe paths or unavailable prerequisites | `isolation_unverified`, `target_parent_missing`, `target_exists` or `digest_store_unavailable` |
| PR8 progress file, installation-specific digest or orphan write | `uninstall_progress_present` or `uninstall_digest_present` |
| Matching Host image, unknown process image, runtime records or startup gate | `host_running`, `host_unverifiable`, `runtime_record_present`, `runtime_gate_held` or `runtime_gate_unowned` |
| Inconclusive conflict or pin checks | `observation_unavailable` |
| BIND1 fails to bind the installation, ownership ledger, files and Host to the trusted original | `current_identity_unverified` |
| Release Composition fails PR6 source, Host, platform, ledger or file verification | `candidate_integrity_unverified` |
| Verified candidate differs from the expected version or source commit | `candidate_identity_mismatch` |
| Equal version or direction inconsistent with mode | `same_version` or `wrong_direction` |
| Verified older target in rollback mode | `rollback_approval_unavailable` until a trusted approval history binds this installation to that exact prior release |
| All checks pass for a higher version | `eligible` and `passed = true` |

Each version component is numeric in 0–65534 with no redundant leading zeros.
For example, 1.10.0 is higher than 1.9.0. A lower version alone cannot qualify
for rollback.

Preflight checks for conflicts before and after verifying both releases. It
only observes runtime record presence and queries the kernel startup gate.
A quiet observation can race with later activity. `stop_proof`, `lease_granted`
and every `*_permitted` field stay false. `revalidation_required` stays true.
A future transaction must independently recheck identities, approvals, isolation,
runtime and progress under its own exclusion before any change. This module
implements no installation, deletion, recovery, repair or rollback operation.

## Regression

Run `pwsh -NoProfile -NonInteractive -File tests/validate-router-upgrade-preflight.ps1`
from the repository root on Windows x64. The validator builds two releases in
a fresh temporary tree, creates isolated PR7 fixtures, supplies synthetic homes
to the private observer and exercises tampering, locked files, path conflicts,
transaction debris and a kernel gate. It compares bytes and timestamps across
observations and never switches versions. The public command has no parameter
for replacing the protected Windows default home.

### R2 assertion completeness

The mode is compared ordinally. Installation IDs must round-trip to the
nonzero hyphenated D form (hex letter case may vary). Surrounding whitespace,
signs and hexadecimal prefixes are invalid. Home paths use ordinal
case-insensitive deduplication so that a linguistically ignorable character
cannot hide a distinct protected path.

The reviewed source of expectations is `tests/upgrade-preflight/required-cases.tsv`.
Maintain it separately from execution output. Each row specifies a unique ID,
scenario, expected observation, reason and literal call line in the validator.
Review the corresponding row whenever a call moves. The 66 existing checks
are joined by 29 mode, identity, isolation, conflict and recovery cases.
An `allow` observation means eligibility only. A `deny` requires the precise
refusal code. A `check` covers a local invariant with no refusal code.

The repository gate checks the source bindings, child exit status and both
streams. It requires one ordered tab-separated PASS row per case with the
actual outcome, reason and source line, followed by one complete newline-ended
summary with two fixture publishes and zero switches. Unexpected stderr,
missing, malformed or surplus records fail the gate. This verifies execution
completeness under a trusted copy of the test code. It cannot attest to an
adversarial replacement of that code.

Run `pwsh -NoProfile -NonInteractive -File tests/validate-router-upgrade-preflight-gate.ps1`
for the separate synthetic transcript tests, including omission of each ID
and subprocess checks. Run the Windows validator above for native evidence.
