using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Rasm.Storage.Files;

public static partial class FilePublication {
    private static partial class Native {
        internal const int DarwinAtFdCwd = -2;
        internal const int LinuxAtFdCwd = -100;
        internal const uint DarwinRenameExcl = 0x0000_0004u;
        internal const uint LinuxRenameNoReplace = 1u;
        internal const uint DirectoryMode = 0x1C0u;
        internal const int DarwinCloseOnExec = 0x0100_0000;
        internal const int LinuxCloseOnExec = 0x0008_0000;
        internal const int DarwinFullFsync = 51;
        internal const int DarwinNameMax = 4;
        internal const int LinuxNameMax = 3;
        internal const int DarwinCaseSensitive = 11;
        internal const int PermDenied = 1;
        internal const int NoEntry = 2;
        internal const int Interrupted = 4;
        internal const int LinuxWouldBlock = 11;
        internal const int AccessDenied = 13;
        internal const int Busy = 16;
        internal const int Exists = 17;
        internal const int CrossDevice = 18;
        internal const int NotDirectory = 20;
        internal const int InvalidArgument = 22;
        internal const int NotTty = 25;
        internal const int TextFileBusy = 26;
        internal const int NoSpace = 28;
        internal const int ReadOnlyFs = 30;
        internal const int DarwinWouldBlock = 35;
        internal const int LinuxNoSys = 38;
        internal const int DarwinNotSupported = 45;
        internal const int DarwinQuota = 69;
        internal const int LinuxOpNotSupported = 95;
        internal const int DarwinOpNotSupported = 102;
        internal const int LinuxQuota = 122;
        internal const int AtSymlinkNoFollow = 0x0100;
        internal const int AtEmptyPath = 0x1000;
        internal const uint StatxBasicMask = 0x0101u;
        internal const ushort FileTypeMask = 0xF000;
        internal const ushort RegularFile = 0x8000;
        internal const uint FileReadAttributes = 0x0080u;
        internal const uint FileFlagBackupSemantics = 0x0200_0000u;
        internal const uint FileFlagBackupAndReparse = 0x0220_0000u;
        internal const int WinInvalidFunction = 1;
        internal const int WinFileNotFound = 2;
        internal const int WinPathNotFound = 3;
        internal const int WinAccessDenied = 5;
        internal const int WinNotSameDevice = 17;
        internal const int WinSharingViolation = 32;
        internal const int WinLockViolation = 33;
        internal const int WinHandleDiskFull = 39;
        internal const int WinNotSupported = 50;
        internal const int WinFileExists = 80;
        internal const int WinDiskFull = 112;
        internal const int WinAlreadyExists = 183;
        internal const int WinHResultInvalidFunction = unchecked((int)0x80070001);
        internal const int WinHResultNotSameDevice = unchecked((int)0x80070011);
        internal const int WinHResultSharingViolation = unchecked((int)0x80070020);
        internal const int WinHResultLockViolation = unchecked((int)0x80070021);
        internal const int WinHResultNotSupported = unchecked((int)0x80070032);
        internal const int WinHResultFileExists = unchecked((int)0x80070050);
        internal const int WinHResultAlreadyExists = unchecked((int)0x800700B7);

        [StructLayout(LayoutKind.Explicit, Size = 144)]
        internal readonly struct DarwinStat {
            [FieldOffset(0x00)] public readonly int Dev;
            [FieldOffset(0x04)] public readonly ushort Mode;
            [FieldOffset(0x08)] public readonly ulong Ino;
        }

        [StructLayout(LayoutKind.Explicit, Size = 256)]
        internal readonly struct LinuxStatx {
            [FieldOffset(0x1C)] public readonly ushort Mode;
            [FieldOffset(0x20)] public readonly ulong Ino;
            [FieldOffset(0x88)] public readonly uint DevMajor;
            [FieldOffset(0x8C)] public readonly uint DevMinor;
        }

        [StructLayout(LayoutKind.Explicit, Size = 52)]
        internal readonly struct WinFileInfo {
            [FieldOffset(0x00)] public readonly uint Attributes;
            [FieldOffset(0x1C)] public readonly uint VolumeSerialNumber;
            [FieldOffset(0x2C)] public readonly uint FileIndexHigh;
            [FieldOffset(0x30)] public readonly uint FileIndexLow;
        }

        [LibraryImport("libc", EntryPoint = "open", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int Open(string path, int flags);

        [LibraryImport("libc", EntryPoint = "mkdir", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int Mkdir(string path, uint mode);

        [LibraryImport("libc", EntryPoint = "fcntl", SetLastError = true)]
        internal static partial int Fcntl(SafeFileHandle handle, int command);

        [LibraryImport("libc", EntryPoint = "fsync", SetLastError = true)]
        internal static partial int Fsync(SafeFileHandle handle);

        [LibraryImport("libc", EntryPoint = "renameatx_np", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int DarwinRenameAtX(int fromFd, string from, int toFd, string to, uint flags);

        [LibraryImport("libc", EntryPoint = "renameat2", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int LinuxRenameAt2(int oldDirFd, string oldPath, int newDirFd, string newPath, uint flags);

#if !NET11_0_OR_GREATER
        [LibraryImport("libc", EntryPoint = "link", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int Link(string source, string target);
#endif

        [LibraryImport("libc", EntryPoint = "pathconf", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial nint PathConf(string path, int name);

        [LibraryImport("libc", EntryPoint = "stat", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int DarwinStatArm64(string path, out DarwinStat stat);

        [LibraryImport("libc", EntryPoint = "lstat", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int DarwinLStatArm64(string path, out DarwinStat stat);

        [LibraryImport("libc", EntryPoint = "stat$INODE64", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int DarwinStatX64(string path, out DarwinStat stat);

        [LibraryImport("libc", EntryPoint = "lstat$INODE64", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int DarwinLStatX64(string path, out DarwinStat stat);

        [LibraryImport("libc", EntryPoint = "fstat", SetLastError = true)]
        internal static partial int DarwinFStatArm64(SafeFileHandle handle, out DarwinStat stat);

        [LibraryImport("libc", EntryPoint = "fstat$INODE64", SetLastError = true)]
        internal static partial int DarwinFStatX64(SafeFileHandle handle, out DarwinStat stat);

        [LibraryImport("libc", EntryPoint = "statx", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int Statx(int dirfd, string path, int flags, uint mask, out LinuxStatx stat);

        [LibraryImport("libc", EntryPoint = "statx", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int StatxHandle(SafeFileHandle dirfd, string path, int flags, uint mask, out LinuxStatx stat);

        [LibraryImport("kernel32", EntryPoint = "CreateFileW", StringMarshalling = StringMarshalling.Utf16, SetLastError = true)]
        internal static partial SafeFileHandle CreateFile(string path, uint access, FileShare share, nint security, FileMode disposition, uint flags, nint template);

        [LibraryImport("kernel32", EntryPoint = "CreateDirectoryW", StringMarshalling = StringMarshalling.Utf16, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static partial bool CreateDirectory(string path, nint security);

        [LibraryImport("kernel32", EntryPoint = "FlushFileBuffers", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static partial bool FlushFileBuffers(SafeFileHandle handle);

        [LibraryImport("kernel32", EntryPoint = "GetFileInformationByHandle", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static partial bool GetFileInformationByHandle(SafeFileHandle handle, out WinFileInfo info);
    }
}
