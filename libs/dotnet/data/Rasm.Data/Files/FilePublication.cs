using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using Rasm.Traversals;

namespace Rasm.Data.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Durability {
    Atomic,
    Content,
    ContentAndDirectory,
}

public enum FileWriteMode {
    Overwrite,
    CreateNew,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class FilePublication {

    // --- [WRITES]

    public static IO<Unit> Write(FilePath path, Func<Stream, IO<Unit>> encode, FileWriteMode mode = FileWriteMode.Overwrite,
        Durability durability = Durability.ContentAndDirectory) => Staged(path.Folder, durability, encode, (staged, _) => PublishReady(staged, path, mode, durability));

    public static IO<Unit> Write<T>(FilePath path, T value, StoreCodec<T> codec, FileWriteMode mode = FileWriteMode.Overwrite,
        Durability durability = Durability.ContentAndDirectory) => IO.lift(codec.Encode(value)).Bind(encoded => Write(path, Writing(encoded.Bytes), mode, durability));

    public static IO<Unit> Publish(FilePath staged, FilePath target, FileWriteMode mode = FileWriteMode.Overwrite, Durability durability = Durability.ContentAndDirectory)
        => Flushed(staged, durability).Bind(_ => PublishReady(staged, target, mode, durability));

    public static IO<Unit> PublishDirectory(FolderPath staged, FolderPath target, Durability durability = Durability.ContentAndDirectory)
        => (from parents in IO.lift((FolderPath.From(Path.GetDirectoryName(staged.To()) ?? staged.To()),
                FolderPath.From(Path.GetDirectoryName(target.To()) ?? target.To())).Apply(static (source, destination) => Seq(source, destination)).As())
            from ready in Flushed(staged, durability)
            from moved in Answered(target, IO.lift(() => Directory.Move(staged.To(), target.To())))
            from durable in Flushed(parents, durability)
            select unit).Uninterrupted;

    public static IO<T> Serialized<T>(FolderPath folder, NamePart purpose, IO<T> body) {
        FolderAddress address = new(folder);
        return from gate in IO.lift(address.Staged<FolderPath>(purpose.To()))
               from confined in IO.lift(() => address.Confined(gate))
               from value in FolderInterpreter.Locked(gate, body)
               select value;
    }

    internal static IO<Unit> PublishReady(FilePath staged, FilePath target, FileWriteMode mode, Durability durability)
        => Answered(target, Claimed(staged, target, mode, None)
            .Bind(claim => claim.Clear.Ensuring(Flushed(Seq(staged.Folder, target.Folder), durability)))
            .Uninterrupted);

    public static IO<Unit> Together(Seq<(FilePath Staged, FilePath Target)> files, FileWriteMode mode = FileWriteMode.CreateNew,
        Durability durability = Durability.ContentAndDirectory)
        => (from inputs in files.MapM(static file => Identity(file.Staged))
            let present = inputs.Somes()
            let staged = toHashSet(present)
            from valid in guard<Error>(staged.Count == present.Count, () => Fault.Of(DataReason.Invalid, files))
            from claims in files.FoldM(Seq<(IO<Unit> Undo, IO<Unit> Clear)>(), (held, file) => Claim(held, file, staged, mode, durability))
            from cleared in Completed(claims.Map(static claim => claim.Clear))
                .Ensuring(Flushed(files.Bind(static file => Seq(file.Staged.Folder, file.Target.Folder)), durability))
            select unit).Uninterrupted;

    private static IO<Seq<(IO<Unit> Undo, IO<Unit> Clear)>> Claim(Seq<(IO<Unit> Undo, IO<Unit> Clear)> held, (FilePath Staged, FilePath Target) file,
        HashSet<(ulong VolumeId, ulong FileId)> staged, FileWriteMode mode, Durability durability)
        => Answered(file.Target,
                from target in Identity(file.Target)
                from distinct in guard<Error>(!target.Exists(staged.Contains), () => Fault.Of(DataReason.Invalid, file.Target))
                from flushed in Flushed(file.Staged, durability)
                from backup in mode switch {
                    FileWriteMode.Overwrite => IO.lift(() => Scratch(file.Target.Folder)).Map(Some),
                    FileWriteMode.CreateNew => IO.pure(Option<FilePath>.None),
                }
                from claim in Claimed(file.Staged, file.Target, mode, backup)
                select held.Add(claim))
            .IfFail(error => Completed(held.Rev().Map(static claim => claim.Undo))
                .MapFail(rollback => error + rollback)
                .Bind(_ => IO.fail<Seq<(IO<Unit> Undo, IO<Unit> Clear)>>(error)));

    private static IO<Unit> Completed(Seq<IO<Unit>> steps)
        => steps.Map<K<IO, Unit>>(static step => step).PartitionFallible().As()
            .Bind(static result => result.Fails.IsEmpty ? IO.pure(unit) : IO.fail<Unit>(Error.Many(result.Fails)));

    // --- [READS]

    public static IO<Option<T>> Read<T>(FilePath path, StoreCodec<T> codec)
        => Answered(path, (IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token)).Map(static bytes => Some(bytes))
                | @catch(Missing, static _ => IO.pure(Option<byte[]>.None)))
            .Bind(found => IO.lift(found.Traverse(bytes => codec.Decode(new EncodedBytes(codec.Kind, bytes))).As())));

    // --- [STAGING]

    internal static FileExtension Temporary { get; } = FileExtension.Create(".tmp");

    internal static Func<Stream, IO<Unit>> Writing(ReadOnlyMemory<byte> data) => stream => IO.liftAsync(env => stream.WriteAsync(data, env.Token).AsTask().ToUnit());

    internal static IO<TResult> Staged<T, TResult>(FolderPath folder, Durability durability, Func<Stream, IO<T>> encode, Func<FilePath, T, IO<TResult>> publish)
        => Answered(folder,
            from created in IO.lift(() => Directory.CreateDirectory(folder))
            from path in IO.lift(() => Scratch(folder))
            from result in IO.lift(() => new FileStream(path, new FileStreamOptions {
                Mode = FileMode.CreateNew,
                Access = FileAccess.Write,
                Share = FileShare.None,
                Options = FileOptions.Asynchronous,
            }))
                .Using(
                    stream => (from encoded in encode(stream)
                               from flushed in IO.liftAsync(env => stream.FlushAsync(env.Token).ToUnit())
                               from synced in when(durability is not Durability.Atomic, IO.lift(() => RandomAccess.FlushToDisk(stream.SafeFileHandle))).As()
                               select encoded)
                        .Ensuring(IO.liftVAsync(() => stream.DisposeAsync().ToUnit()))
                        .Bind(value => publish(path, value)),
                    _ => IO.lift(() => File.Delete(path)))
            select result);

    internal static IO<Unit> Flushed(Seq<FolderPath> folders, Durability durability)
        => durability is Durability.ContentAndDirectory
            ? Completed(folders.Distinct().Map(folder => Flushed(folder, durability)))
            : IO.pure(unit);

    internal static IO<Unit> Flushed(FolderPath folder, Durability durability)
        => when(durability is Durability.ContentAndDirectory && !OperatingSystem.IsWindows(), use(IO.lift(Fin<SafeFileHandle> () => Retried(
                        () => Native.Open(folder, OperatingSystem.IsMacOS() ? Native.DarwinCloseOnExec : Native.LinuxCloseOnExec)) switch {
                            (not -1 and var fd, _) => new SafeFileHandle(fd, ownsHandle: true),
                            (_, var code) => Refusal(code, folder),
                        }))
                .Bind(handle => IO.lift(Fin<Unit> () => (OperatingSystem.IsMacOS() ? Retried(() => Native.Fcntl(handle, Native.DarwinFullFsync)) : (-1, Native.InvalidArgument)) switch {
                    (-1, Native.DarwinNotSupported or Native.DarwinOpNotSupported or Native.InvalidArgument or Native.NotTty) => Retried(() => Native.Fsync(handle)),
                    var first => first,
                } switch {
                    (-1, var code) => Refusal(code, folder),
                    _ => unit,
                }))
                .Bracket()).As();

    internal static IO<Unit> Flushed(FilePath file, Durability durability)
        => durability switch {
            Durability.Atomic => IO.pure(unit),
            Durability.Content or Durability.ContentAndDirectory => Answered(
                file,
                use(() => File.OpenHandle(
                        file,
                        FileMode.Open,
                        OperatingSystem.IsWindows() ? FileAccess.Write : FileAccess.Read,
                        FileShare.ReadWrite | FileShare.Delete))
                    .Bind(static handle => IO.lift(() => RandomAccess.FlushToDisk(handle)))
                    .Bracket()),
        };

    public static IO<Option<(ulong VolumeId, ulong FileId)>> Identity(FilePath path, bool follow = false)
        => OperatingSystem.IsWindows()
            ? IO.lift(() => WindowsIdentity(path, follow))
            : IO.lift(Fin<Option<(ulong VolumeId, ulong FileId)>> () => StatUnix(path, follow) switch {
                (0, _, var device, var inode, var mode) when (mode & Native.FileTypeMask) is Native.RegularFile => Some((VolumeId: device, FileId: inode)),
                (0, _, _, _, _) => Option<(ulong VolumeId, ulong FileId)>.None,
                (_, Native.NoEntry or Native.NotDirectory, _, _, _) => Option<(ulong VolumeId, ulong FileId)>.None,
                (_, var code, _, _, _) => Refusal(code, path),
            });

    internal static IO<Option<long>> MaxNameBytes(FolderPath folder)
        => OperatingSystem.IsWindows()
            ? IO.pure(Option<long>.None)
            : IO.lift(() => Some((long)Native.PathConf(Mounted(folder), OperatingSystem.IsMacOS() ? Native.DarwinNameMax : Native.LinuxNameMax))
                .Filter(static held => held > 0));

    internal static bool Missing(Error error) => DataReason.NotFound.IsCauseOf(error) || error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>();

    internal static IO<T> Answered<T>(object subject, IO<T> access)
        => access.MapFail(error => error.Exception
            .Bind(static exception => exception switch {
                FileNotFoundException or DirectoryNotFoundException => Some(DataReason.NotFound),
                IOException { HResult: unchecked((int)0x80070050) or unchecked((int)0x800700B7) or Native.Exists } => Some(DataReason.Taken),
                IOException { HResult: unchecked((int)0x80070011) or Native.CrossDevice } => Some(DataReason.Invalid),
                UnauthorizedAccessException => Some(DataReason.AccessDenied),
                IOException => Some(DataReason.Unavailable),
                _ => Option<DataReason>.None,
            })
            .Map<Error>(reason => Fault.Of(reason, subject, inner: error))
            .IfNone(error));

    private static IO<(IO<Unit> Undo, IO<Unit> Clear)> Claimed(FilePath staged, FilePath target, FileWriteMode mode, Option<FilePath> backup)
        => IO.lift(() => OperatingSystem.IsWindows()
                ? Fault.Unless(string.Equals(Path.GetPathRoot(staged.To()), Path.GetPathRoot(target.To()), StringComparison.OrdinalIgnoreCase), DataReason.Invalid,
                    (Staged: staged, Target: target))
                : from source in Device(staged)
                  from folder in Device(target.Folder)
                  from same in Fault.Unless(source == folder, DataReason.Invalid, (Staged: staged, Target: target))
                  select same)
            .Bind(_ => mode switch {
                FileWriteMode.CreateNew => Created(staged, target),
                FileWriteMode.Overwrite => backup.Match(
                    Some: kept => Replaced(staged, target, kept),
                    None: () => IO.lift(() => File.Move(staged, target, overwrite: true)).Map(static _ => (Undo: IO.pure(unit), Clear: IO.pure(unit)))),
            });

    private static IO<(IO<Unit> Undo, IO<Unit> Clear)> Created(FilePath staged, FilePath target)
        => OperatingSystem.IsWindows()
            ? IO.lift(() => File.Move(staged, target)).Map(_ => (Undo: Answered(target, IO.lift(() => File.Move(target, staged))), Clear: IO.pure(unit)))
            : Linked(staged, target)
                .Map(_ => (Undo: Answered(target, IO.lift(() => File.Delete(target))), Clear: Answered(staged, IO.lift(() => File.Delete(staged)))));

    private static IO<Unit> Linked(FilePath staged, FilePath target)
