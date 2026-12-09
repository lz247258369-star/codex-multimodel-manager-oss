// LR15-PR8-COMPOSITION-UNINSTALL: explicit uninstall transaction for a composed installation.
// Compiled together with router-uninstall-safety.cs and router-stopped-lease.cs (one assembly).
//
// The transaction is NOT a stopped lease and never stop evidence: it does not implement
// IStoppedRouterLease, it cannot be passed to the PR8 path API, and the stopped lease keeps its
// single-consumption contract unchanged. The transaction carries its own authority:
//   * a trusted identity (fresh BIND1, or an externally authenticated receipt plus the PR7/
//     composition chain for a partial uninstall),
//   * exclusive native handles on every remaining owned file, the ownership ledger, the progress
//     receipt and every owned directory, released only by consuming the entry they hold,
//   * a fixed anchor-last order (router-host/Router.Host.dll is the last file actually deleted),
//   * a progress receipt (PR8 schema v1) whose every version is first recorded in a trusted
//     external digest store outside the installation, durably and read back, before it is written,
//   * a per-entry authorization checked immediately before FileDispositionInfo on the same handle.
// It never terminates a process, never changes an ACL or attribute, never deletes a directory,
// never resolves a path again to delete it, and never deletes a file it does not hold.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.Win32.SafeHandles;

namespace CodexManager.Installation
{
    // A trusted coordinator that can open an uninstall transaction for one composed installation.
    // WindowsStoppedLeaseGuard implements it with fresh BIND1 and the PR7/composition recovery chain.
    public interface IRouterUninstallTransactionGuard
    {
        WindowsUninstallTransaction BeginUninstall(string installRoot, Guid installationId, string packageSha256, string digestStoreDirectory);
    }

    public sealed class WindowsUninstallResult
    {
        public string Status { get; internal set; }
        public string[] DeletedFiles { get; internal set; }
        public string[] RecoveredAbsentFiles { get; internal set; }
        public string[] ReappearedPaths { get; internal set; }
        public string ProgressPath { get; internal set; }
        public string ProgressSha256 { get; internal set; }
        public string TransactionId { get; internal set; }
        public string DigestRecordPath { get; internal set; }
        public int FinalSequence { get; internal set; }
        public long AcquireMilliseconds { get; internal set; }
        public long ExecuteMilliseconds { get; internal set; }
        public long MaxDeleteMilliseconds { get; internal set; }
        public double AverageDeleteMilliseconds { get; internal set; }
        public string StartExclusion { get; internal set; }
    }

    // Read-only view used by dry runs: which mode a real run would take and which owned paths the
    // authenticated receipt allows to be absent. Grants nothing.
    public sealed class WindowsUninstallInspection
    {
        public string Mode { get; internal set; }
        public string OwnershipJson { get; internal set; }
        public string[] MissingPaths { get; internal set; }
        public int Sequence { get; internal set; }
        public string ProgressSha256 { get; internal set; }
    }

    // One record per installation in the caller's trusted store: at most the current and the next
    // receipt digest, bound to the installation, root, package digest and transaction.
    internal sealed class UninstallDigestRecord
    {
        public string InstallationId = "", InstallRoot = "", PackageSha256 = "", TransactionId = "";
        public int EntryCount;
        public int CurrentSequence = -1, NextSequence = -1;
        public string CurrentSha256 = "", NextSha256 = "";
        public UninstallDigestRecord Clone() { return (UninstallDigestRecord)MemberwiseClone(); }
        public bool SameAs(UninstallDigestRecord o)
        {
            return o != null && InstallationId == o.InstallationId && InstallRoot == o.InstallRoot && PackageSha256 == o.PackageSha256 &&
                TransactionId == o.TransactionId && EntryCount == o.EntryCount && CurrentSequence == o.CurrentSequence &&
                NextSequence == o.NextSequence && CurrentSha256 == o.CurrentSha256 && NextSha256 == o.NextSha256;
        }
    }

    // File-based trusted digest store. It lives in a caller-owned directory OUTSIDE the
    // installation (never part of the delete set). While a transaction runs, the store directory is
    // pinned (no FILE_SHARE_DELETE: it cannot be renamed or replaced) and its ancestors are pinned
    // attribute-only; both identities are re-checked around every read and write. Every write goes
    // to a NEW temporary file private to this write (CREATE_NEW: an existing name -- file, hard
    // link, reparse point or directory -- is refused and never opened, truncated or replaced),
    // whose native identity, link count, reparse state, volume and final path are proven on the
    // held handle. It is written through, flushed, renamed over the record BY THAT HANDLE (never by
    // name), flushed again and read back; the record read back must be the same native file and the
    // same bytes. The returned acknowledgement is the digest of the bytes actually read back.
    internal sealed class UninstallDigestStore
    {
        private const string Kind = "codex-multimodel-manager/uninstall-progress-digest";
        private const uint DirectoryAccess = 0x00020081u;   // READ_CONTROL | READ_ATTRIBUTES | LIST_DIRECTORY
        private const uint DirectoryShare = 0x3u;           // never FILE_SHARE_DELETE: no rename/replace
        private const uint AncestorAccess = 0x00100080u;    // attribute-only pin
        private const uint AncestorShare = 0x7u;
        private const uint DirectoryFlags = 0x02200000u;    // BACKUP_SEMANTICS | OPEN_REPARSE_POINT
        internal readonly string Directory;
        private readonly List<string> pinPaths = new List<string>();
        private readonly List<SafeFileHandle> pinHandles = new List<SafeFileHandle>();
        private readonly List<string> pinIdentities = new List<string>();
        private uint volume;
        internal UninstallDigestStore(string directory) { Directory = directory; }

        internal bool Pinned { get { return pinHandles.Count > 0; } }

        // Pins the store directory (first) and every ancestor. Each handle is registered the moment it
        // is opened, so Release() always frees exactly what was taken.
        internal void Pin()
        {
            if (Pinned) throw new InvalidOperationException("digest store already pinned");
            PinOne(Directory, DirectoryAccess, DirectoryShare);
            UninstallNative.NativeInfo info;
            if (!UninstallNative.GetFileInformationByHandle(pinHandles[0], out info)) throw new Win32Exception(Marshal.GetLastWin32Error());
            volume = info.Volume;
            for (string a = Path.GetDirectoryName(Directory); a != null; a = Path.GetDirectoryName(a)) PinOne(a, AncestorAccess, AncestorShare);
        }

        private void PinOne(string path, uint access, uint share)
        {
            SafeFileHandle h = UninstallNative.CreateFileW(path, access, share, IntPtr.Zero, 3, DirectoryFlags, IntPtr.Zero);
            if (h.IsInvalid) { int error = Marshal.GetLastWin32Error(); h.Dispose(); throw new IOException("digest store directory unpinnable: " + path + " (win32 " + error + ")"); }
            pinPaths.Add(path); pinHandles.Add(h); pinIdentities.Add("");
            pinIdentities[pinIdentities.Count - 1] = UninstallNative.CheckDirectory(h, path);
        }

        internal void Release()
        {
            foreach (SafeFileHandle h in pinHandles) h.Dispose();
        }

        // The store directory and its ancestors are still the pinned, non-reparse objects at their paths.
        private void AssertPinned()
        {
            for (int i = 0; i < pinHandles.Count; i++)
                if (pinHandles[i].IsClosed || UninstallNative.CheckDirectory(pinHandles[i], pinPaths[i]) != pinIdentities[i])
                    throw new IOException("digest store boundary changed: " + pinPaths[i]);
        }

        internal string RecordPath(Guid installationId)
        {
            return Path.Combine(Directory, "router-uninstall-" + installationId.ToString("D") + ".digest.json");
        }

        internal static byte[] Serialize(UninstallDigestRecord r)
        {
            using (MemoryStream m = new MemoryStream())
            {
                using (Utf8JsonWriter w = new Utf8JsonWriter(m))
                {
                    w.WriteStartObject();
                    w.WriteNumber("schema_version", 1);
                    w.WriteString("kind", Kind);
                    w.WriteString("installation_id", r.InstallationId);
                    w.WriteString("install_root", r.InstallRoot);
                    w.WriteString("package_sha256", r.PackageSha256);
                    w.WriteString("transaction_id", r.TransactionId);
                    w.WriteNumber("entry_count", r.EntryCount);
                    w.WriteNumber("current_sequence", r.CurrentSequence);
                    w.WriteString("current_sha256", r.CurrentSha256);
                    w.WriteNumber("next_sequence", r.NextSequence);
                    w.WriteString("next_sha256", r.NextSha256);
                    w.WriteEndObject();
                }
                return m.ToArray();
            }
        }

