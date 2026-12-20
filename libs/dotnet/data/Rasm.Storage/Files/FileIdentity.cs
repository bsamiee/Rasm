using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Rasm.Storage.Files;

public static partial class FilePublication {
    public static IO<Option<(ulong VolumeId, ulong FileId)>> Identity(FilePath path, bool follow = false)
        => IO.lift(() => PathIdentity(path, follow));

    internal static Fin<Option<(ulong VolumeId, ulong FileId)>> PathIdentity(FilePath path, bool follow = false)
        => OperatingSystem.IsWindows()
            ? WindowsIdentity(path, follow)
            : UnixIdentity(StatUnix(path, follow), path, missingAllowed: true);

    public static IO<Option<(ulong VolumeId, ulong FileId)>> Identity(SafeFileHandle handle, object subject)
        => IO.lift(() => HandleIdentity(handle, subject));

    internal static Fin<Option<(ulong VolumeId, ulong FileId)>> HandleIdentity(SafeFileHandle handle, object subject)
        => OperatingSystem.IsWindows()
            ? WindowsHandleIdentity(handle, subject)
            : UnixIdentity(StatHandleUnix(handle), subject, missingAllowed: false);

    private static Fin<Option<(ulong VolumeId, ulong FileId)>> UnixIdentity((int Result, int Error, ulong Device, ulong Inode, ushort Mode) stat,
        object subject, bool missingAllowed)
        => stat switch {
            (0, _, var device, var inode, var mode) => Some((VolumeId: device, FileId: inode)).Filter(_ => (mode & Native.FileTypeMask) is Native.RegularFile),
            (_, Native.NoEntry or Native.NotDirectory, _, _, _) when missingAllowed => Option<(ulong VolumeId, ulong FileId)>.None,
            (_, var code, _, _, _) => Refusal(code, subject),
        };

    internal static IO<Option<long>> MaxNameBytes(FolderPath folder)
        => OperatingSystem.IsWindows()
            ? IO.pure(Option<long>.None)
            : IO.lift(() => Some((long)Native.PathConf(Mounted(folder), OperatingSystem.IsMacOS() ? Native.DarwinNameMax : Native.LinuxNameMax))
                .Filter(static held => held > 0));

    private static Fin<Option<(ulong VolumeId, ulong FileId)>> WindowsIdentity(FilePath path, bool follow) {
        using SafeFileHandle handle = Native.CreateFile(
            path,
            Native.FileReadAttributes,
            FileShare.ReadWrite | FileShare.Delete,
            0,
            FileMode.Open,
            follow ? Native.FileFlagBackupSemantics : Native.FileFlagBackupAndReparse,
            0);
        return handle.IsInvalid
            ? Marshal.GetLastPInvokeError() switch {
                Native.WinFileNotFound or Native.WinPathNotFound => Option<(ulong VolumeId, ulong FileId)>.None,
                var error => WindowsRefusal(error, path),
            }
            : WindowsHandleIdentity(handle, path);
    }

    private static Fin<Option<(ulong VolumeId, ulong FileId)>> WindowsHandleIdentity(SafeFileHandle handle, object subject)
        => Native.GetFileInformationByHandle(handle, out Native.WinFileInfo info)
            ? Some((VolumeId: (ulong)info.VolumeSerialNumber, FileId: ((ulong)info.FileIndexHigh << 32) | info.FileIndexLow))
                .Filter(_ => ((FileAttributes)info.Attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint)) is FileAttributes.None)
            : WindowsRefusal(Marshal.GetLastPInvokeError(), subject);

    private static (int Result, int Error, ulong Device, ulong Inode, ushort Mode) StatUnix(string path, bool follow) {
        (int result, ulong device, ulong inode, ushort mode) = (OperatingSystem.IsMacOS(), RuntimeInformation.ProcessArchitecture, follow) switch {
            (true, Architecture.Arm64, true) => (Native.DarwinStatArm64(path, out Native.DarwinStat stat), unchecked((uint)stat.Dev), stat.Ino, stat.Mode),
            (true, Architecture.Arm64, false) => (Native.DarwinLStatArm64(path, out Native.DarwinStat stat), unchecked((uint)stat.Dev), stat.Ino, stat.Mode),
            (true, _, true) => (Native.DarwinStatX64(path, out Native.DarwinStat stat), unchecked((uint)stat.Dev), stat.Ino, stat.Mode),
            (true, _, false) => (Native.DarwinLStatX64(path, out Native.DarwinStat stat), unchecked((uint)stat.Dev), stat.Ino, stat.Mode),
            (false, _, _) => (
                Native.Statx(Native.LinuxAtFdCwd, path, follow ? 0 : Native.AtSymlinkNoFollow, Native.StatxBasicMask, out Native.LinuxStatx info),
                ((ulong)info.DevMajor << 32) | info.DevMinor,
                info.Ino,
                info.Mode),
        };
        return (result, result is 0 ? 0 : Marshal.GetLastPInvokeError(), device, inode, mode);
    }

    private static (int Result, int Error, ulong Device, ulong Inode, ushort Mode) StatHandleUnix(SafeFileHandle handle) {
        (int result, ulong device, ulong inode, ushort mode) = (OperatingSystem.IsMacOS(), RuntimeInformation.ProcessArchitecture) switch {
            (true, Architecture.Arm64) => (Native.DarwinFStatArm64(handle, out Native.DarwinStat stat), unchecked((uint)stat.Dev), stat.Ino, stat.Mode),
            (true, _) => (Native.DarwinFStatX64(handle, out Native.DarwinStat stat), unchecked((uint)stat.Dev), stat.Ino, stat.Mode),
            (false, _) => (
                Native.StatxHandle(handle, "", Native.AtEmptyPath, Native.StatxBasicMask, out Native.LinuxStatx info),
                ((ulong)info.DevMajor << 32) | info.DevMinor,
                info.Ino,
                info.Mode),
        };
        return (result, result is 0 ? 0 : Marshal.GetLastPInvokeError(), device, inode, mode);
    }

    private static Fin<ulong> Device(string path)
        => StatUnix(path, follow: true) switch {
            (0, _, var device, _, _) => device,
            (_, var code, _, _, _) => Refusal(code, path),
        };
}
