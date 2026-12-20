using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Microsoft.Win32.SafeHandles;

namespace Rasm.Imaging.Files;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class FileCache<T>(Func<string, IO<T>> read, int capacity) where T : notnull {
    private readonly IAsyncCache<(string Path, FileGeneration Generation), T> _held =
        new ConcurrentLruBuilder<(string Path, FileGeneration Generation), T>().WithCapacity(capacity).WithAtomicGetOrAdd().AsAsyncCache().Build();

    public IO<T> Read(string path)
        => IO.lift(() => FileGeneration.At(path)).Bind(generation => generation.Match(
            Some: known => IO.liftVAsync(environment => _held.GetOrAddAsync((path, known), (key, env) => (
                from value in read(key.Path)
                from current in IO.lift(() => FileGeneration.At(key.Path))
                from matched in IO.lift(Fault.Unless(current == Some(key.Generation), ImagingReason.Mismatch, key.Path))
                select value).RunAsync(env).AsTask(), environment)),
            None: () => read(path)));

    public IO<Unit> Retain(Seq<string> paths) {
        FrozenSet<string> kept = paths.AsEnumerable().ToFrozenSet(StringComparer.Ordinal);
        return IO.lift(() => toSeq(_held.Keys.Where(key => !kept.Contains(key.Path)).ToArray()).Iter(key => ignore(_held.TryRemove(key))));
    }
}

internal readonly record struct FileGeneration(long Length, DateTime Created, DateTime Written) {
    internal static FileGeneration Of(SafeFileHandle file) => new(RandomAccess.GetLength(file), File.GetCreationTimeUtc(file), File.GetLastWriteTimeUtc(file));

    internal static Option<FileGeneration> At(string path) => Try.lift(() => {
        using SafeFileHandle file = File.OpenHandle(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
        return Of(file);
    }).Run().ToOption();
}
