using System.IO.Pipelines;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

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
        Durability durability = Durability.ContentAndDirectory)
        => Write(path, stream => IO.lift(() => PipeWriter.Create(stream, new StreamPipeWriterOptions(leaveOpen: true)))
            .Using(writer => codec.Write(value, writer), static writer => IO.liftVAsync(() => writer.CompleteAsync().ToUnit())), mode, durability);

    public static IO<Unit> WritePath(FilePath path, Func<FilePath, IO<Unit>> encode, FileWriteMode mode = FileWriteMode.Overwrite,
        Durability durability = Durability.ContentAndDirectory, Option<FileExtension> suffix = default) {
        FileExtension extension = (suffix | path.Extension).IfNone(Temporary);
        return Answered(path,
            OffUi(IO.lift(() => Directory.CreateDirectory(path.Folder)))
                .Bind(_ => ReserveScratchDir(path.Folder).Using(
                    scratchDir =>
                        from staged in IO.lift(FilePath.From(Path.Join(scratchDir.To(), Path.ChangeExtension(Path.GetRandomFileName(), extension.To()))))
                        from encoded in encode(staged)
                        from verified in RegularFile(staged)
                        from synced in Flushed(staged, durability)
                        from moved in OffUi(Claimed(staged, path, mode, None)).Bind(static claim => OffUi(claim.Clear)).Uninterrupted
                        select unit,
                    (scratchDir, outcome) => RemoveScratchDir(scratchDir)
                        .Ensuring(when(outcome.IsSucc, Flushed(path.Folder, durability)).As()))));

        static IO<Unit> RegularFile(FilePath staged)
            => OffUi(Identity(staged, follow: false).Bind(found => found.IsSome
                ? unitIO
                : IO.lift(Fin<Unit> () => Fault.Of(
                    File.Exists(staged) || Directory.Exists(staged) || new FileInfo(staged).LinkTarget is not null ? StorageReason.Invalid : StorageReason.NotFound, staged))));
    }

    public static IO<Unit> Publish(FilePath staged, FilePath target, FileWriteMode mode = FileWriteMode.Overwrite, Durability durability = Durability.ContentAndDirectory)
        => Flushed(staged, durability).Bind(_ => PublishReady(staged, target, mode, durability));

    public static IO<Unit> PublishDirectory(FolderPath staged, FolderPath target, Durability durability = Durability.ContentAndDirectory)
        => (from parents in IO.lift((FolderPath.From(Path.GetDirectoryName(staged.To()) ?? staged.To()),
                FolderPath.From(Path.GetDirectoryName(target.To()) ?? target.To())).Apply(static (source, destination) => (Source: source, Destination: destination)).As())
            from same in OffUi(Answered(target, IO.lift(() => SameVolume(staged.To(), parents.Destination.To(), (Staged: staged, Target: target)))))
            from ready in Flushed(staged, durability)
            from moved in OffUi(Answered(target, IO.lift(() => Directory.Move(staged.To(), target.To()))))
            from durable in Flushed(Seq(parents.Source, parents.Destination), durability)
            select unit).Uninterrupted;

    public static IO<T> Serialized<T>(FolderPath folder, NamePart purpose, IO<T> body) {
        FolderAddress address = new(folder);
        return from gate in IO.lift(address.Staged<FolderPath>(purpose.To()))
               from confined in IO.lift(() => address.Confined(gate))
               from value in FolderInterpreter.Locked(gate, body)
               select value;
    }

    internal static IO<Unit> PublishReady(FilePath staged, FilePath target, FileWriteMode mode, Durability durability, Option<IO<Unit>> refused = default)
        => refused.Fold(Answered(target, OffUi(Claimed(staged, target, mode, None))),
                static (move, restore) => move.Ensuring(outcome => when(outcome.IsFail, restore).As()))
            .Bind(claim => Answered(target, OffUi(claim.Clear).Ensuring(Flushed(Seq(staged.Folder, target.Folder), durability))))
            .Uninterrupted;

    public static IO<Unit> Together(Seq<(FilePath Staged, FilePath Target)> files, FileWriteMode mode = FileWriteMode.CreateNew,
        Durability durability = Durability.ContentAndDirectory)
        => (from inputs in OffUi(files.MapM(static file => Identity(file.Staged)))
            let present = inputs.Somes()
            let staged = toHashSet(present)
            from validInputs in guard<Error>(staged.Count == present.Count, () => Fault.Of(StorageReason.Invalid, files))
            from stagedKeys in OffUi(IO.lift(() => files.Traverse(static file => CanonicalKey(file.Staged)).As()))
            from distinct in DistinctDestinations(files.Map(static file => file.Target), Some(toHashSet(stagedKeys)), Some(staged))
            from claims in files.FoldM(Seq<(IO<Unit> Undo, IO<Unit> Clear)>(), (held, file) => Claim(held, file, staged, mode, durability))
            from cleared in Completed(claims.Map(static claim => OffUi(claim.Clear)))
                .Ensuring(Flushed(files.Bind(static file => Seq(file.Staged.Folder, file.Target.Folder)), durability))
            select unit).Uninterrupted;

    private static IO<Seq<(IO<Unit> Undo, IO<Unit> Clear)>> Claim(Seq<(IO<Unit> Undo, IO<Unit> Clear)> held, (FilePath Staged, FilePath Target) file,
        HashSet<(ulong VolumeId, ulong FileId)> staged, FileWriteMode mode, Durability durability)
        => Answered(file.Target,
                from target in OffUi(Identity(file.Target, follow: true))
                from distinct in guard<Error>(!target.Exists(staged.Contains), () => Fault.Of(StorageReason.Invalid, file.Target))
                from flushed in Flushed(file.Staged, durability)
                from backup in mode switch {
                    FileWriteMode.Overwrite => IO.lift(() => Scratch(file.Target.Folder)).Map(Some),
                    FileWriteMode.CreateNew => IO.pure(Option<FilePath>.None),
                }
                from claim in OffUi(Claimed(file.Staged, file.Target, mode, backup))
                select held.Add(claim))
            .IfFail(error => Completed(held.Rev().Map(static claim => OffUi(claim.Undo)))
                .MapFail(rollback => error + rollback)
                .Bind(_ => IO.fail<Seq<(IO<Unit> Undo, IO<Unit> Clear)>>(error)));

    private static IO<Unit> Completed(Seq<IO<Unit>> steps)
        => steps.Map<K<IO, Unit>>(static step => step).PartitionFallible().As()
            .Bind(static result => result.Fails.IsEmpty ? IO.pure(unit) : IO.fail<Unit>(Error.Many(result.Fails)));

    // --- [READS]

    public static IO<Option<T>> Read<T>(FilePath path, StoreCodec<T> codec)
        => Answered(path, (use(() => new FileStream(path, new FileStreamOptions {
            Mode = FileMode.Open,
            Access = FileAccess.Read,
            Share = FileShare.Read,
            Options = FileOptions.Asynchronous | FileOptions.SequentialScan,
        })).Map(Some)
                | @catch(Missing, static _ => IO.pure(Option<FileStream>.None)))
            .Bind(found => found.TraverseM(stream => codec.Read(stream)).As())
            .Bracket());

    // --- [STAGING]

    internal static FileExtension Temporary { get; } = FileExtension.Create(".tmp");

    internal static Func<Stream, IO<Unit>> Writing(ReadOnlyMemory<byte> data) => stream => IO.liftAsync(env => stream.WriteAsync(data, env.Token).AsTask().ToUnit());

    internal static IO<T> OffUi<T>(IO<T> work)
        => IO.liftVAsync(env => SynchronizationContext.Current is null
            ? work.RunAsync(env)
            : new ValueTask<T>(Task.Run(() => work.RunAsync(env).AsTask(), env.Token)));

    internal static IO<TResult> Staged<T, TResult>(FolderPath folder, Durability durability, Func<Stream, IO<T>> encode, Func<FilePath, T, IO<TResult>> publish)
        => Answered(folder,
            from created in OffUi(IO.lift(() => Directory.CreateDirectory(folder)))
            from path in IO.lift(() => Scratch(folder))
            from result in OffUi(IO.lift(() => new FileStream(path, new FileStreamOptions {
                Mode = FileMode.CreateNew,
                Access = FileAccess.Write,
                Share = FileShare.None,
                Options = FileOptions.Asynchronous,
            })))
                .Using(
                    stream => (from encoded in encode(stream)
                               from flushed in IO.liftAsync(env => stream.FlushAsync(env.Token).ToUnit())
                               from synced in FlushHandle(stream.SafeFileHandle, path, durability)
                               select encoded)
                        .Ensuring(IO.liftVAsync(() => stream.DisposeAsync().ToUnit()))
                        .Bind(value => publish(path, value)),
                    _ => OffUi(IO.lift(() => File.Delete(path))).Uninterrupted)
            select result);

    internal static IO<FolderPath> ReserveScratchDir(FolderPath folder)
        => OffUi(Answered(folder, IO.lift(Fin<FolderPath> () => Enumerable.Range(0, 64)
            .Select(_ => TryReserveDir(Path.Join(folder.To(), Path.ChangeExtension(Path.GetRandomFileName(), Temporary.To()))))
            .FirstOrDefault(static attempt => attempt.IsSome)
            .IfNone(() => Fault.Of(StorageReason.Unavailable, folder)))));

    internal static IO<Unit> RemoveScratchDir(FolderPath folder)
        => OffUi(Answered(folder, IO.lift(() => Directory.Delete(folder, recursive: true)))
            | @catch(Missing, static _ => IO.pure(unit)));

    internal static IO<Unit> DistinctDestinations(Seq<FilePath> targets, Option<HashSet<string>> forbiddenKeys = default,
        Option<HashSet<(ulong VolumeId, ulong FileId)>> forbiddenIds = default)
        => targets.IsEmpty
            ? IO.pure(unit)
            : OffUi(
                from canonical in IO.lift(() => targets.Traverse(CanonicalKey).As())
                let allKeys = canonical.ToFrozenSet(StringComparer.Ordinal)
                from noDuplicates in guard<Error>(allKeys.Count == canonical.Count, () => Fault.Of(StorageReason.Invalid, targets))
                from noOverlap in guard<Error>(!forbiddenKeys.Exists(keys => canonical.Exists(keys.Contains)), () => Fault.Of(StorageReason.Invalid, targets))
                from noAncestors in guard<Error>(!canonical.Exists(key => HasAncestorIn(key, allKeys)), () => Fault.Of(StorageReason.Invalid, targets))
                from identities in targets.MapM(static target => Identity(target, follow: true))
                let present = identities.Somes().Strict()
                let unique = toHashSet(present)
                from noAliased in guard<Error>(unique.Count == present.Count && !forbiddenIds.Exists(ids => present.Exists(ids.Contains)), () => Fault.Of(StorageReason.Invalid, targets))
                select unit);

    internal static IO<Unit> FlushHandle(SafeFileHandle handle, object subject, Durability durability)
        => durability switch {
            Durability.Atomic => IO.pure(unit),
            Durability.Content or Durability.ContentAndDirectory => OffUi(IO.lift(() => FlushFileSync(handle, subject))),
        };

    internal static IO<Unit> Flushed(Seq<FolderPath> folders, Durability durability)
        => durability is Durability.ContentAndDirectory
            ? Completed(folders.Distinct().Map(folder => Flushed(folder, durability)))
            : IO.pure(unit);

    internal static IO<Unit> Flushed(FolderPath folder, Durability durability)
        => when(durability is Durability.ContentAndDirectory && !OperatingSystem.IsWindows(), OffUi(use(IO.lift(Fin<SafeFileHandle> () => Retried(
                        () => Native.Open(folder, OperatingSystem.IsMacOS() ? Native.DarwinCloseOnExec : Native.LinuxCloseOnExec)) switch {
                            (not -1 and var fd, _) => new SafeFileHandle(fd, ownsHandle: true),
                            (_, var code) => Refusal(code, folder, durability: true),
                        }))
                .Bind(handle => IO.lift(Fin<Unit> () => Retried(() => Native.Fsync(handle)) switch {
                    (-1, var code) => Refusal(code, folder, durability: true),
                    _ => unit,
                }))
                .Bracket())).As();

    internal static IO<Unit> Flushed(FilePath file, Durability durability)
        => durability switch {
            Durability.Atomic => IO.pure(unit),
            Durability.Content or Durability.ContentAndDirectory => OffUi(Answered(
                file,
                use(() => File.OpenHandle(
                        file,
                        FileMode.Open,
                        OperatingSystem.IsWindows() ? FileAccess.Write : FileAccess.Read,
                        FileShare.ReadWrite | FileShare.Delete))
                    .Bind(handle => IO.lift(() => FlushFileSync(handle, file)))
                    .Bracket())),
        };

    internal static bool Missing(Error error) => StorageReason.NotFound.IsCauseOf(error) || error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>();

    internal static bool Contended(Exception thrown)
        => thrown is IOException failure && (OperatingSystem.IsWindows()
            ? failure.HResult is Native.WinHResultSharingViolation or Native.WinHResultLockViolation
            : failure.HResult is Native.Busy or Native.TextFileBusy
                || failure.HResult == (OperatingSystem.IsMacOS() ? Native.DarwinWouldBlock : Native.LinuxWouldBlock));

    internal static IO<T> Answered<T>(object subject, IO<T> access)
        => access.MapFail(error => error.Exception
            .Bind(static exception => exception switch {
                FileNotFoundException or DirectoryNotFoundException => Some(StorageReason.NotFound),
                IOException failure when Contended(failure) => Some(StorageReason.Contended),
                IOException { HResult: Native.WinHResultFileExists or Native.WinHResultAlreadyExists or Native.Exists } => Some(StorageReason.Taken),
                IOException { HResult: Native.WinHResultNotSameDevice or Native.CrossDevice } => Some(StorageReason.Invalid),
                IOException { HResult: Native.WinHResultInvalidFunction or Native.WinHResultNotSupported or Native.ReadOnlyFs } => Some(StorageReason.Unsupported),
                IOException { HResult: Native.DarwinNotSupported or Native.DarwinOpNotSupported } when OperatingSystem.IsMacOS() => Some(StorageReason.Unsupported),
                IOException { HResult: Native.LinuxOpNotSupported or Native.LinuxNoSys } when !OperatingSystem.IsMacOS() && !OperatingSystem.IsWindows() => Some(StorageReason.Unsupported),
                UnauthorizedAccessException => Some(StorageReason.AccessDenied),
                IOException => Some(StorageReason.Unavailable),
                _ => Option<StorageReason>.None,
            })
            .Map<Error>(reason => Fault.Of(reason, subject, inner: error))
            .IfNone(error));

    private static Fin<Unit> FlushFileSync(SafeFileHandle handle, object subject)
        => OperatingSystem.IsWindows()
            ? Native.FlushFileBuffers(handle)
                ? unit
                : WindowsRefusal(Marshal.GetLastPInvokeError(), subject, durability: true)
            : (OperatingSystem.IsMacOS() ? Retried(() => Native.Fcntl(handle, Native.DarwinFullFsync)) : (-1, Native.InvalidArgument)) switch {
                (-1, Native.DarwinNotSupported or Native.DarwinOpNotSupported or Native.InvalidArgument or Native.NotTty) => Retried(() => Native.Fsync(handle)),
                var first => first,
            } switch {
                (-1, var code) => Refusal(code, subject, durability: true),
                _ => unit,
            };

    private static Fin<Unit> SameVolume(string source, string destination, object subject)
        => OperatingSystem.IsWindows()
            ? Fault.Unless(string.Equals(Path.GetPathRoot(source), Path.GetPathRoot(destination), StringComparison.OrdinalIgnoreCase), StorageReason.Invalid, subject)
            : from left in Device(source)
              from right in Device(destination)
              from same in Fault.Unless(left == right, StorageReason.Invalid, subject)
              select same;

    private static IO<(IO<Unit> Undo, IO<Unit> Clear)> Claimed(FilePath staged, FilePath target, FileWriteMode mode, Option<FilePath> backup)
        => IO.lift(() => SameVolume(staged.To(), target.Folder.To(), (Staged: staged, Target: target)))
            .Bind(_ => mode switch {
                FileWriteMode.CreateNew => Created(staged, target),
                FileWriteMode.Overwrite => backup.Match(
                    Some: kept => Replaced(staged, target, kept),
                    None: () => IO.lift(() => File.Move(staged, target, overwrite: true)).Map(static _ => (Undo: IO.pure(unit), Clear: IO.pure(unit)))),
            });

    private static IO<(IO<Unit> Undo, IO<Unit> Clear)> Created(FilePath staged, FilePath target)
        => OperatingSystem.IsWindows()
            ? IO.lift(() => File.Move(staged, target)).Map(_ => (Undo: Answered(target, IO.lift(() => File.Move(target, staged))), Clear: IO.pure(unit)))
            : IO.lift(Fin<Option<(IO<Unit> Undo, IO<Unit> Clear)>> () => (OperatingSystem.IsMacOS()
                        ? Retried(() => Native.DarwinRenameAtX(Native.DarwinAtFdCwd, staged, Native.DarwinAtFdCwd, target, Native.DarwinRenameExcl))
                        : Retried(() => Native.LinuxRenameAt2(Native.LinuxAtFdCwd, staged, Native.LinuxAtFdCwd, target, Native.LinuxRenameNoReplace))) switch {
                            (0, _) => Some((Undo: Answered(target, IO.lift(() => File.Move(target, staged))), Clear: IO.pure(unit))),
                            (_, Native.Exists) => Refusal(Native.Exists, target),
                            (_, Native.DarwinNotSupported or Native.DarwinOpNotSupported or Native.InvalidArgument) when OperatingSystem.IsMacOS()
                                => Option<(IO<Unit> Undo, IO<Unit> Clear)>.None,
                            (_, Native.LinuxNoSys or Native.LinuxOpNotSupported or Native.InvalidArgument) when !OperatingSystem.IsMacOS()
                                => Option<(IO<Unit> Undo, IO<Unit> Clear)>.None,
                            (_, var code) => Refusal(code, (Staged: staged, Target: target)),
                        })
                .Bind(renamed => renamed.Match(
                    Some: IO.pure,
                    None: () => Linked(staged, target)
                        .Map(_ => (Undo: Answered(target, IO.lift(() => File.Delete(target))), Clear: Answered(staged, IO.lift(() => File.Delete(staged)))))));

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

    private static Option<Fin<FolderPath>> TryReserveDir(string candidate) {
        if (OperatingSystem.IsWindows()) {
            if (Native.CreateDirectory(candidate, 0))
                return Some(FolderPath.From(candidate));

            int error = Marshal.GetLastPInvokeError();
            return error is Native.WinAlreadyExists ? None : Some<Fin<FolderPath>>(WindowsRefusal(error, candidate));
        }

        return Retried(() => Native.Mkdir(candidate, Native.DirectoryMode)) switch {
            (0, _) => Some(FolderPath.From(candidate)),
            (_, Native.Exists) => None,
            (_, var code) => Some<Fin<FolderPath>>(Refusal(code, candidate)),
        };
    }

    private static Fin<string> CanonicalKey(FilePath path)
        => FolderPath.Canonical(path.To()).Map(canonical =>
            !OperatingSystem.IsWindows() && (!OperatingSystem.IsMacOS() || Native.PathConf(Mounted(path.Folder), Native.DarwinCaseSensitive) > 0)
                ? canonical
                : canonical.ToUpperInvariant());

    private static bool HasAncestorIn(string key, FrozenSet<string> keys)
        => Path.GetDirectoryName(key) is { Length: > 0 } parent && !string.Equals(parent, key, StringComparison.Ordinal)
            && (keys.Contains(parent) || HasAncestorIn(parent, keys));

    private static (int Result, int Error) Retried(Func<int> call)
        => Enumerable.InfiniteSequence(0, 1)
            .Select(_ => {
                int result = call();
                return (Result: result, Error: result is -1 ? Marshal.GetLastPInvokeError() : 0);
            })
            .First(static attempt => attempt.Result is not -1 || attempt.Error is not Native.Interrupted);

    private static Fault<StorageReason> Refusal(int code, object subject, bool durability = false)
        => Fault.Of(
            code switch {
                Native.PermDenied => StorageReason.Unsupported,
                Native.NoEntry or Native.NotDirectory => StorageReason.NotFound,
                Native.AccessDenied => StorageReason.AccessDenied,
                Native.Busy or Native.TextFileBusy => StorageReason.Contended,
                Native.DarwinWouldBlock when OperatingSystem.IsMacOS() => StorageReason.Contended,
                Native.LinuxWouldBlock when !OperatingSystem.IsMacOS() => StorageReason.Contended,
                Native.Exists => StorageReason.Taken,
                Native.CrossDevice => StorageReason.Invalid,
                Native.NoSpace => StorageReason.Unavailable,
                Native.DarwinQuota when OperatingSystem.IsMacOS() => StorageReason.Unavailable,
                Native.LinuxQuota when !OperatingSystem.IsMacOS() => StorageReason.Unavailable,
                Native.ReadOnlyFs => StorageReason.Unsupported,
                Native.InvalidArgument or Native.NotTty when durability => StorageReason.Unsupported,
                Native.InvalidArgument => StorageReason.Invalid,
                Native.DarwinNotSupported or Native.DarwinOpNotSupported when OperatingSystem.IsMacOS() => StorageReason.Unsupported,
                Native.LinuxOpNotSupported or Native.LinuxNoSys when !OperatingSystem.IsMacOS() => StorageReason.Unsupported,
                _ => StorageReason.Unavailable,
            },
            subject,
            inner: Error.New(code, Marshal.GetPInvokeErrorMessage(code)));

    private static Fault<StorageReason> WindowsRefusal(int code, object subject, bool durability = false)
        => Fault.Of(
            code switch {
                Native.WinFileNotFound or Native.WinPathNotFound => StorageReason.NotFound,
                Native.WinAccessDenied => StorageReason.AccessDenied,
                Native.WinSharingViolation or Native.WinLockViolation => StorageReason.Contended,
                Native.WinFileExists or Native.WinAlreadyExists => StorageReason.Taken,
                Native.WinNotSameDevice => StorageReason.Invalid,
                Native.WinHandleDiskFull or Native.WinDiskFull => StorageReason.Unavailable,
                Native.WinInvalidFunction or Native.WinNotSupported when durability => StorageReason.Unsupported,
                Native.WinNotSupported => StorageReason.Unsupported,
                _ => StorageReason.Unavailable,
            },
            subject,
            inner: Error.New(code, Marshal.GetPInvokeErrorMessage(code)));

    private static string Mounted(string folder)
        => (Directory.Exists(folder), Path.GetDirectoryName(folder)) switch {
            (false, { } parent) => Mounted(parent),
            _ => folder,
        };

    private static Fin<FilePath> Scratch(FolderPath folder) => FilePath.From(Path.Join(folder.To(), Path.ChangeExtension(Path.GetRandomFileName(), Temporary.To())));
}
