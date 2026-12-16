using Mono.Unix;
using Mono.Unix.Native;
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

public static class FilePublication {
    private static readonly HashMap<Errno, DataReason> s_refusals = HashMap(
        (Errno.EEXIST, DataReason.Taken),
        (Errno.EXDEV, DataReason.Invalid),
        (Errno.EPERM, DataReason.Unsupported),
        (Errno.EOPNOTSUPP, DataReason.Unsupported),
        (Errno.EACCES, DataReason.AccessDenied),
        (Errno.ENOENT, DataReason.NotFound),
        (Errno.ENOTDIR, DataReason.NotFound));

    // --- [WRITES]

    public static IO<Unit> Write(FilePath path, Func<Stream, IO<Unit>> encode, FileWriteMode mode = FileWriteMode.Overwrite,
        Durability durability = Durability.ContentAndDirectory) => Staged(path.Folder, durability, encode, (staged, _) => Publish(staged, path, mode, durability));

    public static IO<Unit> Write<T>(FilePath path, T value, StoreCodec<T> codec, FileWriteMode mode = FileWriteMode.Overwrite,
        Durability durability = Durability.ContentAndDirectory) => IO.lift(codec.Encode(value)).Bind(encoded => Write(path, Writing(encoded.Bytes), mode, durability));

    public static IO<Unit> Publish(FilePath staged, FilePath target, FileWriteMode mode = FileWriteMode.Overwrite, Durability durability = Durability.ContentAndDirectory)
        => Answered(target, Claimed(staged, target, mode, None).Bind(static claim => claim.Clear).Bind(_ => Flushed(target.Folder, durability)));

    public static IO<Unit> Together(Seq<(FilePath Staged, FilePath Target)> files, FileWriteMode mode = FileWriteMode.CreateNew,
        Durability durability = Durability.ContentAndDirectory)
        => Answered(files.Map(static file => file.Target),
            from claims in files
                .FoldM(Seq<(IO<Unit> Undo, IO<Unit> Clear)>(), (held, file) => IO.lift(() => Scratch(file.Target.Folder))
                    .Bind(backup => Claimed(file.Staged, file.Target, mode, Some(backup)))
                    .Map(claim => held.Add(claim))
                    .IfFail(error => held.Rev().MapM(static claim => claim.Undo).Bind(_ => IO.fail<Seq<(IO<Unit> Undo, IO<Unit> Clear)>>(error))))
                .Uninterruptible()
            from cleared in claims.MapM(static claim => claim.Clear)
            from flushed in files.Map(static file => file.Target.Folder).Distinct().MapM(folder => Flushed(folder, durability))
            select unit);

    // --- [READS]

