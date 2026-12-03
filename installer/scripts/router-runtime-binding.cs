// LR15-BIND2: read-only native observation of a running Router Host.
//
// Every handle opened here is read-only and is held until Dispose, so the
// checks made while it is open describe one stable state:
//   * directories are pinned without FILE_SHARE_DELETE (no rename or delete of
//     the directory or any ancestor while pinned), like PR10A;
//   * a pinned file is opened for read without FILE_SHARE_WRITE or
//     FILE_SHARE_DELETE (no write, rename or delete while pinned). This is the
//     strongest mode that a running Host's own loader handles allow; it is a
//     different mode from, and never replaces, BIND1's exclusive snapshot;
//   * the process handle keeps the process object (and its PID) from being
//     reused while held.
// Nothing here writes, deletes, signals, suspends or terminates anything, and
// nothing grants a stop proof, a lease or any uninstall/upgrade authority.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace CodexManager.Installation
{
    public sealed class RouterRuntimeBindingProbe : IDisposable
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct FileInfo
        {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string path, uint access,
            uint share, IntPtr security, uint creation, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInfo info);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetFinalPathNameByHandleW(SafeFileHandle file, StringBuilder path, uint length, uint flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool GetVolumeInformationByHandleW(SafeFileHandle file, IntPtr volumeName, uint volumeNameSize,
            out uint serial, out uint maxComponent, out uint flags, char[] fileSystem, uint fileSystemSize);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        private static extern uint GetDriveTypeW(string root);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr OpenMutexW(uint access, bool inherit, string name);
        // Read-only query of a mutant's state and owner (MutantBasicInformation = 0,
        // MutantOwnerInformation = 1). Never acquires, waits on or releases it.
        [DllImport("ntdll.dll")]
        private static extern int NtQueryMutant(IntPtr mutant, int informationClass, byte[] information, int length, out int returned);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern SafeProcessHandle OpenProcess(uint access, bool inherit, int processId);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetProcessTimes(SafeProcessHandle process, out long creation, out long exit, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint WaitForSingleObject(SafeProcessHandle handle, uint milliseconds);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool QueryFullProcessImageNameW(SafeProcessHandle process, uint flags, StringBuilder name, ref uint size);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);

        private const uint GenericRead = 0x80000000u;
        // FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | READ_CONTROL, as PR10A:
        // only an open with real read access takes part in Windows share-access
        // accounting, so an attributes-only handle would not refuse a rename.
        private const uint DirectoryReadAccess = 0x00020081u;
        private const uint ShareRead = 1u, ShareWrite = 2u;
        private const uint OpenExisting = 3u;
        private const uint BackupSemantics = 0x02000000u, OpenReparsePoint = 0x00200000u;
        private const uint AttributeDirectory = 0x10u, AttributeReparsePoint = 0x400u;
        private const uint ProcessQueryLimited = 0x1000u, Synchronize = 0x00100000u, MutantQueryState = 0x0001u;

        private readonly List<SafeFileHandle> _pins = new List<SafeFileHandle>();
        private readonly List<string> _pinPaths = new List<string>();
        private SafeProcessHandle _process;

        // ---- directories ----------------------------------------------------

        // Local fixed NTFS, absolute, Win32 spelling only, every component a real
        // directory (no reparse point) whose final path is the requested path.
        // Returns the leaf's kernel identity "volume:fileindex".
        public string PinDirectory(string path)
        {
            string full = ValidateLocalPath(path);
            FileInfo leaf = default(FileInfo);
            SafeFileHandle leafHandle = null;
            foreach (string directory in Chain(full, true))
            {
                SafeFileHandle handle = Open(directory, DirectoryReadAccess, ShareRead | ShareWrite, BackupSemantics | OpenReparsePoint);
                FileInfo info = Information(handle);
                if ((info.Attributes & AttributeReparsePoint) != 0 || (info.Attributes & AttributeDirectory) == 0)
                    throw new IOException("runtime_binding_directory_not_plain: " + directory);
                CheckFinalPath(handle, directory);
                leaf = info; leafHandle = handle;
            }
            char[] fileSystem = new char[32];
            uint serial, maxComponent, flags;
            if (!GetVolumeInformationByHandleW(leafHandle, IntPtr.Zero, 0, out serial, out maxComponent, out flags, fileSystem, (uint)fileSystem.Length)
                || !string.Equals(new string(fileSystem).TrimEnd('\0'), "NTFS", StringComparison.Ordinal) || serial != leaf.Volume)
                throw new IOException("runtime_binding_directory_volume_unverifiable");
            return Identity(leaf);
        }

        // ---- files ----------------------------------------------------------

        // Pins every ancestor directory and the file itself (read, no write or
        // delete sharing), then proves size, hash, single link, no reparse point
        // and an unaliased final path. The identity is read before and after the
        // hash and must not change. Returns "volume:fileindex".
        public string PinFile(string path, long size, string sha256)
        {
            string full = ValidateLocalPath(path);
            foreach (string directory in Chain(Path.GetDirectoryName(full), true))
            {
                SafeFileHandle dir = Open(directory, DirectoryReadAccess, ShareRead | ShareWrite, BackupSemantics | OpenReparsePoint);
                FileInfo dirInfo = Information(dir);
                if ((dirInfo.Attributes & AttributeReparsePoint) != 0 || (dirInfo.Attributes & AttributeDirectory) == 0)
                    throw new IOException("runtime_binding_directory_not_plain: " + directory);
                CheckFinalPath(dir, directory);
            }
            SafeFileHandle handle = Open(full, GenericRead, ShareRead, OpenReparsePoint);
            string before = CheckFile(handle, full);
            using (FileStream stream = new FileStream(new SafeFileHandle(handle.DangerousGetHandle(), false), FileAccess.Read))
            {
                if (stream.Length != size) throw new IOException("runtime_binding_file_size_changed: " + full);
                using (SHA256 hash = SHA256.Create())
                {
                    string actual = BitConverter.ToString(hash.ComputeHash(stream)).Replace("-", "").ToLowerInvariant();
                    if (!string.Equals(actual, sha256, StringComparison.Ordinal)) throw new IOException("runtime_binding_file_hash_changed: " + full);
                }
            }
            if (CheckFile(handle, full) != before) throw new IOException("runtime_binding_file_identity_changed: " + full);
            return before;
        }

        // A small runtime record (owner record), read without blocking the Host:
        // shared read/write/delete so the Host can still rewrite or archive it.
        // The caller re-reads it at the end and compares the bytes.
        public static byte[] ReadRecord(string path, int maxBytes)
        {
            string full = ValidateLocalPath(path);
            using (SafeFileHandle handle = OpenUnpinned(full, GenericRead, ShareRead | ShareWrite | 4u, OpenReparsePoint))
            {
                CheckFile(handle, full);
                using (FileStream stream = new FileStream(handle, FileAccess.Read))
                {
                    if (stream.Length > maxBytes) throw new IOException("runtime_binding_record_too_large");
                    byte[] bytes = new byte[(int)stream.Length];
                    int read = 0;
                    while (read < bytes.Length)
                    {
                        int n = stream.Read(bytes, read, bytes.Length - read);
                        if (n <= 0) throw new IOException("runtime_binding_record_truncated");
                        read += n;
                    }
                    return bytes;
                }
            }
        }

        // Sharing does not cover the metadata-write class, so every pinned
        // object is re-checked at the end: still no reparse point and still the
        // same final path. A conversion during verification is refused.
        public void VerifyPinsUnchanged()
        {
            for (int index = 0; index < _pins.Count; index++)
            {
                FileInfo info = Information(_pins[index]);
                if ((info.Attributes & AttributeReparsePoint) != 0) throw new IOException("runtime_binding_pin_became_reparse_point: " + _pinPaths[index]);
                CheckFinalPath(_pins[index], _pinPaths[index]);
            }
        }

        // ---- PR10A startup gate -----------------------------------------------

        // The PR10A gate name for a runtime directory kernel identity, derived
        // exactly as WindowsRouterStartupGate.Acquire derives it (current user
        // SID, volume serial, file index). This verifier is never allowed to load
        // the installed Router.State.dll (package data is never executed).
        public static string StartupGateName(string directoryIdentity)
        {
            string[] parts = (directoryIdentity ?? "").Split(':');
            if (parts.Length != 2 || parts[0].Length != 8 || parts[1].Length != 16) throw new IOException("runtime_binding_directory_identity_invalid");
            string sid = WindowsIdentity.GetCurrent().User.Value;
            string material = sid + ":" + parts[0] + ":" + parts[1].Substring(0, 8) + ":" + parts[1].Substring(8, 8);
            using (SHA256 hash = SHA256.Create())
                return "Global\\CodexManager.Router.Startup.v1." + BitConverter.ToString(hash.ComputeHash(Encoding.UTF8.GetBytes(material))).Replace("-", "");
        }

        // The process that currently OWNS the PR10A startup gate of this exact
        // directory identity: -1 = no gate object exists, 0 = the object exists
        // but nobody owns it (unheld or abandoned), otherwise the owning PID as
        // reported by the kernel for the owning thread. A Host owns its gate on a
        // dedicated thread for its whole lifetime (WindowsRouterStartupGate), so
        // an owner PID equal to the bound process proves that process holds the
        // gate of this runtime directory. Existence alone proves nothing.
        // Opened for MUTANT_QUERY_STATE | SYNCHRONIZE only and never waited on:
        // the probe can neither acquire, block nor release the gate. Any query
        // failure (including an unsupported information class) throws.
        public static long StartupGateOwner(string directoryIdentity)
        {
            IntPtr handle = OpenMutexW(MutantQueryState | Synchronize, false, StartupGateName(directoryIdentity));
            if (handle == IntPtr.Zero)
            {
                int error = Marshal.GetLastWin32Error();
                if (error == 2) return -1;
                throw new IOException("runtime_binding_gate_unverifiable: open " + error);
            }
            try
            {
                byte[] basic = new byte[8];
                int returned;
                int status = NtQueryMutant(handle, 0, basic, basic.Length, out returned);
                if (status != 0 || returned < 6) throw new IOException("runtime_binding_gate_unverifiable: basic 0x" + status.ToString("x8"));
                byte[] owner = new byte[16];
                status = NtQueryMutant(handle, 1, owner, owner.Length, out returned);
                if (status != 0 || returned != 16) throw new IOException("runtime_binding_gate_unverifiable: owner 0x" + status.ToString("x8"));
                int count = BitConverter.ToInt32(basic, 0);
                long ownerPid = BitConverter.ToInt64(owner, 0);
                long ownerThread = BitConverter.ToInt64(owner, 8);
                if (count > 0 || basic[5] != 0) return ownerPid == 0 && ownerThread == 0 ? 0 : Fail("unowned gate reports an owner");
                if (ownerPid <= 0 || ownerPid > int.MaxValue || ownerThread <= 0) return Fail("owned gate without an owner");
                return ownerPid;
            }
            finally { CloseHandle(handle); }
        }

        private static long Fail(string detail) { throw new IOException("runtime_binding_gate_unverifiable: " + detail); }

        // ---- process --------------------------------------------------------

        // Opens the process for limited query and synchronize only. The result
        // is "opened", "absent" (no such process) or "unverifiable:<error>".
        public string OpenHostProcess(int processId)
        {
            if (_process != null) throw new InvalidOperationException("process already open");
            SafeProcessHandle handle = OpenProcess(ProcessQueryLimited | Synchronize, false, processId);
            if (handle.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                return error == 87 ? "absent" : "unverifiable:" + error;
            }
            _process = handle;
            return "opened";
        }

        public long ProcessCreationUtcTicks()
        {
            long creation, exit, kernel, user;
            if (!GetProcessTimes(RequireProcess(), out creation, out exit, out kernel, out user)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return DateTime.FromFileTimeUtc(creation).Ticks;
        }

        // "running", "exited" or an exception; never a guess.
        public string ProcessState()
        {
            uint result = WaitForSingleObject(RequireProcess(), 0);
            if (result == 0x102u) return "running";
            if (result == 0u) return "exited";
            throw new Win32Exception(Marshal.GetLastWin32Error());
        }

        // The Win32 image name as the file system reports it NOW (a renamed
        // image reports its new name, not the name it was started from).
        public string ProcessImagePath()
        {
            StringBuilder name = new StringBuilder(32768);
            uint size = (uint)name.Capacity;
            if (!QueryFullProcessImageNameW(RequireProcess(), 0, name, ref size)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return name.ToString();
        }

        public void Dispose()
        {
            if (_process != null) { _process.Dispose(); _process = null; }
            for (int index = _pins.Count - 1; index >= 0; index--) _pins[index].Dispose();
            _pins.Clear();
            _pinPaths.Clear();
        }

        // ---- helpers --------------------------------------------------------

        private SafeProcessHandle RequireProcess()
        {
            if (_process == null) throw new InvalidOperationException("process not open");
            return _process;
        }

        private SafeFileHandle Open(string path, uint access, uint share, uint flags)
        {
            SafeFileHandle handle = CreateFileW(path, access, share, IntPtr.Zero, OpenExisting, flags, IntPtr.Zero);
            if (handle.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new IOException("runtime_binding_open_refused: " + path + " (" + error + ")");
            }
            _pins.Add(handle);
            _pinPaths.Add(path);
            return handle;
        }

        private static SafeFileHandle OpenUnpinned(string path, uint access, uint share, uint flags)
        {
            SafeFileHandle handle = CreateFileW(path, access, share, IntPtr.Zero, OpenExisting, flags, IntPtr.Zero);
            if (handle.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new IOException("runtime_binding_open_refused: " + path + " (" + error + ")");
            }
            return handle;
        }

        private static string ValidateLocalPath(string path)
        {
            if (string.IsNullOrWhiteSpace(path) || !Path.IsPathFullyQualified(path) || path.StartsWith(@"\\", StringComparison.Ordinal) || path.Contains("/"))
                throw new IOException("runtime_binding_path_not_local_absolute");
            string full = Path.GetFullPath(path);
            if (!string.Equals(full, path, StringComparison.Ordinal) || full.EndsWith(@"\", StringComparison.Ordinal))
                throw new IOException("runtime_binding_path_not_canonical");
            string drive = Path.GetPathRoot(full);
            if (drive == null || drive.Length != 3 || GetDriveTypeW(drive) != 3) throw new IOException("runtime_binding_path_not_local_fixed");
            return full;
        }

        // Root-first list of the directory and its ancestors (drive root excluded).
        private static IEnumerable<string> Chain(string directory, bool includeSelf)
        {
            List<string> chain = new List<string>();
            for (string current = includeSelf ? directory : Path.GetDirectoryName(directory); current != null; current = Path.GetDirectoryName(current))
            {
                if (current.Length <= 3) break;
                chain.Add(current);
            }
            chain.Reverse();
            return chain;
        }

        private static FileInfo Information(SafeFileHandle handle)
        {
            FileInfo info;
            if (!GetFileInformationByHandle(handle, out info)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return info;
        }

        private static void CheckFinalPath(SafeFileHandle handle, string expected)
        {
            StringBuilder final = new StringBuilder(32768);
            uint length = GetFinalPathNameByHandleW(handle, final, (uint)final.Capacity, 0);
            if (length == 0 || length >= final.Capacity) throw new IOException("runtime_binding_final_path_unverifiable: " + expected);
            string resolved = final.ToString();
            if (resolved.StartsWith(@"\\?\", StringComparison.Ordinal)) resolved = resolved.Substring(4);
            if (!string.Equals(resolved, expected, StringComparison.OrdinalIgnoreCase))
                throw new IOException("runtime_binding_path_replaced_or_aliased: " + expected);
        }

        private static string CheckFile(SafeFileHandle handle, string path)
        {
            FileInfo info = Information(handle);
            if ((info.Attributes & (AttributeReparsePoint | AttributeDirectory)) != 0 || info.Links != 1)
                throw new IOException("runtime_binding_file_not_plain: " + path);
            CheckFinalPath(handle, path);
            return Identity(info);
        }

        private static string Identity(FileInfo info)
        {
            return info.Volume.ToString("x8") + ":" + info.IndexHigh.ToString("x8") + info.IndexLow.ToString("x8");
        }
    }
}
