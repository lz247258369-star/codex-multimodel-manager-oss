// LR15-STOPPED-LEASE: installation-level stopped lease over verified native handles.
// Compiled together with router-uninstall-safety.cs (one assembly), so it reuses the
// PR8 WindowsOwnedFile verification chain. It never terminates a process, never
// writes, truncates or re-attributes a file, never changes an ACL and never deletes
// anything except through DeleteOwned on its own verified handle.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.Win32.SafeHandles;

namespace CodexManager.Installation
{
    // Input produced from a fresh BIND1 result. It is only a claim: every field is
    // re-proven against the native files and the on-disk ownership ledger before a
    // lease is granted, so an edited object cannot yield a lease for other files.
    public sealed class StoppedLeaseIdentity
    {
        internal readonly string InstallRoot, CompositionSha256, OwnershipSha256, OwnershipIdentity;
        internal readonly Guid InstallationId;
        internal readonly string[] HostPaths, HostSha256, HostIdentities;
        internal readonly long[] HostSizes;

        public StoppedLeaseIdentity(string installRoot, Guid installationId, string compositionSha256,
            string ownershipSha256, string ownershipIdentity, string[] hostPaths, long[] hostSizes,
            string[] hostSha256, string[] hostIdentities)
        {
            if (hostPaths == null || hostSizes == null || hostSha256 == null || hostIdentities == null ||
                hostPaths.Length != hostSizes.Length || hostPaths.Length != hostSha256.Length ||
                hostPaths.Length != hostIdentities.Length)
                throw new ArgumentException("stopped_lease_input_invalid: host file arrays");
            InstallRoot = installRoot; InstallationId = installationId; CompositionSha256 = compositionSha256;
            OwnershipSha256 = ownershipSha256; OwnershipIdentity = ownershipIdentity;
            HostPaths = (string[])hostPaths.Clone(); HostSizes = (long[])hostSizes.Clone();
            HostSha256 = (string[])hostSha256.Clone(); HostIdentities = (string[])hostIdentities.Clone();
        }
    }

    // The trusted lifecycle coordinator PR8 expects. The verifier must perform a
    // fresh BIND1 verification; router-stopped-lease.psm1 binds it to
    // Get-RouterVerifiedInstallIdentity.
    public sealed class WindowsStoppedLeaseGuard : IRouterLifecycleGuard, IRouterUninstallTransactionGuard
    {
        // (compositionRoot, expectedCompositionSha256, installRoot, installationId)
        private readonly Func<string, string, string, Guid, StoppedLeaseIdentity> verifier;
        // LR15-PR8-COMPOSITION-UNINSTALL partial-uninstall identity (PR7 + composition chain):
        // (compositionRoot, expectedCompositionSha256, installRoot, installationId, authenticated
        // original ownership JSON, exact authorized missing set). Null: recovery is refused.
        private readonly Func<string, string, string, Guid, string, string[], bool> recoveryVerifier;
        private readonly string compositionRoot, compositionSha256;

        public WindowsStoppedLeaseGuard(Func<string, string, string, Guid, StoppedLeaseIdentity> verifier,
            string compositionRoot, string expectedCompositionSha256)
            : this(verifier, null, compositionRoot, expectedCompositionSha256) { }

        public WindowsStoppedLeaseGuard(Func<string, string, string, Guid, StoppedLeaseIdentity> verifier,
            Func<string, string, string, Guid, string, string[], bool> recoveryVerifier,
            string compositionRoot, string expectedCompositionSha256)
        {
            if (verifier == null) throw new ArgumentNullException("verifier");
            this.recoveryVerifier = recoveryVerifier;
            if (string.IsNullOrEmpty(compositionRoot)) throw new ArgumentException("stopped_lease_input_invalid: composition root");
            if (expectedCompositionSha256 == null || !Regex.IsMatch(expectedCompositionSha256, "^[0-9a-f]{64}$"))
                throw new ArgumentException("stopped_lease_input_invalid: expected composition digest");
            this.verifier = verifier;
            this.compositionRoot = compositionRoot;
            this.compositionSha256 = expectedCompositionSha256;
        }

