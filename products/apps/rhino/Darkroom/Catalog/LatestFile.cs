namespace Darkroom.Catalog;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class LatestFile<T>(Func<string, IO<T>> read) where T : notnull {
    private readonly Atom<Option<(string Path, DateTime Written, T Value)>> latest = Atom(Option<(string Path, DateTime Written, T Value)>.None);

    public IO<T> Read(string path) =>
        from written in IO.lift(() => File.GetLastWriteTimeUtc(path))
        from value in latest.Value.Filter(kept => string.Equals(kept.Path, path, StringComparison.Ordinal) && kept.Written == written).Match(
            Some: static kept => IO.pure(kept.Value),
            None: () => from fresh in read(path)
                        from _ in IO.lift(Option<(string Path, DateTime Written, T Value)> () => latest.Swap(_ => Some((path, written, fresh))))
                        select fresh)
        select value;
}
