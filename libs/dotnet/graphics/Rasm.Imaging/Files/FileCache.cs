using BitFaster.Caching;
using BitFaster.Caching.Lru;

namespace Rasm.Imaging.Files;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class FileCache<T>(Func<string, IO<T>> read, int capacity) where T : notnull {
    private readonly IAsyncCache<(string Path, DateTime Written), T> _held =
        new ConcurrentLruBuilder<(string Path, DateTime Written), T>().WithCapacity(capacity).WithAtomicGetOrAdd().AsAsyncCache().Build();

    public IO<T> Read(string path)
        => from written in IO.lift(() => File.GetLastWriteTimeUtc(path))
           from value in IO.liftVAsync(environment => _held.GetOrAddAsync((path, written), key => read(key.Path).RunAsync(environment).AsTask()))
           from replaced in Removed(key => key.Path == path && key.Written != written)
           select value;

    public IO<Unit> Retain(Seq<string> paths) => paths.AsEnumerable().ToFrozenSet(StringComparer.Ordinal) switch { var kept => Removed(key => !kept.Contains(key.Path)) };

    private IO<Unit> Removed(Func<(string Path, DateTime Written), bool> dropped) => IO.lift(() => toSeq(_held.Keys.Where(dropped).ToArray()).Iter(key => ignore(_held.TryRemove(key))));
}