        // Every acquisition runs a FRESH identity verification; nothing is cached.
        public IStoppedRouterLease AcquireStopped(string installRoot, Guid installationId)
        {
            StoppedLeaseIdentity identity;
            try { identity = verifier(compositionRoot, compositionSha256, installRoot, installationId); }
            catch (Exception e) { throw new InvalidOperationException("stopped_lease_refused: stopped_lease_identity_unverified: " + e.Message, e); }
            if (identity == null) throw new InvalidOperationException("stopped_lease_refused: stopped_lease_identity_unverified");
            return WindowsStoppedLease.Acquire(identity, installRoot, installationId, compositionSha256);
        }

        // A separate uninstall transaction (never a stopped lease): every call runs a FRESH BIND1
        // (complete installation) or the PR7/composition recovery chain (partial uninstall).
        public WindowsUninstallTransaction BeginUninstall(string installRoot, Guid installationId, string packageSha256, string digestStoreDirectory)
        {
            if (!string.Equals(packageSha256, compositionSha256, StringComparison.Ordinal))
                throw new InvalidOperationException("uninstall_transaction_refused: uninstall_identity_mismatch: package digest differs from the guard's trusted composition");
            Func<StoppedLeaseIdentity> fresh = () => verifier(compositionRoot, compositionSha256, installRoot, installationId);
            Func<string, string[], bool> recovery = null;
            if (recoveryVerifier != null)
                recovery = (ownershipJson, missing) => recoveryVerifier(compositionRoot, compositionSha256, installRoot, installationId, ownershipJson, missing);
            return WindowsUninstallTransaction.Begin(installRoot, installationId, compositionSha256, digestStoreDirectory, fresh, recovery);
        }
    }

    public sealed class WindowsStoppedLease : IStoppedRouterLease
    {
        // GENERIC_READ | DELETE | FILE_WRITE_DATA. The write intent is never used to
        // write: it makes the open fail while any image section of the file exists
        // (a running apphost image or a loaded assembly), which read/delete-only
        // exclusive opens do not detect. Share 0 then keeps every other open out.
        internal const uint HostFileAccess = 0x80010002u;
        private const uint DirectoryAccess = 0x00020081u;   // READ_CONTROL | READ_ATTRIBUTES | LIST_DIRECTORY
        private const uint DirectoryShare = 0x3u;            // READ | WRITE, never DELETE: no rename/replace
        private const uint AncestorAccess = 0x00100080u;     // SYNCHRONIZE | READ_ATTRIBUTES: not share-checked
        private const uint AncestorShare = 0x7u;
        private const uint DirectoryFlags = 0x02200000u;     // BACKUP_SEMANTICS | OPEN_REPARSE_POINT
        private const string HostPrefix = "router-host/";
        private const string OwnershipFile = "router-install-ownership.json";

        [StructLayout(LayoutKind.Sequential)]
        private struct NativeInfo
        {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle file, out NativeInfo info);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetFinalPathNameByHandleW(SafeFileHandle file, StringBuilder path, uint length, uint flags);

        private sealed class Pin { public string Path; public SafeFileHandle Handle; public string Identity; }
        private sealed class Owned
        {
            public string Relative, Full, Sha256, Identity; public long Size;
            public SafeFileHandle Handle; public bool Consumed;
        }

        private readonly object sync = new object();
        private readonly List<Pin> ancestors = new List<Pin>();
        private readonly List<Pin> directories = new List<Pin>();
        private readonly List<Owned> owned = new List<Owned>();
        private Pin ledger;
        private string ledgerSha256 = "";
        private string root = "", hostRoot = "";
        private Guid installationId;
        private const string StateAcquiring = "Acquiring", StateHeld = "Held", StatePartiallyConsumed = "PartiallyConsumed",
            StateBroken = "Broken", StateDisposed = "Disposed";
        private string state = StateAcquiring;
        private string brokenReason = "";

