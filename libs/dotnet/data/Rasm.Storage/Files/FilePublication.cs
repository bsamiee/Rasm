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

    // --- [WRITES]

    public static IO<Unit> Write(FilePath path, Func<Stream, IO<Unit>> encode, FileWriteMode mode = FileWriteMode.Overwrite,
        Durability durability = Durability.ContentAndDirectory) => Staged(path.Folder, durability, encode, (staged, _) => PublishReady(staged, path, mode, durability));

    public static IO<Unit> Write<T>(FilePath path, T value, StoreCodec<T> codec, FileWriteMode mode = FileWriteMode.Overwrite,
        Durability durability = Durability.ContentAndDirectory)
        => Write(path, stream => IO.lift(() => PipeWriter.Create(stream, new StreamPipeWriterOptions(leaveOpen: true)))
            .Using(writer => codec.Write(value, writer), static writer => IO.liftVAsync(() => writer.CompleteAsync().ToUnit())), mode, durability);

    public static IO<Unit> WritePath(FilePath path, Func<FilePath, IO<Unit>> encode, FileWriteMode mode = FileWriteMode.Overwrite,
        Durability durability = Durability.ContentAndDirectory, Option<FileExtension> suffix = default)
        => CapturePath(path.Folder, (suffix | path.Extension).IfNone(Temporary), durability, encode,
            staged => PublishReady(staged, path, mode, durability), _ => path);

    internal static IO<T> CapturePath<T>(FolderPath folder, FileExtension extension, Durability durability, Func<FilePath, IO<Unit>> encode,
        Func<FilePath, IO<T>> publish, Func<T, object>? receipt = null)
        => Answered(folder,
            OffUi(IO.lift(() => Directory.CreateDirectory(folder)))
                .Bind(_ => ReserveScratchDir(folder).Using(
                    scratch =>
                        from staged in IO.lift(FilePath.From(Path.Join(scratch.To(), Path.ChangeExtension(Path.GetRandomFileName(), extension.To()))))
                        from encoded in encode(staged)
                        from file in OffUi(Identity(staged))
                        from regular in IO.lift(file.Match<Fin<Unit>>(
                            Some: static _ => unit,
                            None: () => Fault.Of(File.Exists(staged) || Directory.Exists(staged) || new FileInfo(staged).LinkTarget is not null
                                ? StorageReason.Invalid : StorageReason.NotFound, staged)))
                        from synced in Flushed(staged, durability)
                        from result in publish(staged)
                        select result,
                    (scratch, result) => result.Match(
                        Succ: value => AfterClaim(RemoveScratchDir(scratch).Ensuring(Flushed(folder, durability)), receipt?.Invoke(value) ?? folder),
                        Fail: _ => RemoveScratchDir(scratch)))));

    public static IO<Unit> Publish(FilePath staged, FilePath target, FileWriteMode mode = FileWriteMode.Overwrite, Durability durability = Durability.ContentAndDirectory)
        => Flushed(staged, durability).Bind(_ => PublishReady(staged, target, mode, durability));

    public static IO<Unit> PublishDirectory(FolderPath staged, FolderPath target, Durability durability = Durability.ContentAndDirectory)
        => (from parents in IO.lift((FolderPath.From(Path.GetDirectoryName(staged.To()) ?? staged.To()),
                FolderPath.From(Path.GetDirectoryName(target.To()) ?? target.To())).Apply(static (source, destination) => (Source: source, Destination: destination)).As())
            from ready in Flushed(staged, durability)
            from moved in OffUi(Moved(staged, target, FileWriteMode.CreateNew))
            from durable in AfterClaim(Flushed(Seq(parents.Source, parents.Destination), durability), target)
            select unit).Uninterrupted;

    public static IO<T> Serialized<T>(FolderPath folder, NamePart purpose, IO<T> body) {
        FolderAddress address = new(folder);
        return from gate in IO.lift(address.Staged<FolderPath>(purpose.To()))
               from confined in IO.lift(() => address.Confined(gate))
               from value in FolderInterpreter.Locked(gate, body)
               select value;
    }

    internal static IO<Unit> PublishReady(FilePath staged, FilePath target, FileWriteMode mode, Durability durability, Option<IO<Unit>> refused = default,
        Option<IO<Unit>> accepted = default, object? evidence = null)
        => refused.Fold(Answered(target, OffUi(Claimed(staged, target, mode, None))),
                static (move, restore) => move.Ensuring(outcome => when(outcome.IsFail, restore).As()))
            .Bind(claim => AfterClaim(
                OffUi(claim.Clear).Ensuring(Flushed(Seq(staged.Folder, target.Folder), durability)).Bind(_ => accepted.IfNone(unitIO)),
                evidence ?? target))
            .Uninterrupted;

    internal static IO<T> AfterClaim<T>(IO<T> remaining, object evidence)
        => remaining.MapFail(error => new StorageFailure(WriteDisposition.Committed, evidence, error));

    public static IO<Unit> Together(Seq<(FilePath Staged, FilePath Target)> files, FileWriteMode mode = FileWriteMode.CreateNew,
        Durability durability = Durability.ContentAndDirectory)
        => (from inputs in OffUi(files.MapM(static file => Identity(file.Staged)))
            let present = inputs.Somes()
            let staged = toHashSet(present)
            from validInputs in guard<Error>(staged.Count == present.Count, () => Fault.Of(StorageReason.Invalid, files))
            from stagedKeys in OffUi(IO.lift(() => files.Traverse(static file => CanonicalKey(file.Staged)).As()))
            from distinct in DistinctDestinations(files.Map(static file => file.Target), Some(toHashSet(stagedKeys)), Some(staged))
            from claims in files.FoldM(Seq<(IO<Unit> Undo, IO<Unit> Clear)>(), (held, file) => Claim(held, file, staged, mode, durability))
            from cleared in AfterClaim(Completed(claims.Map(static claim => OffUi(claim.Clear)))
                .Ensuring(Flushed(files.Bind(static file => Seq(file.Staged.Folder, file.Target.Folder)), durability)), files.Map(static file => file.Target))
            select unit).Uninterrupted;

    public static IO<Unit> Together(Seq<(FilePath Target, BlobSource Source)> files, FileWriteMode mode = FileWriteMode.CreateNew,
        Durability durability = Durability.ContentAndDirectory) {
        Func<Seq<(FilePath Staged, FilePath Target)>, IO<Unit>> publish = held => Together(held, mode, durability);
        return files.AsEnumerable().Reverse().Aggregate(publish, (next, file) => held => file.Source is BlobSource.PathWriter native
            ? CapturePath(file.Target.Folder, (native.Suffix | file.Target.Extension).IfNone(Temporary), Durability.Atomic, native.Write,
                staged => next(held.Add((staged, file.Target))))
            : IO.lift(file.Source.Encoder).Bind(encode =>
                Staged(file.Target.Folder, Durability.Atomic, encode, (staged, _) => next(held.Add((staged, file.Target))))))([]);
    }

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
                .MapFail(rollback => new StorageFailure(WriteDisposition.Partial, file.Target, error + rollback))
                .Bind(_ => IO.fail<Seq<(IO<Unit> Undo, IO<Unit> Clear)>>(error)));

    private static IO<Unit> Completed(Seq<IO<Unit>> steps)
        => steps.Map<K<IO, Unit>>(static step => step).PartitionFallible().As()
            .Bind(static result => result.Fails.IsEmpty ? IO.pure(unit) : IO.fail<Unit>(Error.Many(result.Fails)));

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

    internal static IO<Unit> RemoveScratchDir(FolderPath folder)
        => OffUi(Answered(folder, IO.lift(() => Directory.Delete(folder, recursive: true)))
            | @catch(Missing, static _ => IO.pure(unit)));

    private static Fin<FilePath> Scratch(FolderPath folder) => FilePath.From(Path.Join(folder.To(), Path.ChangeExtension(Path.GetRandomFileName(), Temporary.To())));

    // --- [DESTINATIONS]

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

    private static Fin<string> CanonicalKey(FilePath path)
        => FolderPath.Canonical(path.To()).Map(canonical =>
            !OperatingSystem.IsWindows() && (!OperatingSystem.IsMacOS() || Native.PathConf(Mounted(path.Folder), Native.DarwinCaseSensitive) > 0)
                ? canonical
                : canonical.ToUpperInvariant());

    private static bool HasAncestorIn(string key, FrozenSet<string> keys)
        => Path.GetDirectoryName(key) is { Length: > 0 } parent && !string.Equals(parent, key, StringComparison.Ordinal)
            && (keys.Contains(parent) || HasAncestorIn(parent, keys));

    private static string Mounted(string folder)
        => (Directory.Exists(folder), Path.GetDirectoryName(folder)) switch {
            (false, { } parent) => Mounted(parent),
            _ => folder,
        };

    private static IO<(IO<Unit> Undo, IO<Unit> Clear)> Claimed(FilePath staged, FilePath target, FileWriteMode mode, Option<FilePath> rollback)
        => mode switch {
            FileWriteMode.CreateNew => Created(staged, target),
            FileWriteMode.Overwrite => rollback.Match(
                Some: kept => Replaced(staged, target, kept),
                None: () => Moved(staged, target, FileWriteMode.Overwrite).Map(static _ => (Undo: unitIO, Clear: unitIO))),
        };

    private static IO<(IO<Unit> Undo, IO<Unit> Clear)> Created(FilePath staged, FilePath target) {
        (IO<Unit> Undo, IO<Unit> Clear) moved = (Moved(target, staged, FileWriteMode.CreateNew), unitIO);
        return OperatingSystem.IsWindows()
            ? Moved(staged, target, FileWriteMode.CreateNew).Map(_ => moved)
            : IO.lift(Fin<bool> () => Exclusive(staged, target) switch {
                (0, _) => true,
                (_, Native.DarwinNotSupported or Native.DarwinOpNotSupported or Native.InvalidArgument) when OperatingSystem.IsMacOS() => false,
                (_, Native.LinuxNoSys or Native.LinuxOpNotSupported or Native.InvalidArgument) when !OperatingSystem.IsMacOS() => false,
                (_, var code) => Refusal(code, (Staged: staged, Target: target)),
            })
                .Bind(renamed => renamed
                    ? IO.pure(moved)
                    : Linked(staged, target).Map(_ => (Undo: Answered(target, IO.lift(() => File.Delete(target))),
                        Clear: Answered(staged, IO.lift(() => File.Delete(staged))))));
    }

    private static IO<Unit> Linked(FilePath staged, FilePath target)
        => IO.lift(Fin<Unit> () => Retried(() => Native.Link(staged, target)) switch {
            (0, _) => unit,
            (_, var code) => Refusal(code, (Staged: staged, Target: target)),
        });

    private static IO<(IO<Unit> Undo, IO<Unit> Clear)> Replaced(FilePath staged, FilePath target, FilePath backup)
        => IO.lift(() => File.Replace(staged, target, backup))
            .Map(_ => (Undo: Answered(target, IO.lift(() => File.Replace(backup, target, staged))), Clear: Answered(backup, IO.lift(() => File.Delete(backup)))))
            | @catch(static error => error.HasException<FileNotFoundException>(), _ => Created(staged, target));

    private static IO<Unit> Moved(string staged, string target, FileWriteMode mode)
        => IO.lift(Fin<Unit> () => OperatingSystem.IsWindows()
            ? Native.MoveFile(Extended(staged), Extended(target), mode switch {
                FileWriteMode.CreateNew => 0u,
                FileWriteMode.Overwrite => Native.WinReplaceExisting,
            }) ? unit : WindowsRefusal(Marshal.GetLastPInvokeError(), target)
            : mode switch {
                FileWriteMode.CreateNew => Exclusive(staged, target),
                FileWriteMode.Overwrite => Retried(() => Native.Rename(staged, target)),
            } switch {
                (0, _) => unit,
                (_, var code) => Refusal(code, target),
            });

    private static string Extended(string path)
        => path.StartsWith(@"\\?\", StringComparison.Ordinal) || path.StartsWith(@"\\.\", StringComparison.Ordinal)
            ? path
            : path.StartsWith(@"\\", StringComparison.Ordinal) ? @"\\?\UNC\" + path[2..] : @"\\?\" + path;

    private static (int Result, int Error) Exclusive(string staged, string target)
        => OperatingSystem.IsMacOS()
            ? Retried(() => Native.DarwinRenameAtX(Native.DarwinAtFdCwd, staged, Native.DarwinAtFdCwd, target, Native.DarwinRenameExcl))
            : Retried(() => Native.LinuxRenameAt2(Native.LinuxAtFdCwd, staged, Native.LinuxAtFdCwd, target, Native.LinuxRenameNoReplace));

    // --- [FLUSHES]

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

    private static Fin<Unit> FlushFileSync(SafeFileHandle handle, object subject)
        => OperatingSystem.IsWindows()
            ? Native.FlushFileBuffers(handle)
                ? unit
                : WindowsRefusal(Marshal.GetLastPInvokeError(), subject)
            : (OperatingSystem.IsMacOS() ? Retried(() => Native.Fcntl(handle, Native.DarwinFullFsync)) : (-1, Native.InvalidArgument)) switch {
                (-1, Native.DarwinNotSupported or Native.DarwinOpNotSupported or Native.InvalidArgument or Native.NotTty) => Retried(() => Native.Fsync(handle)),
                var first => first,
            } switch {
                (-1, var code) => Refusal(code, subject, durability: true),
                _ => unit,
            };

    // --- [FAULTS]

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
            .First(static attempt => attempt.Result is not -1 || attempt.Error is not Native.Interrupted);

    private static Fault<StorageReason> Refusal(int code, object subject, bool durability = false)
        => Fault.Of(UnixReason(code, durability), subject, inner: Error.New(code, Marshal.GetPInvokeErrorMessage(code)));

    private static StorageReason UnixReason(int code, bool durability)
        => code switch {
            Native.PermDenied or Native.ReadOnlyFs => StorageReason.Unsupported,
            Native.NoEntry or Native.NotDirectory => StorageReason.NotFound,
            Native.AccessDenied => StorageReason.AccessDenied,
            Native.Busy or Native.TextFileBusy => StorageReason.Contended,
            Native.DarwinWouldBlock when OperatingSystem.IsMacOS() => StorageReason.Contended,
            Native.LinuxWouldBlock when !OperatingSystem.IsMacOS() => StorageReason.Contended,
            Native.Exists => StorageReason.Taken,
            Native.CrossDevice => StorageReason.Invalid,
            Native.InvalidArgument or Native.NotTty when durability => StorageReason.Unsupported,
            Native.InvalidArgument => StorageReason.Invalid,
            Native.DarwinNotSupported or Native.DarwinOpNotSupported when OperatingSystem.IsMacOS() => StorageReason.Unsupported,
            Native.LinuxOpNotSupported or Native.LinuxNoSys when !OperatingSystem.IsMacOS() => StorageReason.Unsupported,
            _ => StorageReason.Unavailable,
        };

    private static Fault<StorageReason> WindowsRefusal(int code, object subject)
        => Fault.Of(WindowsReason(code), subject, inner: Error.New(code, Marshal.GetPInvokeErrorMessage(code)));

    private static StorageReason WindowsReason(int code)
        => code switch {
            Native.WinFileNotFound or Native.WinPathNotFound => StorageReason.NotFound,
            Native.WinAccessDenied => StorageReason.AccessDenied,
            Native.WinSharingViolation or Native.WinLockViolation => StorageReason.Contended,
            Native.WinFileExists or Native.WinAlreadyExists => StorageReason.Taken,
            Native.WinNotSameDevice => StorageReason.Invalid,
            Native.WinInvalidFunction or Native.WinNotSupported => StorageReason.Unsupported,
            _ => StorageReason.Unavailable,
        };
}