#if NET11_0_OR_GREATER
        => IO.lift(() => File.CreateHardLink(target, staged))
            .Map(static _ => unit)
            .MapFail(error => error.Exception.Map(thrown => thrown switch {
                UnauthorizedAccessException { InnerException: IOException { HResult: Native.PermDenied } } => Refusal(Native.PermDenied, target),
                IOException { HResult: Native.DarwinNotSupported or Native.DarwinOpNotSupported or Native.LinuxOpNotSupported } failure => Refusal(failure.HResult, target),
                _ => error,
            }).IfNone(error));
#else
        => IO.lift(Fin<Unit> () => Retried(() => Native.Link(staged, target)) switch {
            (not -1, _) => unit,
            (_, var code) => Refusal(code, (Staged: staged, Target: target)),
        });
#endif

    private static IO<(IO<Unit> Undo, IO<Unit> Clear)> Replaced(FilePath staged, FilePath target, FilePath backup)
        => IO.lift(() => File.Replace(staged, target, backup))
            .Map(_ => (Undo: Answered(target, IO.lift(() => File.Replace(backup, target, staged))), Clear: Answered(backup, IO.lift(() => File.Delete(backup)))))
            | @catch(static error => error.HasException<FileNotFoundException>(), _ => Created(staged, target));

    private static Fin<Option<(ulong VolumeId, ulong FileId)>> WindowsIdentity(FilePath path, bool follow) {
        using SafeFileHandle handle = Native.CreateFile(
            path,
            Native.FileReadAttributes,
            FileShare.ReadWrite | FileShare.Delete,
            0,
            FileMode.Open,
            follow ? 0u : Native.FileFlagBackupAndReparse,
            0);
        if (handle.IsInvalid) {
            int openError = Marshal.GetLastPInvokeError();
            return openError switch {
                Native.WinFileNotFound or Native.WinPathNotFound => Option<(ulong VolumeId, ulong FileId)>.None,
                Native.WinAccessDenied => Fault.Of(DataReason.AccessDenied, path, inner: Error.New(openError, Marshal.GetPInvokeErrorMessage(openError))),
                _ => Fault.Of(DataReason.Unavailable, path, inner: Error.New(openError, Marshal.GetPInvokeErrorMessage(openError))),
            };
        }

        if (!Native.GetFileInformationByHandle(handle, out Native.WinFileInfo info)) {
            int infoError = Marshal.GetLastPInvokeError();
            return Fault.Of(DataReason.Unavailable, path, inner: Error.New(infoError, Marshal.GetPInvokeErrorMessage(infoError)));
        }

        return ((FileAttributes)info.Attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint)) is FileAttributes.None
            ? Some((VolumeId: (ulong)info.VolumeSerialNumber, FileId: ((ulong)info.FileIndexHigh << 32) | info.FileIndexLow))
            : Option<(ulong VolumeId, ulong FileId)>.None;
    }

    private static (int Result, int Error, ulong Device, ulong Inode, ushort Mode) StatUnix(string path, bool follow) {
        (int result, ulong device, ulong inode, ushort mode) = (OperatingSystem.IsMacOS(), RuntimeInformation.ProcessArchitecture, follow) switch {
            (true, Architecture.Arm64, true) => (Native.DarwinStatArm64(path, out Native.DarwinStat stat), unchecked((uint)stat.Dev), stat.Ino, stat.Mode),
            (true, Architecture.Arm64, false) => (Native.DarwinLStatArm64(path, out Native.DarwinStat stat), unchecked((uint)stat.Dev), stat.Ino, stat.Mode),
            (true, _, true) => (Native.DarwinStatX64(path, out Native.DarwinStat stat), unchecked((uint)stat.Dev), stat.Ino, stat.Mode),
            (true, _, false) => (Native.DarwinLStatX64(path, out Native.DarwinStat stat), unchecked((uint)stat.Dev), stat.Ino, stat.Mode),
            (false, _, _) => (
                Native.Statx(Native.AtFdCwd, path, follow ? 0 : Native.AtSymlinkNoFollow, Native.StatxBasicMask, out Native.LinuxStatx info),
                ((ulong)info.DevMajor << 32) | info.DevMinor,
                info.Ino,
                info.Mode),
        };
        return (result, result is 0 ? 0 : Marshal.GetLastPInvokeError(), device, inode, mode);
    }

    private static (int Result, int Error) Retried(Func<int> call)
        => Enumerable.InfiniteSequence(0, 1)
            .Select(_ => {
                int result = call();
                return (Result: result, Error: result is -1 ? Marshal.GetLastPInvokeError() : 0);
            })
            .First(static attempt => attempt.Result is not -1 || attempt.Error is not Native.Interrupted);

    private static Fin<ulong> Device(string path)
        => StatUnix(path, follow: true) switch {
            (0, _, var device, _, _) => device,
            (_, var code, _, _, _) => Refusal(code, path),
        };

    private static Fault<DataReason> Refusal(int code, object subject)
        => Fault.Of(
            code switch {
                Native.PermDenied => DataReason.Unsupported,
                Native.NoEntry or Native.NotDirectory => DataReason.NotFound,
                Native.AccessDenied => DataReason.AccessDenied,
                Native.Exists => DataReason.Taken,
                Native.CrossDevice => DataReason.Invalid,
                Native.DarwinNotSupported or Native.DarwinOpNotSupported when OperatingSystem.IsMacOS() => DataReason.Unsupported,
                Native.LinuxOpNotSupported when !OperatingSystem.IsMacOS() => DataReason.Unsupported,
                _ => DataReason.Unavailable,
            },
            subject,
            inner: Error.New(code, Marshal.GetPInvokeErrorMessage(code)));

    private static string Mounted(string folder)
        => (Directory.Exists(folder), Path.GetDirectoryName(folder)) switch {
            (false, { } parent) => Mounted(parent),
            _ => folder,
        };

    private static Fin<FilePath> Scratch(FolderPath folder) => FilePath.From(Path.Join(folder.To(), Path.ChangeExtension(Path.GetRandomFileName(), Temporary.To())));

    // --- [NATIVES]

    private static partial class Native {
        internal const int DarwinCloseOnExec = 0x0100_0000;
        internal const int LinuxCloseOnExec = 0x0008_0000;
        internal const int DarwinFullFsync = 51;
        internal const int DarwinNameMax = 4;
        internal const int LinuxNameMax = 3;
        internal const int PermDenied = 1;
        internal const int NoEntry = 2;
        internal const int Interrupted = 4;
        internal const int AccessDenied = 13;
        internal const int Exists = 17;
        internal const int CrossDevice = 18;
        internal const int NotDirectory = 20;
        internal const int InvalidArgument = 22;
        internal const int NotTty = 25;
        internal const int DarwinNotSupported = 45;
        internal const int LinuxOpNotSupported = 95;
        internal const int DarwinOpNotSupported = 102;
        internal const int AtFdCwd = -100;
        internal const int AtSymlinkNoFollow = 0x0100;
        internal const uint StatxBasicMask = 0x0101u;
        internal const ushort FileTypeMask = 0xF000;
        internal const ushort RegularFile = 0x8000;
        internal const uint FileReadAttributes = 0x0080u;
        internal const uint FileFlagBackupAndReparse = 0x0220_0000u;
        internal const int WinFileNotFound = 2;
        internal const int WinPathNotFound = 3;
        internal const int WinAccessDenied = 5;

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

        [LibraryImport("libc", EntryPoint = "fcntl", SetLastError = true)]
        internal static partial int Fcntl(SafeFileHandle handle, int command);

        [LibraryImport("libc", EntryPoint = "fsync", SetLastError = true)]
        internal static partial int Fsync(SafeFileHandle handle);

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

        [LibraryImport("libc", EntryPoint = "statx", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        internal static partial int Statx(int dirfd, string path, int flags, uint mask, out LinuxStatx stat);

        [LibraryImport("kernel32", EntryPoint = "CreateFileW", StringMarshalling = StringMarshalling.Utf16, SetLastError = true)]
        internal static partial SafeFileHandle CreateFile(string path, uint access, FileShare share, nint security, FileMode disposition, uint flags, nint template);

        [LibraryImport("kernel32", EntryPoint = "GetFileInformationByHandle", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static partial bool GetFileInformationByHandle(SafeFileHandle handle, out WinFileInfo info);
    }
}