        private WindowsStoppedLease() { }

        public string State { get { lock (sync) return state; } }
        public string BrokenReason { get { lock (sync) return brokenReason; } }
        public string InstallRoot { get { return root; } }
        public Guid InstallationId { get { return installationId; } }
        public int HostFileCount { get { return owned.Count; } }
        public int ConsumedCount { get { lock (sync) { int n = 0; foreach (Owned o in owned) if (o.Consumed) n++; return n; } } }
        // After the first consumption the lease is PartiallyConsumed: it only holds
        // the remaining resources and is no longer stop evidence of any kind.
        public bool IsPartiallyConsumed { get { return ConsumedCount > 0; } }

        private static Exception Refuse(string reason, string detail, Exception inner = null)
        {
            return new InvalidOperationException("stopped_lease_refused: " + reason + (detail.Length > 0 ? ": " + detail : ""), inner);
        }

        private static bool IsSafeRelative(string path)
        {
            if (string.IsNullOrEmpty(path) || !path.StartsWith(HostPrefix, StringComparison.Ordinal) || path.Length == HostPrefix.Length) return false;
            if (path.IndexOf('\\') >= 0 || path.IndexOf(':') >= 0 || path.IndexOf('\0') >= 0) return false;
            foreach (string part in path.Split('/'))
                if (part.Length == 0 || part == "." || part == ".." || part.Trim() != part || part.EndsWith(".", StringComparison.Ordinal)) return false;
            return true;
        }

        private static string FinalPath(SafeFileHandle handle)
        {
            StringBuilder final = new StringBuilder(32768);
            uint length = GetFinalPathNameByHandleW(handle, final, (uint)final.Capacity, 0);
            if (length == 0 || length >= final.Capacity) throw new IOException("final path unavailable");
            string resolved = final.ToString();
            return resolved.StartsWith(@"\\?\", StringComparison.Ordinal) ? resolved.Substring(4) : resolved;
        }

        private static string CheckDirectory(SafeFileHandle handle, string path)
        {
            NativeInfo info;
            if (!GetFileInformationByHandle(handle, out info)) throw new Win32Exception(Marshal.GetLastWin32Error());
            if ((info.Attributes & 0x400u) != 0) throw new IOException("directory is a reparse point: " + path);
            if ((info.Attributes & 0x10u) == 0) throw new IOException("not a directory: " + path);
            if (!string.Equals(FinalPath(handle), path, StringComparison.OrdinalIgnoreCase))
                throw new IOException("directory path replaced or aliased: " + path);
            return info.Volume.ToString("x8") + ":" + info.IndexHigh.ToString("x8") + info.IndexLow.ToString("x8");
        }

        private static Pin PinDirectory(string path, uint access, uint share)
        {
            SafeFileHandle handle = CreateFileW(path, access, share, IntPtr.Zero, 3, DirectoryFlags, IntPtr.Zero);
            if (handle.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error(); handle.Dispose();
                throw Refuse("stopped_lease_directory_unpinnable", path + " (win32 " + error + ")");
            }
            try { return new Pin { Path = path, Handle = handle, Identity = CheckDirectory(handle, path) }; }
            catch (Exception e) { handle.Dispose(); throw Refuse("stopped_lease_directory_unpinnable", e.Message, e); }
        }

        private static string HashHandle(SafeFileHandle handle, out long length)
        {
            using (IncrementalHash hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256))
            {
                byte[] buffer = new byte[81920];
                long offset = 0; int read;
                while ((read = RandomAccess.Read(handle, buffer, offset)) > 0) { hash.AppendData(buffer, 0, read); offset += read; }
                length = offset;
                return Convert.ToHexString(hash.GetHashAndReset()).ToLowerInvariant();
            }
        }

