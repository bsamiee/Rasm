namespace Darkroom.Chain;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class FileCache<T>(Func<string, IO<T>> read) where T : notnull {
    private readonly AtomHashMap<string, (DateTime Written, T Value)> cached = AtomHashMap<string, (DateTime Written, T Value)>();

    public IO<HashMap<string, T>> Read(Seq<string> paths) =>
        from values in paths.TraverseM(path => Lookup(path).Map(value => (path, value))).As()
        from evicted in IO.lift(() => cached.FilterInPlace((path, _) => paths.Exists(requested => string.Equals(requested, path, StringComparison.Ordinal))))
        select toHashMap(values);

    private IO<T> Lookup(string path) =>
        from written in IO.lift(() => File.GetLastWriteTimeUtc(path))
        from value in cached.Find(path).Filter(kept => kept.Written == written).Match(
            Some: static kept => IO.pure(kept.Value),
            None: () => read(path).Bind(fresh => IO.lift(() => cached.AddOrUpdate(path, (written, fresh))).Map(_ => fresh)))
        select value;
}
