using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Rasm.Storage.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class NativeFiles {
    private const int DarwinAtFdCwd = -2;
    private const int LinuxAtFdCwd = -100;
    private const uint DarwinRenameExcl = 0x0000_0004u;
    private const uint LinuxRenameNoReplace = 1u;
    private const uint DirectoryMode = 0x1C0u;
    private const int DarwinCloseOnExec = 0x0100_0000;
    private const int LinuxCloseOnExec = 0x0008_0000;
    private const int DarwinFullFsync = 51;
    private const int DarwinNameMax = 4;
    private const int LinuxNameMax = 3;
    private const int DarwinCaseSensitive = 11;
    private const int PermDenied = 1;
    private const int NoEntry = 2;
    private const int Interrupted = 4;
    private const int LinuxWouldBlock = 11;
    private const int AccessDenied = 13;
    private const int Busy = 16;
    private const int Exists = 17;
    private const int CrossDevice = 18;
    private const int NotDirectory = 20;
    private const int InvalidArgument = 22;
    private const int NotTty = 25;
    private const int TextFileBusy = 26;
    private const int NoSpace = 28;
    private const int ReadOnlyFs = 30;
    private const int DarwinWouldBlock = 35;
    private const int LinuxNoSys = 38;
    private const int DarwinNotSupported = 45;
    private const int DarwinOverQuota = 69;
    private const int DarwinStale = 70;
    private const int LinuxOpNotSupported = 95;
    private const int DarwinOpNotSupported = 102;
    private const int LinuxStale = 116;
    private const int LinuxOverQuota = 122;
    private const int AtSymlinkNoFollow = 0x0100;
    private const int AtEmptyPath = 0x1000;
    private const uint StatxBasicMask = 0x0101u;
    private const ushort FileTypeMask = 0xF000;
    private const ushort RegularFile = 0x8000;
    private const uint WinReplaceExisting = 0x1u;
    private const uint FileReadAttributes = 0x0080u;
    private const uint FileFlagBackupSemantics = 0x0200_0000u;
    private const uint FileFlagBackupAndReparse = 0x0220_0000u;
    private const int WinInvalidFunction = 1;
    private const int WinFileNotFound = 2;
    private const int WinPathNotFound = 3;
    private const int WinAccessDenied = 5;
    private const int WinNotSameDevice = 17;
    private const int WinSharingViolation = 32;
    private const int WinLockViolation = 33;
    private const int WinHandleDiskFull = 39;
    private const int WinNotSupported = 50;
    private const int WinFileExists = 80;
    private const int WinDiskFull = 112;
    private const int WinAlreadyExists = 183;

    private interface IFileStatus {
        public ulong VolumeId { get; }
        public ulong FileId { get; }
        public ushort Mode { get; }
    }

    [StructLayout(LayoutKind.Explicit, Size = 144)]
    private readonly struct DarwinStat : IFileStatus {
        [FieldOffset(0x00)] private readonly int _device;
        [FieldOffset(0x04)] private readonly ushort _mode;
        [FieldOffset(0x08)] private readonly ulong _inode;
        public ulong VolumeId => unchecked((uint)_device);
        public ulong FileId => _inode;
        public ushort Mode => _mode;
    }

    [StructLayout(LayoutKind.Explicit, Size = 256)]
    private readonly struct LinuxStatx : IFileStatus {
        [FieldOffset(0x1C)] private readonly ushort _mode;
        [FieldOffset(0x20)] private readonly ulong _inode;
        [FieldOffset(0x88)] private readonly uint _major;
        [FieldOffset(0x8C)] private readonly uint _minor;
        public ulong VolumeId => ((ulong)_major << 32) | _minor;
        public ulong FileId => _inode;
        public ushort Mode => _mode;
    }

    [StructLayout(LayoutKind.Explicit, Size = 52)]
    private readonly struct WinFileInfo {
        [FieldOffset(0x00)] public readonly uint Attributes;
        [FieldOffset(0x1C)] public readonly uint VolumeSerialNumber;
        [FieldOffset(0x2C)] public readonly uint FileIndexHigh;
        [FieldOffset(0x30)] public readonly uint FileIndexLow;
    }

    // --- [ANSWERS]

    internal static IO<T> OffUi<T>(IO<T> work)
        => IO.liftVAsync(env => SynchronizationContext.Current is null
            ? work.RunAsync(env)
            : new ValueTask<T>(Task.Run(() => work.RunAsync(env).AsTask(), env.Token)));

    internal static bool Missing(Error error) => StorageReason.NotFound.IsCauseOf(error) || error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>();

    internal static IO<T> Answered<T>(object subject, IO<T> access)
        => access.MapFail(error => error.Exception.Bind(static exception => exception switch {
            FileNotFoundException or DirectoryNotFoundException => Some(StorageReason.NotFound),
            UnauthorizedAccessException => Some(StorageReason.AccessDenied),
            IOException failure => Some(OperatingSystem.IsWindows()
                ? WindowsReason(failure.HResult & ushort.MaxValue)
                : UnixReason(failure.HResult, durability: false)),
            _ => Option<StorageReason>.None,
        })
            .Map<Error>(reason => Fault.Of(reason, subject, inner: error))
            .IfNone(error));

    private static (int Result, int Error) Retried(Func<int> call)
        => Enumerable.InfiniteSequence(0, 1)
            .Select(_ => {
                int result = call();
                return (Result: result, Error: result is -1 ? Marshal.GetLastPInvokeError() : 0);
            })
            .First(static attempt => attempt.Result is not -1 || attempt.Error is not Interrupted);

    private static Fin<Unit> Settled((int Result, int Error) answer, object subject, bool durability = false)
        => answer switch {
            (-1, var code) => Refusal(code, subject, durability),
            _ => unit,
        };

    private static Fault<StorageReason> Refusal(int code, object subject, bool durability = false)
        => Fault.Of(UnixReason(code, durability), subject, inner: Error.New(code, Marshal.GetPInvokeErrorMessage(code)));

    private static StorageReason UnixReason(int code, bool durability)
        => code switch {
            PermDenied or ReadOnlyFs => StorageReason.Unsupported,
            NoEntry or NotDirectory => StorageReason.NotFound,
            AccessDenied => StorageReason.AccessDenied,
            Busy or TextFileBusy => StorageReason.Contended,
            DarwinWouldBlock or DarwinStale when OperatingSystem.IsMacOS() => StorageReason.Contended,
            LinuxWouldBlock or LinuxStale when !OperatingSystem.IsMacOS() => StorageReason.Contended,
            Exists => StorageReason.Taken,
            NoSpace => StorageReason.Full,
            DarwinOverQuota when OperatingSystem.IsMacOS() => StorageReason.Full,
            LinuxOverQuota when !OperatingSystem.IsMacOS() => StorageReason.Full,
            CrossDevice => StorageReason.Invalid,
            InvalidArgument or NotTty when durability => StorageReason.Unsupported,
            InvalidArgument => StorageReason.Invalid,
            DarwinNotSupported or DarwinOpNotSupported when OperatingSystem.IsMacOS() => StorageReason.Unsupported,
            LinuxOpNotSupported or LinuxNoSys when !OperatingSystem.IsMacOS() => StorageReason.Unsupported,
            _ => StorageReason.Unavailable,
        };

    private static Fault<StorageReason> WindowsRefusal(int code, object subject)
        => Fault.Of(WindowsReason(code), subject, inner: Error.New(code, Marshal.GetPInvokeErrorMessage(code)));

    private static StorageReason WindowsReason(int code)
        => code switch {
            WinFileNotFound or WinPathNotFound => StorageReason.NotFound,
            WinAccessDenied => StorageReason.AccessDenied,
            WinSharingViolation or WinLockViolation => StorageReason.Contended,
            WinFileExists or WinAlreadyExists => StorageReason.Taken,
            WinHandleDiskFull or WinDiskFull => StorageReason.Full,
            WinNotSameDevice => StorageReason.Invalid,
            WinInvalidFunction or WinNotSupported => StorageReason.Unsupported,
            _ => StorageReason.Unavailable,
        };

    // --- [VOLUMES]

    internal static Option<long> MaxNameBytes(FolderPath folder)
        => OperatingSystem.IsWindows()
            ? None
            : Some((long)PathConf(Mounted(folder), OperatingSystem.IsMacOS() ? DarwinNameMax : LinuxNameMax)).Filter(static held => held > 0);

    internal static bool CaseSensitive(FolderPath folder)
        => !OperatingSystem.IsWindows() && (!OperatingSystem.IsMacOS() || PathConf(Mounted(folder), DarwinCaseSensitive) > 0);

    [Description("Whether other machines write to the folder too. Windows alone reports what they change")]
    internal static bool Shared(FolderPath folder) => !OperatingSystem.IsWindows() && new DriveInfo(Mounted(folder)).DriveType is DriveType.Network;

    private static string Mounted(string folder)
        => (Directory.Exists(folder), Path.GetDirectoryName(folder)) switch {
            (false, { } parent) => Mounted(parent),
            _ => folder,
        };

    // --- [IDENTITY]

    [Description("Whether both are one file, also after a restart or seen from another machine, each of which numbers a volume anew")]
    internal static bool Same(Option<(ulong VolumeId, ulong FileId)> left, Option<(ulong VolumeId, ulong FileId)> right)
        => left.Exists(held => right.Exists(other => other.FileId == held.FileId));

    internal static Fin<Option<(ulong VolumeId, ulong FileId)>> Identity(FilePath path, bool follow)
        => (OperatingSystem.IsWindows(), OperatingSystem.IsMacOS(), follow) switch {
            (true, _, _) => WindowsIdentity(path, follow),
            (_, true, true) => Identified(DarwinStatus(path, out DarwinStat stat), stat, path, missingAllowed: true),
            (_, true, false) => Identified(DarwinLinkStatus(path, out DarwinStat stat), stat, path, missingAllowed: true),
            _ => Identified(Statx(LinuxAtFdCwd, path, follow ? 0 : AtSymlinkNoFollow, StatxBasicMask, out LinuxStatx stat), stat, path, missingAllowed: true),
        };

    internal static Fin<Option<(ulong VolumeId, ulong FileId)>> Identity(SafeFileHandle handle, object subject)
        => (OperatingSystem.IsWindows(), OperatingSystem.IsMacOS()) switch {
            (true, _) => WindowsHandleIdentity(handle, subject),
            (_, true) => Identified(DarwinHandleStatus(handle, out DarwinStat stat), stat, subject, missingAllowed: false),
            _ => Identified(StatxHandle(handle, "", AtEmptyPath, StatxBasicMask, out LinuxStatx stat), stat, subject, missingAllowed: false),
        };

    [Description("Identity of the file the name leads to on the server, as a network drive answers a status by name from memory for seconds")]
    internal static Fin<Option<(ulong VolumeId, ulong FileId)>> Reopened(FilePath path) {
        using SafeFileHandle handle = Opened(path).Handle;
        return handle.IsInvalid ? Option<(ulong VolumeId, ulong FileId)>.None : Identity(handle, path);
    }

    private static Fin<Option<(ulong VolumeId, ulong FileId)>> Identified<TStat>(int result, TStat stat, object subject, bool missingAllowed) where TStat : struct, IFileStatus
        => (result is 0 ? 0 : Marshal.GetLastPInvokeError()) switch {
            0 => Some((stat.VolumeId, stat.FileId)).Filter(_ => (stat.Mode & FileTypeMask) is RegularFile),
            NoEntry or NotDirectory when missingAllowed => Option<(ulong VolumeId, ulong FileId)>.None,
            var code => Refusal(code, subject),
        };

    private static Fin<Option<(ulong VolumeId, ulong FileId)>> WindowsIdentity(FilePath path, bool follow) {
        using SafeFileHandle handle = CreateFile(
            path,
            FileReadAttributes,
            FileShare.ReadWrite | FileShare.Delete,
            0,
            FileMode.Open,
            follow ? FileFlagBackupSemantics : FileFlagBackupAndReparse,
            0);
        return handle.IsInvalid
            ? Marshal.GetLastPInvokeError() switch {
                WinFileNotFound or WinPathNotFound => Option<(ulong VolumeId, ulong FileId)>.None,
                var error => WindowsRefusal(error, path),
            }
            : WindowsHandleIdentity(handle, path);
    }

    private static Fin<Option<(ulong VolumeId, ulong FileId)>> WindowsHandleIdentity(SafeFileHandle handle, object subject)
        => GetFileInformationByHandle(handle, out WinFileInfo info)
            ? Some((VolumeId: (ulong)info.VolumeSerialNumber, FileId: ((ulong)info.FileIndexHigh << 32) | info.FileIndexLow))
                .Filter(_ => ((FileAttributes)info.Attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint)) is FileAttributes.None)
            : WindowsRefusal(Marshal.GetLastPInvokeError(), subject);

    // --- [FOLDERS]

    internal static Option<Fin<FolderPath>> TryCreate(string candidate) {
        if (OperatingSystem.IsWindows()) {
            if (CreateDirectory(candidate, 0))
                return Some(FolderPath.From(candidate));

            int error = Marshal.GetLastPInvokeError();
            return error is WinAlreadyExists ? None : Some<Fin<FolderPath>>(WindowsRefusal(error, candidate));
        }

        return Retried(() => Mkdir(candidate, DirectoryMode)) switch {
            (0, _) => Some(FolderPath.From(candidate)),
            (_, Exists) => None,
            (_, var code) => Some<Fin<FolderPath>>(Refusal(code, candidate)),
        };
    }

    // --- [MOVES]

    internal static Fin<Unit> Move(string staged, string target, FileWriteMode mode)
        => OperatingSystem.IsWindows()
            ? MoveFile(Extended(staged), Extended(target), mode switch {
                FileWriteMode.CreateNew => 0u,
                FileWriteMode.Overwrite => WinReplaceExisting,
            }) ? unit : WindowsRefusal(Marshal.GetLastPInvokeError(), target)
            : Settled(mode switch {
                FileWriteMode.CreateNew => Exclusive(staged, target),
                FileWriteMode.Overwrite => Retried(() => Rename(staged, target)),
            }, target);

    internal static Fin<Unit> MoveNew(FolderPath staged, FolderPath target)
        => TryMoveNew(staged, target).Bind(moved => moved ? unit : Path.Exists(target) ? Fault.Of(StorageReason.Taken, target) : Move(staged, target, FileWriteMode.Overwrite));

    internal static Fin<bool> TryMoveNew(string staged, string target)
        => OperatingSystem.IsWindows()
            ? Move(staged, target, FileWriteMode.CreateNew).Map(static _ => true)
            : Exclusive(staged, target) switch {
                (0, _) => true,
                (_, DarwinNotSupported or DarwinOpNotSupported or InvalidArgument) when OperatingSystem.IsMacOS() => false,
                (_, LinuxNoSys or LinuxOpNotSupported or InvalidArgument) when !OperatingSystem.IsMacOS() => false,
                (_, var code) => Refusal(code, (Staged: staged, Target: target)),
            };

    internal static Fin<Unit> LinkNew(FilePath staged, FilePath target) => Settled(Retried(() => Link(staged, target)), (Staged: staged, Target: target));

    private static string Extended(string path)
        => path.StartsWith(@"\\?\", StringComparison.Ordinal) || path.StartsWith(@"\\.\", StringComparison.Ordinal)
            ? path
            : path.StartsWith(@"\\", StringComparison.Ordinal) ? @"\\?\UNC\" + path[2..] : @"\\?\" + path;

    private static (int Result, int Error) Exclusive(string staged, string target)
        => OperatingSystem.IsMacOS()
            ? Retried(() => DarwinRenameAtX(DarwinAtFdCwd, staged, DarwinAtFdCwd, target, DarwinRenameExcl))
            : Retried(() => LinuxRenameAt2(LinuxAtFdCwd, staged, LinuxAtFdCwd, target, LinuxRenameNoReplace));

    // --- [FLUSHES]

    internal static Fin<Unit> Flush(SafeFileHandle handle, object subject)
        => OperatingSystem.IsWindows()
            ? FlushFileBuffers(handle) ? unit : WindowsRefusal(Marshal.GetLastPInvokeError(), subject)
            : Settled((OperatingSystem.IsMacOS() ? Retried(() => Fcntl(handle, DarwinFullFsync)) : (-1, InvalidArgument)) switch {
                (-1, DarwinNotSupported or DarwinOpNotSupported or InvalidArgument or NotTty) => Retried(() => Fsync(handle)),
                var first => first,
            }, subject, durability: true);

    internal static Fin<Unit> Flush(FolderPath folder) {
        (SafeFileHandle opened, (int Result, int Error) answer) = Opened(folder);
        using SafeFileHandle handle = opened;
        return Settled(answer, folder, durability: true).Bind(_ => Settled(Retried(() => Fsync(handle)), folder, durability: true));
    }

    private static (SafeFileHandle Handle, (int Result, int Error) Answer) Opened(string path) {
        (int Result, int Error) answer = Retried(() => Open(path, OperatingSystem.IsMacOS() ? DarwinCloseOnExec : LinuxCloseOnExec));
        return (new SafeFileHandle(answer.Result, ownsHandle: true), answer);
    }

    // --- [IMPORTS]

    [LibraryImport("libc", EntryPoint = "open", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Open(string path, int flags);

    [LibraryImport("libc", EntryPoint = "mkdir", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Mkdir(string path, uint mode);

    [LibraryImport("libc", EntryPoint = "fcntl", SetLastError = true)]
    private static partial int Fcntl(SafeFileHandle handle, int command);

    [LibraryImport("libc", EntryPoint = "fsync", SetLastError = true)]
    private static partial int Fsync(SafeFileHandle handle);

    [LibraryImport("libc", EntryPoint = "rename", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Rename(string source, string target);

    [LibraryImport("libc", EntryPoint = "renameatx_np", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int DarwinRenameAtX(int fromFd, string from, int toFd, string to, uint flags);

    [LibraryImport("libc", EntryPoint = "renameat2", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int LinuxRenameAt2(int oldDirFd, string oldPath, int newDirFd, string newPath, uint flags);

    [LibraryImport("libc", EntryPoint = "link", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Link(string source, string target);

    [LibraryImport("libc", EntryPoint = "pathconf", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial nint PathConf(string path, int name);

    [LibraryImport("libc", EntryPoint = "stat", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int DarwinStatus(string path, out DarwinStat stat);

    [LibraryImport("libc", EntryPoint = "lstat", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int DarwinLinkStatus(string path, out DarwinStat stat);

    [LibraryImport("libc", EntryPoint = "fstat", SetLastError = true)]
    private static partial int DarwinHandleStatus(SafeFileHandle handle, out DarwinStat stat);

    [LibraryImport("libc", EntryPoint = "statx", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Statx(int dirfd, string path, int flags, uint mask, out LinuxStatx stat);

    [LibraryImport("libc", EntryPoint = "statx", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int StatxHandle(SafeFileHandle dirfd, string path, int flags, uint mask, out LinuxStatx stat);

    [LibraryImport("kernel32", EntryPoint = "CreateFileW", StringMarshalling = StringMarshalling.Utf16, SetLastError = true)]
    private static partial SafeFileHandle CreateFile(string path, uint access, FileShare share, nint security, FileMode disposition, uint flags, nint template);

    [LibraryImport("kernel32", EntryPoint = "MoveFileExW", StringMarshalling = StringMarshalling.Utf16, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool MoveFile(string path, string target, uint flags);

    [LibraryImport("kernel32", EntryPoint = "CreateDirectoryW", StringMarshalling = StringMarshalling.Utf16, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool CreateDirectory(string path, nint security);

    [LibraryImport("kernel32", EntryPoint = "FlushFileBuffers", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool FlushFileBuffers(SafeFileHandle handle);

    [LibraryImport("kernel32", EntryPoint = "GetFileInformationByHandle", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool GetFileInformationByHandle(SafeFileHandle handle, out WinFileInfo info);
}