        internal static UninstallDigestRecord Parse(byte[] bytes)
        {
            UninstallDigestRecord r = new UninstallDigestRecord();
            using (JsonDocument doc = JsonDocument.Parse(bytes))
            {
                JsonElement e = doc.RootElement;
                if (e.ValueKind != JsonValueKind.Object) throw new InvalidDataException("digest record root");
                string[] names = { "schema_version", "kind", "installation_id", "install_root", "package_sha256", "transaction_id", "entry_count", "current_sequence", "current_sha256", "next_sequence", "next_sha256" };
                int count = 0;
                foreach (JsonProperty p in e.EnumerateObject())
                {
                    if (Array.IndexOf(names, p.Name) < 0) throw new InvalidDataException("digest record field " + p.Name);
                    count++;
                }
                if (count != names.Length) throw new InvalidDataException("digest record fields");
                if (e.GetProperty("schema_version").ValueKind != JsonValueKind.Number || e.GetProperty("schema_version").GetInt32() != 1 ||
                    e.GetProperty("kind").ValueKind != JsonValueKind.String || e.GetProperty("kind").GetString() != Kind) throw new InvalidDataException("digest record kind");
                r.InstallationId = Str(e, "installation_id"); r.InstallRoot = Str(e, "install_root"); r.PackageSha256 = Str(e, "package_sha256");
                r.TransactionId = Str(e, "transaction_id"); r.CurrentSha256 = Str(e, "current_sha256"); r.NextSha256 = Str(e, "next_sha256");
                r.EntryCount = Int(e, "entry_count"); r.CurrentSequence = Int(e, "current_sequence"); r.NextSequence = Int(e, "next_sequence");
            }
            return r;
        }
        private static string Str(JsonElement e, string n) { JsonElement v = e.GetProperty(n); if (v.ValueKind != JsonValueKind.String) throw new InvalidDataException("digest record " + n); return v.GetString(); }
        private static int Int(JsonElement e, string n) { JsonElement v = e.GetProperty(n); if (v.ValueKind != JsonValueKind.Number) throw new InvalidDataException("digest record " + n); return v.GetInt32(); }

        // null when no record exists. A record that exists but cannot be read or parsed fails closed.
        internal UninstallDigestRecord Read(Guid installationId)
        {
            string path = RecordPath(installationId);
            if (Pinned) AssertPinned();
            if (!File.Exists(path) && !System.IO.Directory.Exists(path)) return null;
            string identity;
            return Parse(UninstallNative.ReadSmallFile(path, out identity));
        }

        internal string Persist(Guid installationId, UninstallDigestRecord r)
        {
            if (!Pinned) throw new InvalidOperationException("digest store is not pinned by a transaction");
            int seq = r.NextSequence >= 0 ? r.NextSequence : r.CurrentSequence;
            string path = RecordPath(installationId);
            // A fresh name per write: never a fixed or reusable temporary path.
            string temp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            byte[] bytes = Serialize(r);
            WindowsUninstallTransaction.Hook("store.before_persist", seq, "");
            AssertPinned();
            string committed = UninstallNative.CreateWriteCommit(temp, path, bytes, volume, seq);
            AssertPinned();
            string identity;
            byte[] back = UninstallNative.ReadSmallFile(path, out identity);
            if (!UninstallNative.BytesEqual(back, bytes)) throw new IOException("digest_store_unconfirmed: record read back differs");
            if (identity != committed) throw new IOException("digest_store_unconfirmed: the record read back is not the file this write committed");
            WindowsUninstallTransaction.Hook("store.after_persist", seq, "");
            return UninstallNative.Sha256(back);
        }
    }

    internal static class UninstallNative
    {
        [StructLayout(LayoutKind.Sequential)]
        internal struct NativeInfo
        {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        internal static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool GetFileInformationByHandle(SafeFileHandle file, out NativeInfo info);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        internal static extern uint GetFinalPathNameByHandleW(SafeFileHandle file, StringBuilder path, uint length, uint flags);
        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool FlushFileBuffers(SafeFileHandle file);

        internal static string Sha256(byte[] bytes) { return Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant(); }
        internal static bool BytesEqual(byte[] a, byte[] b) { return a.Length == b.Length && CryptographicOperations.FixedTimeEquals(a, b); }

