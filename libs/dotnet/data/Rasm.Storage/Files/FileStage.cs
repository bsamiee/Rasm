using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class FileStage {
    internal static FileExtension Temporary { get; } = FileExtension.Create(".tmp");

    private readonly Atom<Seq<FilePath>> _files = Atom(Seq<FilePath>());
    private readonly Atom<Seq<(FolderPath Target, FolderPath Folder, bool Shared)>> _folders = Atom(Seq<(FolderPath Target, FolderPath Folder, bool Shared)>());

    private FileStage() { }

    // --- [SCOPES]

    internal static IO<T> Use<T>(object subject, Func<FileStage, IO<T>> body)
        => IO.lift(static () => new FileStage()).Using(body, (stage, result) => result.IsSucc ? FilePublication.AfterClaim(stage.Cleared, subject) : stage.Cleared);

    private IO<Unit> Cleared
        => from files in _files.ValueIO
           from folders in _folders.ValueIO
           from cleared in (
                   files.Map(static file => IO.lift(() => File.Delete(file)) | @catch(NativeFiles.Missing, static _ => unitIO))
                   + folders.Map(static row => Removed(row.Folder)))
               .RunEvery().OffUi
           select cleared;

    // --- [WRITES]

    internal IO<FilePath> Write(FilePath target, BlobSource source)
        => NativeFiles.Answered(target, source is BlobSource.PathWriter native
            ? from staged in Placed(target, native)
              from written in native.Write(staged)
              from file in FilePublication.Identity(staged).OffUi
              from regular in IO.lift(() => Fault.Unless(file.IsSome,
                  File.Exists(staged) || Directory.Exists(staged) || new FileInfo(staged).LinkTarget is not null ? StorageReason.Invalid : StorageReason.NotFound, staged))
              select staged
            : IO.lift(source.Encoder()).Bind(encode => Encoded(target.Folder, Durability.Atomic, encode)).Map(static written => written.Path));

    internal IO<(FilePath Path, T Value)> Encoded<T>(FolderPath folder, Durability durability, Func<Stream, IO<T>> encode)
        => from path in Beside(folder, Temporary)
           from value in IO.lift(() => new FileStream(path, new FileStreamOptions {
               Mode = FileMode.CreateNew,
               Access = FileAccess.ReadWrite,
               Share = FileShare.None,
               Options = FileOptions.Asynchronous,
           })).OffUi.Using(stream =>
               from encoded in encode(stream)
               from flushed in IO.liftAsync(env => stream.FlushAsync(env.Token).ToUnit())
               from synced in durability.Flush(stream.SafeFileHandle, path)
               select encoded)
           select (Path: path, Value: value);

    internal IO<Seq<(FilePath Staged, FilePath Target)>> Siblings(Seq<FilePath> written)
        => from shared in _folders.ValueIO.Map(static rows => rows.Filter(static row => row.Shared).Strict())
           from found in IO.lift(() => shared.Bind(static row => toSeq(Directory.EnumerateFiles(row.Folder, "*", SearchOption.AllDirectories))
                   .Map(file => (Staged: file, Target: Path.Join(row.Target.To(), Path.GetRelativePath(row.Folder, file)))).Strict())
               .Traverse(static file => (FilePath.From(file.Staged), FilePath.From(file.Target)).Apply(static (staged, target) => (Staged: staged, Target: target)).As()).As()).OffUi
           let staged = toHashSet(written)
           let siblings = found.Filter(file => !staged.Contains(file.Staged)).Strict()
           from folders in IO.lift(() => siblings.Map(static file => file.Target.Folder).Distinct().Iter(static folder => ignore(Directory.CreateDirectory(folder)))).OffUi
           select siblings;

    // --- [PLACES]

    internal static Fin<FilePath> Unnamed(FolderPath folder, FileExtension extension)
        => FilePath.From(Path.Join(folder.To(), Path.ChangeExtension(Path.GetRandomFileName(), extension.To())));

    internal static IO<FolderPath> Reserved(FolderPath folder)
        => NativeFiles.Answered(folder, IO.lift(() => NativeFiles.Create(
            Path.Join(folder.To(), Path.ChangeExtension(Path.GetRandomFileName(), Temporary.To())))).RetryWhile(StorageReason.Taken.IsCauseOf)).OffUi;

    internal static IO<Unit> Removed(FolderPath folder)
        => (NativeFiles.Answered(folder, IO.lift(() => Directory.Delete(folder, recursive: true)))
            | @catch(NativeFiles.Missing, static _ => unitIO)).OffUi;

    private IO<FilePath> Placed(FilePath target, BlobSource.PathWriter native) {
        string name = Path.GetFileName(native.Suffix.Fold(target, static (path, suffix) => path.With(suffix)).To());
        return native.Output switch {
            PathOutput.File or PathOutput.WithSiblings => Folder(target.Folder, native.Output is PathOutput.WithSiblings).Bind(folder => IO.lift(FilePath.From(Path.Join(folder.To(), name)))),
            PathOutput.RelativeToFolder => Beside(target.Folder, (native.Suffix | target.Extension).IfNone(Temporary)),
        };
    }

    private IO<FilePath> Beside(FolderPath folder, FileExtension extension)
        => from created in IO.lift(() => Directory.CreateDirectory(folder)).OffUi
           from path in IO.lift(() => Unnamed(folder, extension))
           from kept in _files.SwapIO(held => held.Add(path))
           select path;

    private IO<FolderPath> Folder(FolderPath target, bool shared)
        => _folders.ValueIO.Bind(rows => rows.Find(row => shared && row.Shared && row.Target == target).Match(
            Some: static row => IO.pure(row.Folder),
            None: () => (from created in IO.lift(() => Directory.CreateDirectory(target)).OffUi
                         from folder in Reserved(target)
                         from kept in _folders.SwapIO(held => held.Add((target, folder, shared)))
                         select folder).Uninterrupted));
}