        private static byte[] ReadHandle(SafeFileHandle handle)
        {
            long length = RandomAccess.GetLength(handle);
            if (length > 16 * 1024 * 1024) throw new IOException("ownership ledger too large");
            byte[] bytes = new byte[length];
            long offset = 0;
            while (offset < length)
            {
                int read = RandomAccess.Read(handle, new Span<byte>(bytes, (int)offset, (int)(length - offset)), offset);
                if (read <= 0) throw new IOException("ownership ledger truncated");
                offset += read;
            }
            return bytes;
        }

        internal static WindowsStoppedLease Acquire(StoppedLeaseIdentity identity, string installRoot, Guid expectedInstallationId, string compositionSha256)
        {
            if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows)) throw Refuse("stopped_lease_platform_unsupported", "Windows handle semantics required");
            if (identity == null || installRoot == null) throw Refuse("stopped_lease_input_invalid", "identity and install root required");
            string full;
            try { full = Path.GetFullPath(installRoot); } catch (Exception e) { throw Refuse("stopped_lease_input_invalid", "install root", e); }
            if (!string.Equals(full, installRoot, StringComparison.Ordinal) || full.StartsWith(@"\\", StringComparison.Ordinal) ||
                full.EndsWith(@"\", StringComparison.Ordinal) || string.Equals(Path.GetPathRoot(full), full, StringComparison.OrdinalIgnoreCase))
                throw Refuse("stopped_lease_input_invalid", "install root must be an exact canonical local directory");
            if (!string.Equals(identity.InstallRoot, full, StringComparison.Ordinal)) throw Refuse("stopped_lease_identity_mismatch", "install root");
            if (identity.InstallationId != expectedInstallationId || expectedInstallationId == Guid.Empty) throw Refuse("stopped_lease_identity_mismatch", "installation id");
            if (!string.Equals(identity.CompositionSha256, compositionSha256, StringComparison.Ordinal)) throw Refuse("stopped_lease_identity_mismatch", "composition digest");
            if (identity.OwnershipSha256 == null || !Regex.IsMatch(identity.OwnershipSha256, "^[0-9a-f]{64}$") || string.IsNullOrEmpty(identity.OwnershipIdentity))
                throw Refuse("stopped_lease_input_invalid", "ownership ledger identity");
            if (identity.HostPaths.Length == 0) throw Refuse("stopped_lease_input_invalid", "empty Host file set");

            // Entry points first: a running apphost or a loader holding the entry
            // assembly is refused before anything else is held.
            List<int> order = new List<int>();
            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int exe = -1, dll = -1;
            for (int i = 0; i < identity.HostPaths.Length; i++)
            {
                string p = identity.HostPaths[i];
                if (!IsSafeRelative(p) || !seen.Add(p) || identity.HostSizes[i] < 0 || identity.HostSha256[i] == null ||
                    !Regex.IsMatch(identity.HostSha256[i], "^[0-9a-f]{64}$") || string.IsNullOrEmpty(identity.HostIdentities[i]))
                    throw Refuse("stopped_lease_input_invalid", "Host file entry " + p);
                if (p == HostPrefix + "Router.Host.exe") exe = i;
                if (p == HostPrefix + "Router.Host.dll") dll = i;
            }
            if (exe < 0 || dll < 0) throw Refuse("stopped_lease_input_invalid", "Host entry executable and entry assembly required");
            order.Add(exe); order.Add(dll);
            for (int i = 0; i < identity.HostPaths.Length; i++) if (i != exe && i != dll) order.Add(i);

            WindowsStoppedLease lease = new WindowsStoppedLease();
            lease.root = full; lease.hostRoot = Path.Combine(full, "router-host"); lease.installationId = expectedInstallationId;
            try
            {
                // 1. Ancestors: attribute-only pins (not share-checked, no effect on
                //    other processes); identity and final path are re-proven later.
                for (string a = Path.GetDirectoryName(full); a != null; a = Path.GetDirectoryName(a))
                    lease.ancestors.Add(PinDirectory(a, AncestorAccess, AncestorShare));
                // 2. The install root and the whole Host tree: held without
                //    FILE_SHARE_DELETE, so they cannot be renamed or replaced.
                lease.directories.Add(PinDirectory(full, DirectoryAccess, DirectoryShare));
                SortedSet<string> hostDirs = new SortedSet<string>(StringComparer.OrdinalIgnoreCase);
                hostDirs.Add(lease.hostRoot);
                foreach (string p in identity.HostPaths)
                    for (string d = Path.GetDirectoryName(Path.Combine(full, p.Replace('/', '\\'))); d.Length > lease.hostRoot.Length; d = Path.GetDirectoryName(d))
                        hostDirs.Add(d);
                foreach (string d in hostDirs) lease.directories.Add(PinDirectory(d, DirectoryAccess, DirectoryShare));

                // 3. The ownership ledger: held readable-but-unwritable, re-hashed
                //    and re-parsed through the held handle (never by path).
                string ledgerPath = Path.Combine(full, OwnershipFile);
                SafeFileHandle ledgerHandle = CreateFileW(ledgerPath, 0x80000000u, 0x1u, IntPtr.Zero, 3, 0x00200000u, IntPtr.Zero);
                if (ledgerHandle.IsInvalid) { int error = Marshal.GetLastWin32Error(); ledgerHandle.Dispose(); throw Refuse("stopped_lease_ledger_unavailable", "win32 " + error); }
                lease.ledger = new Pin { Path = ledgerPath, Handle = ledgerHandle };
                lease.ledger.Identity = WindowsOwnedFile.CheckHandle(ledgerHandle, ledgerPath);
                if (lease.ledger.Identity != identity.OwnershipIdentity) throw Refuse("stopped_lease_ledger_mismatch", "ledger native identity changed");
                byte[] ledgerBytes = ReadHandle(ledgerHandle);
                lease.ledgerSha256 = Convert.ToHexString(SHA256.HashData(ledgerBytes)).ToLowerInvariant();
                if (lease.ledgerSha256 != identity.OwnershipSha256) throw Refuse("stopped_lease_ledger_mismatch", "ledger content changed");
                CheckLedger(ledgerBytes, full, expectedInstallationId, compositionSha256, identity);

                // 4. Every Host file: exclusive write-intent handle, then the shared
                //    PR8 chain (identity, path, links, reparse, size, SHA-256) on it.
                foreach (int i in order)
                {
                    string path = Path.Combine(full, identity.HostPaths[i].Replace('/', '\\'));
                    SafeFileHandle handle;
                    try { handle = WindowsOwnedFile.OpenExclusive(path, HostFileAccess); }
                    catch (Win32Exception e)
                    {
                        string reason = e.NativeErrorCode == 32 || e.NativeErrorCode == 33 ? "stopped_lease_host_file_in_use"
                            : e.NativeErrorCode == 5 ? "stopped_lease_access_denied"
                            : e.NativeErrorCode == 2 || e.NativeErrorCode == 3 ? "stopped_lease_host_file_missing" : "stopped_lease_host_file_unopenable";
                        throw Refuse(reason, identity.HostPaths[i] + " (win32 " + e.NativeErrorCode + ")", e);
                    }
                    catch (Exception e) { throw Refuse("stopped_lease_host_file_unopenable", identity.HostPaths[i] + ": " + e.Message, e); }
                    Owned entry = new Owned { Relative = identity.HostPaths[i], Full = path, Size = identity.HostSizes[i], Sha256 = identity.HostSha256[i], Identity = identity.HostIdentities[i], Handle = handle };
                    lease.owned.Add(entry);
                    string actual;
                    try { actual = WindowsOwnedFile.VerifyOpen(handle, path, entry.Size, entry.Sha256); }
                    catch (Exception e) { throw Refuse("stopped_lease_host_file_changed", entry.Relative + ": " + e.Message, e); }
                    if (actual != entry.Identity) throw Refuse("stopped_lease_host_file_changed", entry.Relative + ": native identity differs from BIND1");
                }

                // 5. Complete set and full re-verification under every handle.
                lease.state = StateHeld;
                lease.VerifyCompleteInstallationLocked();
                return lease;
            }
            catch (Exception e)
            {
                lease.ReleaseAll();
                lease.state = StateDisposed;
                if (e.Message.StartsWith("stopped_lease_refused: ", StringComparison.Ordinal)) throw;
                throw Refuse("stopped_lease_verification_failed", e.Message, e);
            }
        }

        private static void CheckLedger(byte[] bytes, string full, Guid id, string compositionSha256, StoppedLeaseIdentity identity)
        {
            using (JsonDocument doc = JsonDocument.Parse(bytes))
            {
                JsonElement r = doc.RootElement;
                if (r.ValueKind != JsonValueKind.Object) throw Refuse("stopped_lease_ledger_mismatch", "ledger root");
                JsonElement v;
                if (!r.TryGetProperty("schema_version", out v) || v.ValueKind != JsonValueKind.Number || v.GetInt32() != 1) throw Refuse("stopped_lease_ledger_mismatch", "schema");
                if (!r.TryGetProperty("installation_id", out v) || v.ValueKind != JsonValueKind.String || v.GetString() != id.ToString("D")) throw Refuse("stopped_lease_ledger_mismatch", "installation id");
                if (!r.TryGetProperty("install_root", out v) || v.ValueKind != JsonValueKind.String || v.GetString() != full) throw Refuse("stopped_lease_ledger_mismatch", "install root");
                if (!r.TryGetProperty("package_sha256", out v) || v.ValueKind != JsonValueKind.String || v.GetString() != compositionSha256) throw Refuse("stopped_lease_ledger_mismatch", "composition digest");
                if (!r.TryGetProperty("files", out v) || v.ValueKind != JsonValueKind.Array) throw Refuse("stopped_lease_ledger_mismatch", "files");
                Dictionary<string, string> ledgerHost = new Dictionary<string, string>(StringComparer.Ordinal);
                foreach (JsonElement f in v.EnumerateArray())
                {
                    JsonElement p, s, h;
                    if (f.ValueKind != JsonValueKind.Object || !f.TryGetProperty("path", out p) || p.ValueKind != JsonValueKind.String ||
                        !f.TryGetProperty("size", out s) || s.ValueKind != JsonValueKind.Number || !f.TryGetProperty("sha256", out h) || h.ValueKind != JsonValueKind.String)
                        throw Refuse("stopped_lease_ledger_mismatch", "file entry");
                    string path = p.GetString();
                    if (!path.StartsWith(HostPrefix, StringComparison.OrdinalIgnoreCase)) continue;
                    if (ledgerHost.ContainsKey(path)) throw Refuse("stopped_lease_ledger_mismatch", "duplicate Host entry");
                    ledgerHost[path] = s.GetInt64().ToString() + ":" + h.GetString();
                }
                // The lease must cover exactly the ledger's Host set: no more, no less.
                if (ledgerHost.Count != identity.HostPaths.Length) throw Refuse("stopped_lease_incomplete_set", "ledger Host set differs from the verified set");
                for (int i = 0; i < identity.HostPaths.Length; i++)
                {
                    string expected;
                    if (!ledgerHost.TryGetValue(identity.HostPaths[i], out expected) || expected != identity.HostSizes[i].ToString() + ":" + identity.HostSha256[i])
                        throw Refuse("stopped_lease_incomplete_set", "ledger Host entry differs: " + identity.HostPaths[i]);
                }
            }
        }

        // Re-verifies every resource the lease still holds (Held or PartiallyConsumed).
        // This alone is NOT stop evidence. Any lost condition breaks the lease permanently.
        private void VerifyHeldResourcesLocked()
        {
            if (state != StateHeld && state != StatePartiallyConsumed)
                throw new InvalidOperationException("stopped_lease_not_held: " + state + (brokenReason.Length > 0 ? " (" + brokenReason + ")" : ""));
            try
            {
                foreach (Pin a in ancestors)
                {
                    if (a.Handle.IsClosed || CheckDirectory(a.Handle, a.Path) != a.Identity) throw new IOException("ancestor changed: " + a.Path);
                    if ((File.GetAttributes(a.Path) & FileAttributes.ReparsePoint) != 0) throw new IOException("ancestor became a reparse point: " + a.Path);
                }
                foreach (Pin d in directories)
                    if (d.Handle.IsClosed || CheckDirectory(d.Handle, d.Path) != d.Identity) throw new IOException("directory changed: " + d.Path);
                if (ledger.Handle.IsClosed || WindowsOwnedFile.CheckHandle(ledger.Handle, ledger.Path) != ledger.Identity) throw new IOException("ownership ledger replaced");
                if (Convert.ToHexString(SHA256.HashData(ReadHandle(ledger.Handle))).ToLowerInvariant() != ledgerSha256) throw new IOException("ownership ledger changed");
                HashSet<string> expectedFiles = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                foreach (Owned o in owned)
                {
                    if (o.Consumed)
                    {
                        if (File.Exists(o.Full) || Directory.Exists(o.Full)) throw new IOException("consumed path reappeared: " + o.Relative);
                        continue;
                    }
                    if (o.Handle.IsClosed || o.Handle.IsInvalid) throw new IOException("lease handle closed: " + o.Relative);
                    if (WindowsOwnedFile.VerifyOpen(o.Handle, o.Full, o.Size, o.Sha256) != o.Identity) throw new IOException("Host file identity changed: " + o.Relative);
                    expectedFiles.Add(o.Full);
                }
                // Nothing may be added to or replaced in the Host tree while held.
                HashSet<string> expectedDirs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                foreach (Pin d in directories) if (d.Path.Length > hostRoot.Length) expectedDirs.Add(d.Path);
                Stack<string> pending = new Stack<string>(); pending.Push(hostRoot);
                while (pending.Count > 0)
                {
                    foreach (FileSystemInfo item in new DirectoryInfo(pending.Pop()).EnumerateFileSystemInfos())
                    {
                        if ((item.Attributes & FileAttributes.ReparsePoint) != 0) throw new IOException("reparse point in Host tree: " + item.FullName);
                        if ((item.Attributes & FileAttributes.Directory) != 0)
                        {
                            if (!expectedDirs.Contains(item.FullName)) throw new IOException("unexpected directory in Host tree: " + item.FullName);
                            pending.Push(item.FullName);
                        }
                        else if (!expectedFiles.Contains(item.FullName)) throw new IOException("unexpected file in Host tree: " + item.FullName);
                    }
                }
            }
            catch (Exception e)
            {
                state = StateBroken;
                brokenReason = e.Message;
                throw new InvalidOperationException("stopped_lease_broken: " + e.Message, e);
            }
        }

        // Complete-installation stop evidence: the lease must still hold the WHOLE
        // verified Host set. A partially consumed lease is refused before anything
        // else, so it can never authorize a PR8 deletion again.
        private void VerifyCompleteInstallationLocked()
        {
            if (state == StatePartiallyConsumed)
                throw new InvalidOperationException("stopped_lease_partially_consumed: the lease no longer holds the complete installation and is not stop evidence");
            if (state != StateHeld)
                throw new InvalidOperationException("stopped_lease_not_held: " + state + (brokenReason.Length > 0 ? " (" + brokenReason + ")" : ""));
            foreach (Owned o in owned)
                if (o.Consumed) throw new InvalidOperationException("stopped_lease_partially_consumed: consumed entry while Held");
            VerifyHeldResourcesLocked();
        }

        // PR8 IStoppedRouterLease contract: complete-installation stop evidence only.
        public void AssertStopped() { lock (sync) VerifyCompleteInstallationLocked(); }

        // Same evidence under an explicit name.
        public void AssertCompleteInstallationStopped() { lock (sync) VerifyCompleteInstallationLocked(); }

        // Resource check only (also after a partial consumption): re-proves the
        // remaining held handles, directories, ledger and that consumed paths have
        // not reappeared. It is NOT stop evidence and authorizes nothing.
        public void VerifyRemainingResourcesHeld() { lock (sync) VerifyHeldResourcesLocked(); }

        private Owned Find(string relativePath)
        {
            foreach (Owned o in owned) if (string.Equals(o.Relative, relativePath, StringComparison.Ordinal)) return o;
            throw new InvalidOperationException("stopped_lease_not_owned: " + relativePath);
        }

        // Controlled consumption: the shared PR8 chain on the handle this lease holds.
        public string SnapshotOwned(string relativePath)
        {
            lock (sync)
            {
                VerifyHeldResourcesLocked();
                Owned o = Find(relativePath);
                if (o.Consumed) throw new InvalidOperationException("stopped_lease_already_consumed: " + relativePath);
                return WindowsOwnedFile.VerifyOpen(o.Handle, o.Full, o.Size, o.Sha256);
            }
        }

        // Deletes ONE owned Host file through the SAME handle the lease holds: no
        // path re-open, no hash or identity skip, AssertStopped (complete set)
        // immediately before FileDispositionInfo. The caller's ledger values must
        // equal the lease's. Only a complete lease can consume, so a second
        // consumption is refused (no multi-file uninstall transaction).
        public void DeleteOwned(string relativePath, long size, string sha256, string expectedIdentity)
        {
            lock (sync)
            {
                VerifyCompleteInstallationLocked();
                Owned o = Find(relativePath);
                if (o.Consumed) throw new InvalidOperationException("stopped_lease_already_consumed: " + relativePath);
                if (size != o.Size || !string.Equals(sha256, o.Sha256, StringComparison.Ordinal) || !string.Equals(expectedIdentity, o.Identity, StringComparison.Ordinal))
                    throw new InvalidOperationException("stopped_lease_consumption_mismatch: " + relativePath);
                try { WindowsOwnedFile.DeleteOpen(o.Handle, o.Full, o.Size, o.Sha256, o.Identity, this); }
                catch (Exception e)
                {
                    if (state == StateHeld) { state = StateBroken; brokenReason = "consumption failed: " + e.Message; }
                    throw new InvalidOperationException("stopped_lease_broken: consumption failed: " + e.Message, e);
                }
                o.Handle.Dispose();
                o.Consumed = true;
                state = StatePartiallyConsumed;
                if (File.Exists(o.Full) || Directory.Exists(o.Full))
                {
                    state = StateBroken; brokenReason = "deletion did not complete: " + relativePath;
                    throw new InvalidOperationException("stopped_lease_broken: " + brokenReason);
                }
            }
        }

        private void ReleaseAll()
        {
            foreach (Owned o in owned) if (o.Handle != null) o.Handle.Dispose();
            if (ledger != null && ledger.Handle != null) ledger.Handle.Dispose();
            foreach (Pin d in directories) d.Handle.Dispose();
            foreach (Pin a in ancestors) a.Handle.Dispose();
        }

        // Releases only this lease's own handles. Never deletes anything: no
        // handle it holds carries a pending delete disposition.
        public void Dispose()
        {
            lock (sync)
            {
                if (state == StateDisposed) return;
                ReleaseAll();
                state = StateDisposed;
            }
        }
    }
}
