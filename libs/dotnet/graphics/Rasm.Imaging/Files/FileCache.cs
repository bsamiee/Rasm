using BitFaster.Caching;
using BitFaster.Caching.Lru;

namespace Rasm.Imaging.Files;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class FileCache<T>(Func<string, IO<T>> read, int capacity) where T : notnull {
    private readonly IAsyncCache<(string Path, DateTime Written, long Length), T> _held =
        new ConcurrentLruBuilder<(string Path, DateTime Written, long Length), T>().WithCapacity(capacity).WithAtomicGetOrAdd().AsAsyncCache().Build();

    public IO<T> Read(string path)
        => from revision in IO.lift(() => {
               FileInfo file = new(path);
               return (Path: path, Written: file.LastWriteTimeUtc, Length: file.Exists ? file.Length : -1L);
           })
           from value in IO.liftVAsync(environment => _held.GetOrAddAsync(revision, key =>
               (from loaded in read(key.Path)
                from evicted in Removed(previous => string.Equals(previous.Path, key.Path, StringComparison.Ordinal)
                    && (previous.Written, previous.Length) != (key.Written, key.Length))
                select loaded).RunAsync(environment).AsTask()))
           select value;

    public IO<Unit> Retain(Seq<string> paths) {
        FrozenSet<string> kept = paths.AsEnumerable().ToFrozenSet(StringComparer.Ordinal);
        return Removed(key => !kept.Contains(key.Path));
    }

    private IO<Unit> Removed(Func<(string Path, DateTime Written, long Length), bool> dropped)
        => IO.lift(() => toSeq(_held.Keys.Where(dropped).ToArray()).Iter(key => ignore(_held.TryRemove(key))));
}
