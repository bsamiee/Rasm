namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FileClaim(IO<Unit> Undo, IO<Unit> Clear) {
    internal static IO<FileClaim> Take(FilePath staged, FilePath target, FileWriteMode mode, Option<FilePath> rollback)
        => mode switch {
            FileWriteMode.CreateNew => Created(staged, target),
            FileWriteMode.Overwrite => rollback.Match(
                Some: kept => Replaced(staged, target, kept),
                None: () => IO.lift(() => NativeFiles.Move(staged, target, FileWriteMode.Overwrite)).Map(static _ => new FileClaim(unitIO, unitIO))),
        };

    private static IO<FileClaim> Created(FilePath staged, FilePath target)
        => IO.lift(() => NativeFiles.TryMoveNew(staged, target)).Bind(moved => moved
            ? IO.pure(new FileClaim(IO.lift(() => NativeFiles.Move(target, staged, FileWriteMode.CreateNew)), unitIO))
            : IO.lift(() => NativeFiles.LinkNew(staged, target)).Map(_ => new FileClaim(
                NativeFiles.Answered(target, IO.lift(() => File.Delete(target))),
                NativeFiles.Answered(staged, IO.lift(() => File.Delete(staged))))));

    private static IO<FileClaim> Replaced(FilePath staged, FilePath target, FilePath kept)
        => IO.lift(() => File.Replace(staged, target, kept)).Map(_ => new FileClaim(
                NativeFiles.Answered(target, IO.lift(() => File.Replace(kept, target, staged))),
                NativeFiles.Answered(kept, IO.lift(() => File.Delete(kept)))))
            | @catch(static error => error.HasException<FileNotFoundException>(), _ => Created(staged, target));
}