    public static IO<Option<T>> Read<T>(FilePath path, StoreCodec<T> codec)
        => Answered(path, IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token))
            .Map(static bytes => Some(bytes))
            .Catch(static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(Option<byte[]>.None))
            .Bind(found => IO.lift(found.Traverse(bytes => codec.Decode(new EncodedBytes(codec.Kind, bytes))).As())));

    // --- [STAGING]

    internal static FileExtension Temporary { get; } = FileExtension.Create(".tmp");

    internal static Func<Stream, IO<Unit>> Writing(ReadOnlyMemory<byte> data) => stream => IO.liftAsync(env => stream.WriteAsync(data, env.Token).AsTask().ToUnit());

    internal static IO<TResult> Staged<T, TResult>(FolderPath folder, Durability durability, Func<Stream, IO<T>> encode, Func<FilePath, T, IO<TResult>> publish)
        => Answered(folder, IO.lift(() => Directory.CreateDirectory(folder))
            .Bind(_ => IO.lift(() => Scratch(folder)))
            .Bind(path => use(() => new FileStream(path, new FileStreamOptions {
                Mode = FileMode.CreateNew, Access = FileAccess.Write, Share = FileShare.None, Options = FileOptions.Asynchronous,
            }))
                .Bind(stream => from encoded in encode(stream)
                                from flushed in IO.liftAsync(env => stream.FlushAsync(env.Token).ToUnit())
                                from synced in durability switch {
                                    Durability.Atomic => IO.pure(unit),
                                    Durability.Content or Durability.ContentAndDirectory => IO.lift(() => RandomAccess.FlushToDisk(stream.SafeFileHandle)),
                                }
                                select encoded)
                .Bracket()
                .Bind(value => publish(path, value))
                .Ensuring(IO.lift(() => File.Delete(path)))));

    internal static IO<Unit> Flushed(FolderPath folder, Durability durability)
        => (durability, OperatingSystem.IsWindows()) switch {
            (Durability.Atomic or Durability.Content, _) or (Durability.ContentAndDirectory, true) => IO.pure(unit),
            (Durability.ContentAndDirectory, false) => use(
                    IO.lift(() => Native(Syscall.open(folder, OpenFlags.O_RDONLY), folder)),
                    static descriptor => IO.lift(() => ignore(Syscall.close(descriptor))))
                .Bind(descriptor => IO.lift(() => Native(Syscall.fsync(descriptor), folder)))
                .Map(static _ => unit)
                .Bracket(),
        };

    internal static IO<Unit> Flushed(FilePath file, Durability durability)
        => durability switch {
            Durability.Atomic => IO.pure(unit),
            Durability.Content or Durability.ContentAndDirectory => use(() => File.OpenHandle(file, FileMode.Open, FileAccess.ReadWrite))
                .Bind(static handle => IO.lift(() => RandomAccess.FlushToDisk(handle)))
                .Bracket(),
        };

    internal static IO<Option<(ulong VolumeId, ulong FileId)>> Identity(FilePath path)
        => OperatingSystem.IsWindows()
            ? IO.pure(Option<(ulong VolumeId, ulong FileId)>.None)
            : IO.lift(Fin<Option<(ulong VolumeId, ulong FileId)>> () => (Syscall.lstat(path, out Stat attributes), Stdlib.GetLastError()) switch {
                (0, _) when (attributes.st_mode & FilePermissions.S_IFMT) is FilePermissions.S_IFREG => Some((VolumeId: attributes.st_dev, FileId: attributes.st_ino)),
                (0, _) or (_, Errno.ENOENT or Errno.ENOTDIR) => Option<(ulong VolumeId, ulong FileId)>.None,
                (_, var code) => Refusal(code, path),
            });

    internal static IO<T> Answered<T>(object subject, IO<T> access)
        => access.MapFail(error => error.Exception
            .Bind(static exception => exception switch {
                IOException { HResult: unchecked((int)0x80070050) or unchecked((int)0x800700B7) } => Some(DataReason.Taken),
                IOException { HResult: unchecked((int)0x80070011) } => Some(DataReason.Invalid),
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
            .Bind(_ => (mode, OperatingSystem.IsWindows()) switch {
                (FileWriteMode.CreateNew, false) => IO.lift(() => Native(Syscall.link(staged, target), (Staged: staged, Target: target)))
                    .Map(_ => (Undo: IO.lift(() => File.Delete(target)), Clear: IO.lift(() => File.Delete(staged)))),
                (FileWriteMode.CreateNew, true) => IO.lift(() => File.Move(staged, target, overwrite: false))
                    .Map(_ => (Undo: IO.lift(() => File.Move(target, staged)), Clear: IO.pure(unit))),
                (FileWriteMode.Overwrite, _) => backup.Match(
                    Some: kept => iff(
                        IO.lift(() => File.Exists(target)),
                        IO.lift(() => File.Replace(staged, target, kept))
                            .Map(_ => (Undo: IO.lift(() => File.Move(kept, target, overwrite: true)), Clear: IO.lift(() => File.Delete(kept)))),
                        IO.lift(() => File.Move(staged, target, overwrite: true)).Map(_ => (Undo: IO.lift(() => File.Delete(target)), Clear: IO.pure(unit)))).As(),
                    None: () => IO.lift(() => File.Move(staged, target, overwrite: true)).Map(static _ => (Undo: IO.pure(unit), Clear: IO.pure(unit)))),
            });

    private static Fin<ulong> Device(string path) => Native(Syscall.stat(path, out Stat attributes), path).Map(_ => attributes.st_dev);

    private static Fin<int> Native(int result, object subject)
        => result switch {
            -1 => Refusal(Stdlib.GetLastError(), subject),
            _ => result,
        };

    private static Fault<DataReason> Refusal(Errno code, object subject)
        => Fault.Of(s_refusals.Find(code).IfNone(DataReason.Unavailable), subject, inner: Error.New(new UnixIOException(code)));

    private static Fin<FilePath> Scratch(FolderPath folder) => FilePath.From(Path.Join(folder.To(), Path.ChangeExtension(Path.GetRandomFileName(), Temporary.To())));
}