        internal static string FinalPath(SafeFileHandle handle)
        {
            StringBuilder final = new StringBuilder(32768);
            uint length = GetFinalPathNameByHandleW(handle, final, (uint)final.Capacity, 0);
            if (length == 0 || length >= final.Capacity) throw new IOException("final path unavailable");
            string resolved = final.ToString();
            return resolved.StartsWith(@"\\?\", StringComparison.Ordinal) ? resolved.Substring(4) : resolved;
        }

        internal static string Identity(NativeInfo info)
        {
            return info.Volume.ToString("x8") + ":" + info.IndexHigh.ToString("x8") + info.IndexLow.ToString("x8");
        }

        internal static string CheckDirectory(SafeFileHandle handle, string path)
        {
            NativeInfo info;
            if (!GetFileInformationByHandle(handle, out info)) throw new Win32Exception(Marshal.GetLastWin32Error());
            if ((info.Attributes & 0x400u) != 0) throw new IOException("directory is a reparse point: " + path);
            if ((info.Attributes & 0x10u) == 0) throw new IOException("not a directory: " + path);
            if (!string.Equals(FinalPath(handle), path, StringComparison.OrdinalIgnoreCase)) throw new IOException("directory path replaced or aliased: " + path);
            return Identity(info);
        }

        // Identity of whatever now carries a path name, observed without blocking anyone.
        internal static string ObserveIdentity(string path)
        {
            using (SafeFileHandle h = CreateFileW(path, 0x00100080u, 7, IntPtr.Zero, 3, 0x02200000u, IntPtr.Zero))
            {
                NativeInfo info;
                if (h.IsInvalid || !GetFileInformationByHandle(h, out info)) return "";
                return Identity(info);
            }
        }

        internal static byte[] ReadHandle(SafeFileHandle handle, long limit)
        {
            long length = RandomAccess.GetLength(handle);
            if (length > limit) throw new IOException("file too large");
            byte[] bytes = new byte[length];
            long offset = 0;
            while (offset < length)
            {
                int read = RandomAccess.Read(handle, new Span<byte>(bytes, (int)offset, (int)(length - offset)), offset);
                if (read <= 0) throw new IOException("file truncated while read");
                offset += read;
            }
            return bytes;
        }

        internal static byte[] ReadSmallFile(string path, out string identity)
        {
            // Plain read of a small trusted-store file: no link is followed, a hard link is refused.
            using (SafeFileHandle h = CreateFileW(path, 0x80000000u, 1, IntPtr.Zero, 3, 0x00200000u, IntPtr.Zero))
            {
                if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
                NativeInfo info;
                if (!GetFileInformationByHandle(h, out info)) throw new Win32Exception(Marshal.GetLastWin32Error());
                if ((info.Attributes & (0x400u | 0x10u)) != 0 || info.Links != 1) throw new IOException("digest record is a link, directory or hard link");
                identity = Identity(info);
                return ReadHandle(h, 1024 * 1024);
            }
        }

        // Proves on a held handle that it is a plain, single-link, non-reparse file on the store
        // volume whose final path is exactly the expected path.
        private static string CheckStoreFile(SafeFileHandle h, string expectedPath, uint expectedVolume)
        {
            NativeInfo info;
            if (!GetFileInformationByHandle(h, out info)) throw new Win32Exception(Marshal.GetLastWin32Error());
            if ((info.Attributes & (0x400u | 0x10u)) != 0) throw new IOException("digest store temporary file is a link or directory");
            if (info.Links != 1) throw new IOException("digest store temporary file has another hard link");
            if (info.Volume != expectedVolume) throw new IOException("digest store temporary file is outside the store volume");
            if (!string.Equals(FinalPath(h), expectedPath, StringComparison.OrdinalIgnoreCase)) throw new IOException("digest store temporary file path replaced or aliased");
            return Identity(info);
        }

        // One durable record write. Returns the native identity of the committed record.
        internal static string CreateWriteCommit(string temp, string path, byte[] bytes, uint storeVolume, int sequence)
        {
            WindowsUninstallTransaction.Hook("store.temp_create", sequence, temp);
            // CREATE_NEW, write-through, no sharing, never follows a link: any existing object at this
            // name (an unknown file, a hard link, a reparse point, a directory) refuses the write and is
            // left exactly as it is.
            SafeFileHandle h = CreateFileW(temp, 0xC0010000u, 0, IntPtr.Zero, 1, 0x80000000u | 0x00200000u, IntPtr.Zero);
            if (h.IsInvalid) { int error = Marshal.GetLastWin32Error(); h.Dispose(); throw new Win32Exception(error, "digest store write refused: the temporary name is not new (win32 " + error + ")"); }
            bool renamed = false;
            string identity = "";
            try
            {
                identity = CheckStoreFile(h, temp, storeVolume);
                RandomAccess.Write(h, new ReadOnlySpan<byte>(bytes), 0);
                if (RandomAccess.GetLength(h) != bytes.Length) throw new IOException("digest store write incomplete");
                if (!FlushFileBuffers(h)) throw new Win32Exception(Marshal.GetLastWin32Error());
                WindowsUninstallTransaction.Hook("store.temp_written", sequence, temp);
                if (CheckStoreFile(h, temp, storeVolume) != identity) throw new IOException("digest store temporary file identity changed");
                // Atomic replace of the record by THIS handle: the file that was proven is the file that
                // becomes the record; no name is resolved again.
                RenameOpen(h, path);
                renamed = true;
                if (!FlushFileBuffers(h)) throw new Win32Exception(Marshal.GetLastWin32Error());
                if (CheckStoreFile(h, path, storeVolume) != identity) throw new IOException("digest store commit could not be confirmed");
                return identity;
            }
            finally
            {
                // Only this write's own uncommitted temporary file (created new and held exclusively) is
                // removed, through its own handle. Nothing else in the store is ever deleted.
                if (!renamed && identity.Length > 0) { try { DispositionOpen(h); } catch { } }
                h.Dispose();
            }
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle file, int infoClass, IntPtr info, uint size);

        private static void RenameOpen(SafeFileHandle h, string target)
        {
            // FILE_RENAME_INFO (x64): BOOLEAN ReplaceIfExists @0, HANDLE RootDirectory @8,
            // DWORD FileNameLength @16, WCHAR FileName[] @20.
            byte[] name = Encoding.Unicode.GetBytes(target);
            int size = 20 + name.Length + 2;
            IntPtr buffer = Marshal.AllocHGlobal(size);
            try
            {
                for (int i = 0; i < size; i++) Marshal.WriteByte(buffer, i, 0);
                Marshal.WriteByte(buffer, 0, 1);
                Marshal.WriteInt32(buffer, 16, name.Length);
                Marshal.Copy(name, 0, buffer + 20, name.Length);
                if (!SetFileInformationByHandle(h, 3, buffer, (uint)size)) throw new Win32Exception(Marshal.GetLastWin32Error(), "digest store commit refused");
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        private static void DispositionOpen(SafeFileHandle h)
        {
            IntPtr buffer = Marshal.AllocHGlobal(4);
            try
            {
                Marshal.WriteInt32(buffer, 0, 1);
                if (!SetFileInformationByHandle(h, 4, buffer, 4)) throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }
    }

    public sealed class WindowsUninstallTransaction : IDisposable
    {
        internal const string HostPrefix = "router-host/";
        internal const string AnchorPath = "router-host/Router.Host.dll";
        internal const string EntryExecutable = "router-host/Router.Host.exe";
        internal const string OwnershipFile = "router-install-ownership.json";
        internal const string ProgressFile = "router-uninstall-progress.json";
        private const uint OwnedFileAccess = 0x80010000u;   // GENERIC_READ | DELETE
        private const uint ReceiptAccess = 0xC0000000u;     // GENERIC_READ | GENERIC_WRITE
        private const uint DirectoryAccess = 0x00020081u;   // READ_CONTROL | READ_ATTRIBUTES | LIST_DIRECTORY
        private const uint DirectoryShare = 0x3u;           // never FILE_SHARE_DELETE: no rename/replace
        private const uint AncestorAccess = 0x00100080u;    // attribute-only pin
        private const uint AncestorShare = 0x7u;
        private const uint DirectoryFlags = 0x02200000u;    // BACKUP_SEMANTICS | OPEN_REPARSE_POINT

        // Test-only synchronization / fault point. Reflection only; null in production.
        internal static Action<string> TestHook = null;
        internal static void Hook(string point, int sequence, string path)
        {
            Action<string> hook = TestHook;
            if (hook != null) hook(point + "|" + sequence + "|" + path);
        }

        private sealed class Pin { public string Path; public SafeFileHandle Handle; public string Identity; }
        private sealed class Entry
        {
            public int Index; public string Relative, Full, Sha256, Identity = ""; public long Size;
            public bool IsHost, IsLedger, IsAnchor;
            public SafeFileHandle Handle; public bool Consumed;
        }

        private const string StateAcquiring = "Acquiring", StateActive = "Active", StateTerminal = "Terminal",
            StateCompleted = "Completed", StateBroken = "Broken", StateDisposed = "Disposed";
        private readonly object sync = new object();
        private string state = StateAcquiring, brokenReason = "";
        private string root = "", hostRoot = "", progressPath = "", packageSha256 = "", ownershipJson = "", ownershipSha256 = "";
        private Guid installationId;
        private readonly List<Pin> ancestors = new List<Pin>();
        private readonly List<Pin> directories = new List<Pin>();
        private readonly List<Entry> entries = new List<Entry>();
        private Pin receipt;
        private UninstallDigestStore store;
        private UninstallDigestRecord record;
        private bool fresh, advancePending;
        private int sequence = -1, padLength;
        private string currentSha = "", transactionId = "";
        private long acquireMilliseconds;
        private readonly List<string> recoveredAbsent = new List<string>();

        private WindowsUninstallTransaction() { }

        public string State { get { lock (sync) return state; } }
        public string BrokenReason { get { lock (sync) return brokenReason; } }
        public string Mode { get { return fresh ? "Fresh" : "Recovery"; } }
        public string InstallRoot { get { return root; } }
        public Guid InstallationId { get { return installationId; } }
        public int EntryCount { get { return entries.Count; } }
        public int Sequence { get { lock (sync) return sequence; } }
        public string[] Order { get { List<string> o = new List<string>(); foreach (Entry e in entries) o.Add(e.Relative); return o.ToArray(); } }
        public int HeldFileCount { get { lock (sync) { int n = 0; foreach (Entry e in entries) if (!e.Consumed && e.Handle != null && !e.Handle.IsClosed) n++; return n; } } }

        private static Exception Refuse(string reason, string detail, Exception inner = null)
        {
            return new InvalidOperationException("uninstall_transaction_refused: " + reason + (detail.Length > 0 ? ": " + detail : ""), inner);
        }

        internal static bool IsSafeRelative(string path)
        {
            if (string.IsNullOrEmpty(path) || path.IndexOf('\\') >= 0 || path.IndexOf(':') >= 0 || path.IndexOf('\0') >= 0 || path.StartsWith("/", StringComparison.Ordinal)) return false;
            foreach (string part in path.Split('/'))
                if (part.Length == 0 || part == "." || part == ".." || part.Trim() != part || part.EndsWith(".", StringComparison.Ordinal)) return false;
            return true;
        }

        private static bool Contains(string outer, string inner)
        {
            string a = outer.TrimEnd('\\') + "\\";
            return string.Equals(outer, inner, StringComparison.OrdinalIgnoreCase) || inner.StartsWith(a, StringComparison.OrdinalIgnoreCase);
        }

        private static string CanonicalDirectory(string path, string what)
        {
            string full;
            try { full = Path.GetFullPath(path); } catch (Exception e) { throw Refuse("uninstall_input_invalid", what, e); }
            if (!string.Equals(full, path, StringComparison.Ordinal) || full.StartsWith(@"\\", StringComparison.Ordinal) ||
                full.EndsWith(@"\", StringComparison.Ordinal) || string.Equals(Path.GetPathRoot(full), full, StringComparison.OrdinalIgnoreCase))
                throw Refuse("uninstall_input_invalid", what + " must be an exact canonical local directory");
            if (!Directory.Exists(full)) throw Refuse("uninstall_input_invalid", what + " missing");
            for (string c = full; c != null; c = Path.GetDirectoryName(c))
                if ((File.GetAttributes(c) & FileAttributes.ReparsePoint) != 0) throw Refuse("uninstall_input_invalid", what + " passes through a link");
            return full;
        }

        // ---- receipt (PR8 progress schema v1, unchanged fields) -----------------------------------
        private static string StateAt(int index, int seq)
        {
            int k = seq / 2;
            if (index < k) return "done";
            if (index == k && seq % 2 == 1) return "pending";
            return "ready";
        }

        private byte[] Receipt(int seq, bool pad)
        {
            byte[] compact;
            using (MemoryStream m = new MemoryStream())
            {
                using (Utf8JsonWriter w = new Utf8JsonWriter(m))
                {
                    w.WriteStartObject();
                    w.WriteNumber("schema_version", 1);
                    w.WriteString("install_root", root);
                    w.WriteString("installation_id", installationId.ToString("D"));
                    w.WriteString("package_sha256", packageSha256);
                    w.WriteString("ownership_json", ownershipJson);
                    w.WriteString("ownership_sha256", ownershipSha256);
                    w.WriteStartArray("entries");
                    foreach (Entry e in entries)
                    {
                        w.WriteStartObject();
                        w.WriteString("path", e.Relative);
                        w.WriteString("state", StateAt(e.Index, seq));
                        w.WriteString("identity", e.Identity);
                        w.WriteEndObject();
                    }
                    w.WriteEndArray();
                    w.WriteEndObject();
                }
                compact = m.ToArray();
            }
            if (!pad) return compact;
            // Every version has the same length (trailing JSON whitespace), so each transition is one
            // positional write of the whole record: no truncation window exists between versions.
            if (compact.Length > padLength) throw new InvalidOperationException("receipt exceeds its fixed length");
            byte[] padded = new byte[padLength];
            Buffer.BlockCopy(compact, 0, padded, 0, compact.Length);
            for (int i = compact.Length; i < padLength; i++) padded[i] = 0x20;
            return padded;
        }

        // ---- ownership ledger (PR7 schema v1) -> fixed anchor-last order -----------------------------
        private void BuildOrder(string ledgerText)
        {
            List<Entry> nonHost = new List<Entry>(), host = new List<Entry>();
            Entry anchor = null;
            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            bool exe = false;
            using (JsonDocument doc = JsonDocument.Parse(ledgerText))
            {
                JsonElement r = doc.RootElement, v;
                if (r.ValueKind != JsonValueKind.Object) throw Refuse("uninstall_ledger_mismatch", "ledger root");
                if (!r.TryGetProperty("schema_version", out v) || v.ValueKind != JsonValueKind.Number || v.GetInt32() != 1) throw Refuse("uninstall_ledger_mismatch", "schema");
                if (!r.TryGetProperty("installation_id", out v) || v.ValueKind != JsonValueKind.String || v.GetString() != installationId.ToString("D")) throw Refuse("uninstall_ledger_mismatch", "installation id");
                if (!r.TryGetProperty("install_root", out v) || v.ValueKind != JsonValueKind.String || v.GetString() != root) throw Refuse("uninstall_ledger_mismatch", "install root");
                if (!r.TryGetProperty("package_sha256", out v) || v.ValueKind != JsonValueKind.String || v.GetString() != packageSha256) throw Refuse("uninstall_ledger_mismatch", "package digest");
                if (!r.TryGetProperty("files", out v) || v.ValueKind != JsonValueKind.Array) throw Refuse("uninstall_ledger_mismatch", "files");
                foreach (JsonElement f in v.EnumerateArray())
                {
                    JsonElement p, s, h;
                    if (f.ValueKind != JsonValueKind.Object || !f.TryGetProperty("path", out p) || p.ValueKind != JsonValueKind.String ||
                        !f.TryGetProperty("size", out s) || s.ValueKind != JsonValueKind.Number || !f.TryGetProperty("sha256", out h) || h.ValueKind != JsonValueKind.String)
                        throw Refuse("uninstall_ledger_mismatch", "file entry");
                    string path = p.GetString();
                    if (!IsSafeRelative(path) || !seen.Add(path) || string.Equals(path, OwnershipFile, StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(path, ProgressFile, StringComparison.OrdinalIgnoreCase) || s.GetInt64() < 0 || !Regex.IsMatch(h.GetString(), "^[0-9a-f]{64}$"))
                        throw Refuse("uninstall_ledger_mismatch", "unsafe or duplicate owned path " + path);
                    Entry e = new Entry { Relative = path, Size = s.GetInt64(), Sha256 = h.GetString(), Full = Path.Combine(root, path.Replace('/', '\\')) };
                    e.IsHost = path.StartsWith(HostPrefix, StringComparison.Ordinal);
                    if (!e.IsHost && path.StartsWith(HostPrefix, StringComparison.OrdinalIgnoreCase)) throw Refuse("uninstall_ledger_mismatch", "case-variant Host path " + path);
                    if (path == AnchorPath) { e.IsAnchor = true; anchor = e; }
                    else if (e.IsHost) host.Add(e);
                    else nonHost.Add(e);
                    if (path == EntryExecutable) exe = true;
                }
            }
            if (anchor == null || !exe) throw Refuse("uninstall_ledger_mismatch", "Host entry executable and entry assembly required");
            nonHost.Sort((a, b) => string.CompareOrdinal(a.Relative, b.Relative));
            host.Sort((a, b) => string.CompareOrdinal(a.Relative, b.Relative));
            entries.AddRange(nonHost);
            entries.AddRange(host);
            entries.Add(new Entry { Relative = OwnershipFile, Full = Path.Combine(root, OwnershipFile), IsLedger = true,
                Size = Encoding.UTF8.GetByteCount(ownershipJson), Sha256 = ownershipSha256 });
            entries.Add(anchor);
            for (int i = 0; i < entries.Count; i++) entries[i].Index = i;
        }

        // ---- inspection (read-only) and acquisition --------------------------------------------------
        private sealed class ReceiptState { public bool Exists, Empty; public byte[] Bytes; public string Sha = ""; }

        private static ReceiptState ReadReceiptShared(string path)
        {
            ReceiptState s = new ReceiptState();
            if (!File.Exists(path) && !Directory.Exists(path)) return s;
            s.Exists = true;
            using (SafeFileHandle h = UninstallNative.CreateFileW(path, 0x80000000u, 1, IntPtr.Zero, 3, 0x00200000u, IntPtr.Zero))
            {
                if (h.IsInvalid)
                {
                    int error = Marshal.GetLastWin32Error();
                    throw Refuse(error == 32 || error == 33 ? "uninstall_progress_in_use" : "uninstall_progress_unavailable", "win32 " + error);
                }
                WindowsOwnedFile.CheckHandle(h, path);
                s.Bytes = UninstallNative.ReadHandle(h, 64 * 1024 * 1024);
            }
            s.Empty = s.Bytes.Length == 0;
            s.Sha = UninstallNative.Sha256(s.Bytes);
            return s;
        }

        private void CheckRecordBinding(UninstallDigestRecord r)
        {
            if (r.InstallationId != installationId.ToString("D") || r.InstallRoot != root || r.PackageSha256 != packageSha256)
                throw Refuse("uninstall_digest_binding_mismatch", "the trusted record belongs to another installation, root or package");
        }

        // Authenticates an on-disk receipt against the trusted record. Never trusts the receipt's own
        // hash: it is accepted only when the store already holds exactly its digest, its state vector is
        // exactly the one that sequence allows, and it reproduces the transaction's original receipt.
        private void AuthenticateReceipt(ReceiptState s, UninstallDigestRecord r)
        {
            int seq;
            if (r.CurrentSequence >= 0 && s.Sha == r.CurrentSha256) { seq = r.CurrentSequence; advancePending = false; }
            else if (r.NextSequence >= 0 && s.Sha == r.NextSha256) { seq = r.NextSequence; advancePending = true; }
            else throw Refuse("uninstall_progress_unauthenticated", "receipt digest is neither the trusted current nor the trusted next digest (changed, torn, replayed or foreign)");
            if (r.NextSequence >= 0 && r.NextSequence != r.CurrentSequence + 1) throw Refuse("uninstall_digest_record_invalid", "next digest is not the successor of the current digest");
            string text;
            try { text = new UTF8Encoding(false, true).GetString(s.Bytes); } catch (Exception e) { throw Refuse("uninstall_progress_invalid", "encoding", e); }
            using (JsonDocument doc = JsonDocument.Parse(text))
            {
                JsonElement e = doc.RootElement;
                string[] names = { "schema_version", "install_root", "installation_id", "package_sha256", "ownership_json", "ownership_sha256", "entries" };
                int count = 0;
                foreach (JsonProperty p in e.EnumerateObject()) { if (Array.IndexOf(names, p.Name) < 0) throw Refuse("uninstall_progress_invalid", "field " + p.Name); count++; }
                if (count != names.Length || e.GetProperty("schema_version").ValueKind != JsonValueKind.Number || e.GetProperty("schema_version").GetInt32() != 1)
                    throw Refuse("uninstall_progress_invalid", "schema");
                foreach (string n in new[] { "install_root", "installation_id", "package_sha256", "ownership_json", "ownership_sha256" })
                    if (e.GetProperty(n).ValueKind != JsonValueKind.String) throw Refuse("uninstall_progress_invalid", n);
                if (e.GetProperty("install_root").GetString() != root || e.GetProperty("installation_id").GetString() != installationId.ToString("D") ||
                    e.GetProperty("package_sha256").GetString() != packageSha256) throw Refuse("uninstall_progress_identity_mismatch", "receipt identity");
                ownershipJson = e.GetProperty("ownership_json").GetString();
                ownershipSha256 = e.GetProperty("ownership_sha256").GetString();
                if (UninstallNative.Sha256(Encoding.UTF8.GetBytes(ownershipJson)) != ownershipSha256) throw Refuse("uninstall_progress_identity_mismatch", "ownership record digest");
                BuildOrder(ownershipJson);
                JsonElement list = e.GetProperty("entries");
                if (list.ValueKind != JsonValueKind.Array || list.GetArrayLength() != entries.Count || r.EntryCount != entries.Count) throw Refuse("uninstall_progress_invalid", "entry count");
                int i = 0;
                foreach (JsonElement x in list.EnumerateArray())
                {
                    int fields = 0;
                    foreach (JsonProperty p in x.EnumerateObject()) { if (p.Name != "path" && p.Name != "state" && p.Name != "identity") throw Refuse("uninstall_progress_invalid", "entry field"); fields++; }
                    if (fields != 3 || x.GetProperty("path").ValueKind != JsonValueKind.String || x.GetProperty("state").ValueKind != JsonValueKind.String || x.GetProperty("identity").ValueKind != JsonValueKind.String)
                        throw Refuse("uninstall_progress_invalid", "entry");
                    if (x.GetProperty("path").GetString() != entries[i].Relative) throw Refuse("uninstall_progress_out_of_order", "entry " + i);
                    if (x.GetProperty("state").GetString() != StateAt(i, seq)) throw Refuse("uninstall_progress_out_of_order", "state vector differs from trusted sequence " + seq);
                    string id = x.GetProperty("identity").GetString();
                    if (!Regex.IsMatch(id, "^[0-9a-f]{8}:[0-9a-f]{16}$")) throw Refuse("uninstall_progress_invalid", "original identity");
                    entries[i].Identity = id;
                    i++;
                }
            }
            // The receipt must reproduce the original (sequence 0) receipt of this transaction.
            byte[] origin = Receipt(0, false);
            padLength = origin.Length + 2;
            if (s.Bytes.Length != padLength || UninstallNative.Sha256(Receipt(0, true)) != r.TransactionId) throw Refuse("uninstall_progress_foreign_transaction", "receipt is not a version of the trusted transaction");
            if (!UninstallNative.BytesEqual(Receipt(seq, true), s.Bytes)) throw Refuse("uninstall_progress_invalid", "receipt is not canonical");
            sequence = seq; currentSha = s.Sha; transactionId = r.TransactionId;
        }

        public static WindowsUninstallInspection Inspect(string installRoot, Guid expectedInstallationId, string packageSha256, string digestStoreDirectory)
        {
            WindowsUninstallTransaction t = Prepare(installRoot, expectedInstallationId, packageSha256, digestStoreDirectory);
            ReceiptState s = ReadReceiptShared(t.progressPath);
            UninstallDigestRecord r = t.store.Read(t.installationId);
            if (r != null) t.CheckRecordBinding(r);
            if (!s.Exists || s.Empty)
            {
                if (r != null && r.CurrentSequence >= 0) throw Refuse("uninstall_progress_missing", "the trusted store records progress that is not on disk");
                if (s.Exists && r == null) throw Refuse("uninstall_progress_unauthenticated", "an empty receipt without a trusted record");
                return new WindowsUninstallInspection { Mode = "Fresh", OwnershipJson = "", MissingPaths = new string[0], Sequence = -1, ProgressSha256 = "" };
            }
            if (r == null) throw Refuse("uninstall_digest_unavailable", "a receipt exists but the trusted store has no record for it");
            t.AuthenticateReceipt(s, r);
            List<string> missing = new List<string>();
            foreach (Entry e in t.entries)
            {
                // Same exact-missing-set rules as Begin: nothing is relaxed for a dry run.
                string st = StateAt(e.Index, t.sequence);
                bool exists = File.Exists(e.Full) || Directory.Exists(e.Full);
                if (st == "done" && exists) throw Refuse("uninstall_reappeared", "a deleted owned path reappeared: " + e.Relative + " (preserved)");
                if (st == "ready" && !exists) throw Refuse("uninstall_unauthorized_missing", "owned file missing without authorization: " + e.Relative);
                if (st != "ready" && !exists) missing.Add(e.Relative);
            }
            return new WindowsUninstallInspection { Mode = "Recovery", OwnershipJson = t.ownershipJson, MissingPaths = missing.ToArray(), Sequence = t.sequence, ProgressSha256 = t.currentSha };
        }

        private static WindowsUninstallTransaction Prepare(string installRoot, Guid expectedInstallationId, string packageSha256, string digestStoreDirectory)
        {
            if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows)) throw Refuse("uninstall_platform_unsupported", "Windows handle semantics required");
            if (installRoot == null || digestStoreDirectory == null || packageSha256 == null || !Regex.IsMatch(packageSha256, "^[0-9a-f]{64}$") || expectedInstallationId == Guid.Empty)
                throw Refuse("uninstall_input_invalid", "install root, installation id, package digest and digest store required");
            WindowsUninstallTransaction t = new WindowsUninstallTransaction();
            t.root = CanonicalDirectory(installRoot, "install root");
            string storeDir = CanonicalDirectory(digestStoreDirectory, "digest store");
            if (Contains(t.root, storeDir) || Contains(storeDir, t.root)) throw Refuse("uninstall_digest_store_inside_installation", "the trusted digest store must be outside the installation");
            t.installationId = expectedInstallationId;
            t.packageSha256 = packageSha256;
            t.hostRoot = Path.Combine(t.root, "router-host");
            t.progressPath = Path.Combine(t.root, ProgressFile);
            t.store = new UninstallDigestStore(storeDir);
            return t;
        }

        internal static WindowsUninstallTransaction Begin(string installRoot, Guid expectedInstallationId, string packageSha256, string digestStoreDirectory,
            Func<StoppedLeaseIdentity> freshVerifier, Func<string, string[], bool> recoveryVerifier)
        {
            Stopwatch watch = Stopwatch.StartNew();
            WindowsUninstallTransaction t = Prepare(installRoot, expectedInstallationId, packageSha256, digestStoreDirectory);
            try
            {
                // 0. The trusted store boundary: the store directory and its ancestors stay pinned for
                //    the whole transaction, so no record read or write can leave the verified store.
                try { t.store.Pin(); }
                catch (Exception e) { throw Refuse("uninstall_digest_store_unpinnable", e.Message, e); }
                // 1. Exclusive receipt access first: concurrent executors on this root serialize here.
                UninstallDigestRecord r = t.store.Read(t.installationId);
                if (r != null) t.CheckRecordBinding(r);
                ReceiptState s = new ReceiptState();
                if (File.Exists(t.progressPath) || Directory.Exists(t.progressPath))
                {
                    SafeFileHandle rh;
                    try { rh = WindowsOwnedFile.OpenExclusive(t.progressPath, ReceiptAccess); }
                    catch (Win32Exception e) { throw Refuse(e.NativeErrorCode == 32 || e.NativeErrorCode == 33 ? "uninstall_progress_in_use" : "uninstall_progress_unavailable", "win32 " + e.NativeErrorCode, e); }
                    t.receipt = new Pin { Path = t.progressPath, Handle = rh };
                    t.receipt.Identity = WindowsOwnedFile.CheckHandle(rh, t.progressPath);
                    s.Exists = true; s.Bytes = UninstallNative.ReadHandle(rh, 64 * 1024 * 1024); s.Empty = s.Bytes.Length == 0; s.Sha = UninstallNative.Sha256(s.Bytes);
                }
                StoppedLeaseIdentity claim = null;
                string[] missing = new string[0];
                if (!s.Exists || s.Empty)
                {
                    if (r != null && r.CurrentSequence >= 0) throw Refuse("uninstall_progress_missing", "the trusted store records progress that is not on disk");
                    if (s.Exists && r == null) throw Refuse("uninstall_progress_unauthenticated", "an empty receipt without a trusted record");
                    t.fresh = true;
                    // 2a. Fresh BIND1 over the complete installation (by path, before any handle is held).
                    try { claim = freshVerifier(); }
                    catch (Exception e) { throw Refuse("uninstall_identity_unverified", e.Message, e); }
                    if (claim == null) throw Refuse("uninstall_identity_unverified", "no identity");
                    if (claim.InstallRoot != t.root || claim.InstallationId != t.installationId || claim.CompositionSha256 != t.packageSha256)
                        throw Refuse("uninstall_identity_mismatch", "BIND1 identity differs from the requested installation");
                }
                else
                {
                    if (r == null) throw Refuse("uninstall_digest_unavailable", "a receipt exists but the trusted store has no record for it");
                    t.AuthenticateReceipt(s, r);
                    t.record = r.Clone();
                    List<string> m = new List<string>();
                    foreach (Entry e in t.entries)
                    {
                        string st = StateAt(e.Index, t.sequence);
                        bool exists = File.Exists(e.Full) || Directory.Exists(e.Full);
                        if (st == "done" && exists) throw Refuse("uninstall_reappeared", "a deleted owned path reappeared: " + e.Relative + " (preserved)");
                        if (st == "ready" && !exists) throw Refuse("uninstall_unauthorized_missing", "owned file missing without authorization: " + e.Relative);
                        if (st != "ready" && !exists) { m.Add(e.Relative); e.Consumed = true; }
                    }
                    missing = m.ToArray();
                    // 2b. Partial-uninstall identity: trusted composition (external digest) + PR7 ledger
                    //     chain over the authenticated original ledger and the exact authorized missing set.
                    bool ok;
                    try { ok = recoveryVerifier != null && recoveryVerifier(t.ownershipJson, missing); }
                    catch (Exception e) { throw Refuse("uninstall_recovery_identity_unverified", e.Message, e); }
                    if (!ok) throw Refuse("uninstall_recovery_identity_unverified", "the PR7/composition chain did not verify the remaining installation");
                }
                t.Acquire(claim);
                t.acquireMilliseconds = watch.ElapsedMilliseconds;
                Hook("acquired", t.sequence, "");
                return t;
            }
            catch (Exception e)
            {
                t.ReleaseAll();
                t.state = StateDisposed;
                if (e.Message.StartsWith("uninstall_transaction_refused: ", StringComparison.Ordinal)) throw;
                throw Refuse("uninstall_verification_failed", e.Message, e);
            }
        }

        private Pin PinDirectory(string path, uint access, uint share)
        {
            SafeFileHandle handle = UninstallNative.CreateFileW(path, access, share, IntPtr.Zero, 3, DirectoryFlags, IntPtr.Zero);
            if (handle.IsInvalid) { int error = Marshal.GetLastWin32Error(); handle.Dispose(); throw Refuse("uninstall_directory_unpinnable", path + " (win32 " + error + ")"); }
            try { return new Pin { Path = path, Handle = handle, Identity = UninstallNative.CheckDirectory(handle, path) }; }
            catch (Exception e) { handle.Dispose(); throw Refuse("uninstall_directory_unpinnable", e.Message, e); }
        }

        private void Acquire(StoppedLeaseIdentity claim)
        {
            // 3. Ancestors (attribute pins), the root and every owned directory (no FILE_SHARE_DELETE).
            for (string a = Path.GetDirectoryName(root); a != null; a = Path.GetDirectoryName(a)) ancestors.Add(PinDirectory(a, AncestorAccess, AncestorShare));
            directories.Add(PinDirectory(root, DirectoryAccess, DirectoryShare));
            SortedSet<string> dirs = new SortedSet<string>(StringComparer.OrdinalIgnoreCase);
            Dictionary<string, Entry> byPath = new Dictionary<string, Entry>(StringComparer.Ordinal);
            if (fresh)
            {
                // 4a. Fresh: the ledger is opened first and the order is derived from ITS bytes.
                string ledgerPath = Path.Combine(root, OwnershipFile);
                // The ledger handle exists before the entry that will own it: until it is registered it
                // is owned by this block and released deterministically on ANY failure.
                SafeFileHandle lh = OpenOwned(ledgerPath, OwnershipFile, OwnedFileAccess);
                try
                {
                    Hook("acquire.ledger_opened", sequence, OwnershipFile);
                    string ledgerId = WindowsOwnedFile.CheckHandle(lh, ledgerPath);
                    byte[] bytes;
                    try { bytes = UninstallNative.ReadHandle(lh, 16 * 1024 * 1024); } catch (Exception e) { throw Refuse("uninstall_ledger_unavailable", e.Message, e); }
                    if (bytes.Length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) throw Refuse("uninstall_ledger_mismatch", "byte order mark");
                    try { ownershipJson = new UTF8Encoding(false, true).GetString(bytes); } catch (Exception e) { throw Refuse("uninstall_ledger_mismatch", "encoding", e); }
                    ownershipSha256 = UninstallNative.Sha256(bytes);
                    if (ledgerId != claim.OwnershipIdentity || ownershipSha256 != claim.OwnershipSha256) throw Refuse("uninstall_ledger_mismatch", "ledger changed after BIND1");
                    BuildOrder(ownershipJson);
                    Entry ledger = entries[entries.Count - 2];
                    ledger.Handle = lh; ledger.Identity = ledgerId;
                    lh = null;   // ownership transferred: ReleaseAll() now releases it with every entry
                }
                finally { if (lh != null) lh.Dispose(); }
                // The BIND1 claim must name exactly this ledger's Host set.
                Dictionary<string, int> claimed = new Dictionary<string, int>(StringComparer.Ordinal);
                for (int i = 0; i < claim.HostPaths.Length; i++) claimed[claim.HostPaths[i]] = i;
                int hostCount = 0;
                foreach (Entry e in entries)
                {
                    if (!e.IsHost) continue;
                    hostCount++;
                    int k;
                    if (!claimed.TryGetValue(e.Relative, out k) || claim.HostSizes[k] != e.Size || claim.HostSha256[k] != e.Sha256) throw Refuse("uninstall_incomplete_set", "BIND1 Host set differs from the ledger: " + e.Relative);
                    e.Identity = claim.HostIdentities[k];
                }
                if (hostCount != claim.HostPaths.Length) throw Refuse("uninstall_incomplete_set", "BIND1 Host set differs from the ledger");
            }
            else
            {
                Entry ledger = entries[entries.Count - 2];
                if (!ledger.Consumed)
                {
                    ledger.Handle = OpenOwned(ledger.Full, OwnershipFile, OwnedFileAccess);   // registered at once
                    Hook("acquire.ledger_opened", sequence, OwnershipFile);
                    if (WindowsOwnedFile.CheckHandle(ledger.Handle, ledger.Full) != ledger.Identity) throw Refuse("uninstall_ledger_mismatch", "ledger native identity differs from the receipt");
                    if (!UninstallNative.BytesEqual(UninstallNative.ReadHandle(ledger.Handle, 16 * 1024 * 1024), Encoding.UTF8.GetBytes(ownershipJson))) throw Refuse("uninstall_ledger_mismatch", "ledger content differs from the authenticated original");
                }
            }
            foreach (Entry e in entries)
            {
                byPath[e.Relative] = e;
                for (string d = Path.GetDirectoryName(e.Full); d.Length > root.Length; d = Path.GetDirectoryName(d)) dirs.Add(d);
            }
            dirs.Add(hostRoot);
            foreach (string d in dirs) directories.Add(PinDirectory(d, DirectoryAccess, DirectoryShare));

            // 5. Every remaining owned file: entry points first, then the rest of the Host, then the
            //    non-Host files. Host files carry write intent (refused while any image section exists).
            List<Entry> openOrder = new List<Entry>();
            if (byPath.ContainsKey(EntryExecutable)) openOrder.Add(byPath[EntryExecutable]);
            openOrder.Add(byPath[AnchorPath]);
            foreach (Entry e in entries) if (e.IsHost && e.Relative != EntryExecutable && !e.IsAnchor) openOrder.Add(e);
            foreach (Entry e in entries) if (!e.IsHost && !e.IsLedger) openOrder.Add(e);
            foreach (Entry e in openOrder)
            {
                if (e.Consumed) continue;
                e.Handle = OpenOwned(e.Full, e.Relative, e.IsHost ? WindowsStoppedLease.HostFileAccess : OwnedFileAccess);
                string actual;
                try { actual = WindowsOwnedFile.VerifyOpen(e.Handle, e.Full, e.Size, e.Sha256); }
                catch (Exception x) { throw Refuse("uninstall_owned_file_changed", e.Relative + ": " + x.Message, x); }
                if (e.Identity.Length == 0 && fresh && !e.IsHost) e.Identity = actual;
                if (actual != e.Identity) throw Refuse("uninstall_owned_file_changed", e.Relative + ": native identity differs from the trusted identity");
            }
            state = StateActive;
            // 6. Complete re-verification under every handle (full content of every remaining file).
            VerifyHeldLocked(true);
        }

        private static SafeFileHandle OpenOwned(string path, string relative, uint access)
        {
            try { return WindowsOwnedFile.OpenExclusive(path, access); }
            catch (Win32Exception e)
            {
                string reason = e.NativeErrorCode == 32 || e.NativeErrorCode == 33 ? "uninstall_owned_file_in_use"
                    : e.NativeErrorCode == 5 ? "uninstall_access_denied"
                    : e.NativeErrorCode == 2 || e.NativeErrorCode == 3 ? "uninstall_owned_file_missing" : "uninstall_owned_file_unopenable";
                throw Refuse(reason, relative + " (win32 " + e.NativeErrorCode + ")", e);
            }
            catch (Exception e) { throw Refuse("uninstall_owned_file_unopenable", relative + ": " + e.Message, e); }
        }

        // ---- verification -----------------------------------------------------------------------------
        private void VerifyHeldLocked(bool fullContent)
        {
            foreach (Pin a in ancestors)
            {
                if (a.Handle.IsClosed || UninstallNative.CheckDirectory(a.Handle, a.Path) != a.Identity) throw new IOException("ancestor changed: " + a.Path);
                if ((File.GetAttributes(a.Path) & FileAttributes.ReparsePoint) != 0) throw new IOException("ancestor became a reparse point: " + a.Path);
            }
            foreach (Pin d in directories)
                if (d.Handle.IsClosed || UninstallNative.CheckDirectory(d.Handle, d.Path) != d.Identity) throw new IOException("directory changed: " + d.Path);
            if (receipt != null && (receipt.Handle.IsClosed || WindowsOwnedFile.CheckHandle(receipt.Handle, receipt.Path) != receipt.Identity)) throw new IOException("progress receipt replaced");
            HashSet<string> expectedHost = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            Entry anchor = entries[entries.Count - 1];
            foreach (Entry e in entries)
            {
                if (e.Consumed)
                {
                    if (File.Exists(e.Full) || Directory.Exists(e.Full)) throw new IOException("deleted owned path reappeared: " + e.Relative);
                    continue;
                }
                if (e.Handle == null || e.Handle.IsClosed || e.Handle.IsInvalid) throw new IOException("transaction handle closed: " + e.Relative);
                string id = fullContent ? WindowsOwnedFile.VerifyOpen(e.Handle, e.Full, e.Size, e.Sha256) : WindowsOwnedFile.CheckHandle(e.Handle, e.Full);
                if (id != e.Identity) throw new IOException("owned file identity changed: " + e.Relative);
                if (e.IsHost) expectedHost.Add(e.Full);
            }
            if (!anchor.Consumed && (anchor.Handle == null || anchor.Handle.IsClosed)) throw new IOException("start anchor no longer held");
            // Nothing may be added to or replaced in the Host tree while the transaction is active.
            HashSet<string> expectedDirs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (Pin d in directories) if (d.Path.Length > hostRoot.Length && d.Path.StartsWith(hostRoot + "\\", StringComparison.OrdinalIgnoreCase)) expectedDirs.Add(d.Path);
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
                    else if (!expectedHost.Contains(item.FullName)) throw new IOException("unexpected file in Host tree: " + item.FullName);
                }
            }
        }

        private void AssertProgressLocked()
        {
            if (receipt == null || receipt.Handle.IsClosed) throw new IOException("progress receipt not held");
            byte[] disk = UninstallNative.ReadHandle(receipt.Handle, 64 * 1024 * 1024);
            if (UninstallNative.Sha256(disk) != currentSha) throw new IOException("progress receipt changed outside the transaction");
            UninstallDigestRecord now = store.Read(installationId);
            if (now == null || !now.SameAs(record) || record.CurrentSequence != sequence || record.CurrentSha256 != currentSha || record.NextSequence != -1)
                throw new IOException("trusted digest record changed outside the transaction");
        }

        // Transaction-level authorization, evaluated on the delete path immediately before
        // FileDispositionInfo on the entry's own handle.
        private void AuthorizeLocked(Entry target)
        {
            if (state != StateActive) throw new InvalidOperationException("uninstall_transaction_not_active: " + state);
            if (sequence != 2 * target.Index + 1) throw new InvalidOperationException("uninstall_transaction_not_authorized: " + target.Relative + " is not the pending entry of trusted sequence " + sequence);
            foreach (Entry e in entries)
            {
                if (e.Index < target.Index && !e.Consumed) throw new InvalidOperationException("uninstall_transaction_order_violation: " + e.Relative + " precedes " + target.Relative);
                if (e.Index > target.Index && e.Consumed) throw new InvalidOperationException("uninstall_transaction_order_violation: " + e.Relative + " already consumed");
            }
            AssertProgressLocked();
            VerifyHeldLocked(target.IsLedger);
            if (target.IsAnchor)
                foreach (Entry e in entries) if (!e.IsAnchor && !e.Consumed) throw new InvalidOperationException("uninstall_transaction_order_violation: the start anchor must be the last deletion");
            if (!target.IsAnchor && entries[entries.Count - 1].Consumed) throw new InvalidOperationException("uninstall_transaction_order_violation: nothing may be deleted after the start anchor");
        }

        // ---- trusted progress transitions --------------------------------------------------------------
        private void PersistLocked(UninstallDigestRecord next)
        {
            store.Persist(installationId, next);
            UninstallDigestRecord confirmed = store.Read(installationId);
            if (confirmed == null || !confirmed.SameAs(next)) throw new IOException("digest_store_unconfirmed: the trusted record read back differs");
            record = next.Clone();
        }

        private void WriteReceiptLocked(byte[] bytes)
        {
            RandomAccess.Write(receipt.Handle, new ReadOnlySpan<byte>(bytes), 0);
            if (!UninstallNative.FlushFileBuffers(receipt.Handle)) throw new Win32Exception(Marshal.GetLastWin32Error());
            if (RandomAccess.GetLength(receipt.Handle) != bytes.Length || !UninstallNative.BytesEqual(UninstallNative.ReadHandle(receipt.Handle, 64 * 1024 * 1024), bytes))
                throw new IOException("progress receipt write could not be confirmed");
        }

        private void TransitionLocked(int target, string path)
        {
            if (target != sequence + 1) throw new InvalidOperationException("uninstall_transaction_order_violation: sequence " + target);
            AssertProgressLocked();
            byte[] next = Receipt(target, true);
            string nextSha = UninstallNative.Sha256(next);
            UninstallDigestRecord staged = record.Clone();
            staged.NextSequence = target; staged.NextSha256 = nextSha;
            PersistLocked(staged);                                   // 4-5: durable, acknowledged, read back
            Hook("receipt.before_write", target, path);
            WriteReceiptLocked(next);                                // 6-7: write, Flush(true), re-verify
            Hook("receipt.after_write", target, path);
            sequence = target; currentSha = nextSha;
            UninstallDigestRecord advanced = record.Clone();
            advanced.CurrentSequence = target; advanced.CurrentSha256 = nextSha; advanced.NextSequence = -1; advanced.NextSha256 = "";
            PersistLocked(advanced);                                 // 9: retire the previous digest
            Hook("store.after_advance", target, path);
        }

        private void InitializeLocked()
        {
            byte[] origin = Receipt(0, false);
            padLength = origin.Length + 2;
            byte[] first = Receipt(0, true);
            transactionId = UninstallNative.Sha256(first);
            UninstallDigestRecord staged = new UninstallDigestRecord
            {
                InstallationId = installationId.ToString("D"), InstallRoot = root, PackageSha256 = packageSha256, TransactionId = transactionId,
                EntryCount = entries.Count, CurrentSequence = -1, CurrentSha256 = "", NextSequence = 0, NextSha256 = transactionId
            };
            store.Persist(installationId, staged);
            UninstallDigestRecord confirmed = store.Read(installationId);
            if (confirmed == null || !confirmed.SameAs(staged)) throw new IOException("digest_store_unconfirmed: the trusted record read back differs");
            record = staged.Clone();
            Hook("receipt.before_create", 0, "");
            if (receipt == null)
            {
                SafeFileHandle h = UninstallNative.CreateFileW(progressPath, ReceiptAccess, 0, IntPtr.Zero, 1, 0x00200000u, IntPtr.Zero);
                if (h.IsInvalid) { int error = Marshal.GetLastWin32Error(); h.Dispose(); throw new IOException("progress receipt could not be created (win32 " + error + ")"); }
                receipt = new Pin { Path = progressPath, Handle = h };
                receipt.Identity = WindowsOwnedFile.CheckHandle(h, progressPath);
            }
            else if (RandomAccess.GetLength(receipt.Handle) != 0) throw new IOException("interrupted receipt is no longer empty");
            Hook("receipt.created", 0, "");
            WriteReceiptLocked(first);
            Hook("receipt.after_write", 0, "");
            sequence = 0; currentSha = transactionId;
            UninstallDigestRecord advanced = record.Clone();
            advanced.CurrentSequence = 0; advanced.CurrentSha256 = transactionId; advanced.NextSequence = -1; advanced.NextSha256 = "";
            PersistLocked(advanced);
            Hook("store.after_advance", 0, "");
        }

        // ---- execution -----------------------------------------------------------------------------------
        public WindowsUninstallResult Execute()
        {
            lock (sync)
            {
                if (state != StateActive) throw new InvalidOperationException("uninstall_transaction_not_active: " + state + (brokenReason.Length > 0 ? " (" + brokenReason + ")" : ""));
                Stopwatch watch = Stopwatch.StartNew();
                List<string> deleted = new List<string>();
                List<string> reappeared = new List<string>();
                long maxDelete = 0, totalDelete = 0; int deletes = 0;
                try
                {
                    if (fresh) InitializeLocked();
                    else if (advancePending)
                    {
                        // The receipt on disk is the trusted NEXT version: complete the interrupted advance.
                        UninstallDigestRecord advanced = record.Clone();
                        advanced.CurrentSequence = advanced.NextSequence; advanced.CurrentSha256 = advanced.NextSha256; advanced.NextSequence = -1; advanced.NextSha256 = "";
                        PersistLocked(advanced);
                        advancePending = false;
                        Hook("store.recovered_advance", sequence, "");
                    }
                    else if (record.NextSequence >= 0)
                    {
                        // A staged next digest whose receipt was never written: retire it.
                        UninstallDigestRecord cleared = record.Clone();
                        cleared.NextSequence = -1; cleared.NextSha256 = "";
                        PersistLocked(cleared);
                        Hook("store.retired_staged", sequence, "");
                    }
                    VerifyHeldLocked(false);
                    for (int i = sequence / 2; i < entries.Count; i++)
                    {
                        Entry e = entries[i];
                        if (sequence == 2 * i) TransitionLocked(2 * i + 1, e.Relative);
                        if (!e.Consumed)
                        {
                            Stopwatch one = Stopwatch.StartNew();
                            Hook("delete.before_disposition", sequence, e.Relative);
                            Entry target = e;
                            WindowsOwnedFile.DeleteOpenAuthorized(e.Handle, e.Full, e.Size, e.Sha256, e.Identity, () => AuthorizeLocked(target));
                            Hook("delete.after_disposition", sequence, e.Relative);
                            e.Handle.Dispose();                      // linearization point of this deletion
                            e.Consumed = true;
                            if (e.IsAnchor) state = StateTerminal;   // no further deletion is possible
                            Hook("delete.after_close", sequence, e.Relative);
                            if (File.Exists(e.Full) || Directory.Exists(e.Full))
                            {
                                string now = UninstallNative.ObserveIdentity(e.Full);
                                if (now == e.Identity) throw new IOException("deletion did not complete: " + e.Relative);
                                if (!e.IsAnchor) throw new IOException("deleted owned path reappeared immediately: " + e.Relative);
                                reappeared.Add(e.Relative);          // terminal: keep and report, never delete
                            }
                            deleted.Add(e.Relative);
                            one.Stop(); deletes++; totalDelete += one.ElapsedMilliseconds; if (one.ElapsedMilliseconds > maxDelete) maxDelete = one.ElapsedMilliseconds;
                        }
                        else recoveredAbsent.Add(e.Relative);
                        if (state == StateActive) VerifyHeldLocked(false);
                        TransitionLocked(2 * i + 2, e.Relative);
                    }
                    state = StateCompleted;
                    // Terminal check only: report anything that now carries an owned name; delete nothing.
                    foreach (Entry e in entries)
                        if ((File.Exists(e.Full) || Directory.Exists(e.Full)) && !reappeared.Contains(e.Relative)) reappeared.Add(e.Relative);
                    Hook("terminal", sequence, "");
                }
                catch (Exception e)
                {
                    if (state != StateCompleted) { state = StateBroken; brokenReason = e.Message; }
                    InvalidOperationException failure = new InvalidOperationException("uninstall_transaction_broken: " + e.Message, e);
                    failure.Data["digest_record_path"] = store.RecordPath(installationId);
                    failure.Data["progress_path"] = progressPath;
                    failure.Data["trusted_sequence"] = sequence;
                    failure.Data["start_anchor_deleted"] = entries.Count > 0 && entries[entries.Count - 1].Consumed;
                    throw failure;
                }
                watch.Stop();
                return new WindowsUninstallResult
                {
                    Status = reappeared.Count == 0 ? "Completed" : "CompletedWithAnomaly",
                    DeletedFiles = deleted.ToArray(), RecoveredAbsentFiles = recoveredAbsent.ToArray(), ReappearedPaths = reappeared.ToArray(),
                    ProgressPath = progressPath, ProgressSha256 = currentSha, TransactionId = transactionId, DigestRecordPath = store.RecordPath(installationId),
                    FinalSequence = sequence, AcquireMilliseconds = acquireMilliseconds, ExecuteMilliseconds = watch.ElapsedMilliseconds,
                    MaxDeleteMilliseconds = maxDelete, AverageDeleteMilliseconds = deletes == 0 ? 0 : (double)totalDelete / deletes,
                    StartExclusion = "ended_when_start_anchor_was_deleted"
                };
            }
        }

        // Resource-only check for diagnostics and tests. Not stop evidence and authorizes nothing.
        public void VerifyRemainingResourcesHeld()
        {
            lock (sync)
            {
                if (state != StateActive) throw new InvalidOperationException("uninstall_transaction_not_active: " + state);
                try { VerifyHeldLocked(false); }
                catch (Exception e) { state = StateBroken; brokenReason = e.Message; throw new InvalidOperationException("uninstall_transaction_broken: " + e.Message, e); }
            }
        }

        private void ReleaseAll()
        {
            foreach (Entry e in entries) if (e.Handle != null) e.Handle.Dispose();
            if (receipt != null && receipt.Handle != null) receipt.Handle.Dispose();
            foreach (Pin d in directories) d.Handle.Dispose();
            foreach (Pin a in ancestors) a.Handle.Dispose();
            if (store != null) store.Release();
        }

        // Releases only this transaction's own handles. No held handle carries a delete
        // disposition outside Execute, so Dispose never deletes anything.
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
