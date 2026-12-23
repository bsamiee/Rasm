using Rasm.Storage.Watching;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed partial class FolderInterpreter {
    protected internal override Fin<Execution<WatchSubscription>> OpenWatch(string channel, Option<string> prefix)
        => _address.ResolvedFolder(channel).Map(folder => Execution.Direct(WatchSubscription.FromSource(channel, prefix,
            from _ in FilePublication.OffUi(FilePublication.Answered(folder, IO.lift(() => _address.Confined(folder)).Bind(_ => IO.lift(() => Directory.CreateDirectory(folder)))))
            from watcher in use(() => new FileWatcher(folder, prefix))
            from started in IO.lift(watcher.Started)
            select new Source<ChangeNotice>(
                from notice in started.Notices.runSource
                from at in Now
                select new ChangeNotice(channel, notice.Key, notice.Kind, notice.Data, at)))));
}

file sealed class FileWatcher(FolderPath folder, Option<string> prefix) : IDisposable {
    private readonly NoticeBuffer<(string Key, ChangeKind Kind, Option<string> Data)> _buffer
        = new(256, static _ => ("", ChangeKind.Invalidated, None));

    private readonly FileSystemWatcher _watcher = new(folder) {
        IncludeSubdirectories = true,
        NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size,
    };

    internal Source<(string Key, ChangeKind Kind, Option<string> Data)> Notices => _buffer.Notices;

    internal FileWatcher Started() {
        _watcher.Created += (_, change) => ignore(Directory.Exists(change.FullPath)
            ? Posted(Key(change.FullPath), ChangeKind.Invalidated, None)
            : Posted(Scoped(Key(change.FullPath)), ChangeKind.Upserted, None));
        _watcher.Changed += (_, change) => Posted(Scoped(Key(change.FullPath)).Filter(_ => !Directory.Exists(change.FullPath)), ChangeKind.Upserted, None);
        _watcher.Deleted += (_, change) => Removed(Key(change.FullPath));
        _watcher.Renamed += (_, change) => ignore((Key(change.FullPath), Key(change.OldFullPath)) switch {
            (var key, var old) when Directory.Exists(change.FullPath) => Posted(key || old, ChangeKind.Invalidated, key.Bind(_ => old)),
            (var key, var old) => (Scoped(key), Scoped(old)) switch {
                ( { IsSome: true } next, { IsSome: true } prior) => Posted(next, ChangeKind.Renamed, prior),
                ( { IsSome: true } next, _) => Posted(next, ChangeKind.Upserted, None),
                _ => Removed(old),
            },
        });
        _watcher.Error += (_, failure) => ignore(failure.GetException() switch {
            InternalBufferOverflowException => _buffer.Publish(("", ChangeKind.Invalidated, None), replace: true),
            var thrown => _buffer.Complete(thrown),
        });
        _watcher.EnableRaisingEvents = true;
        return this;
    }

    private Option<string> Key(string path)
        => Some(Path.GetRelativePath(folder, path).Replace(Path.DirectorySeparatorChar, '/'))
            .Filter(static relative => !FolderAddress.Concealed(relative))
            .Map(static relative => FolderAddress.Document(relative).Map(static document => document.Key).IfNone(relative));

    private Option<string> Scoped(Option<string> key) => key.Filter(name => prefix.ForAll(stated => name.StartsWith(stated, StringComparison.Ordinal)));

    private Unit Removed(Option<string> key)
        => key.Exists(name => prefix.Exists(stated => stated.StartsWith(name + '/', StringComparison.Ordinal)))
            ? Posted(key, ChangeKind.Invalidated, None)
            : Posted(Scoped(key), ChangeKind.Deleted, None);

    private Unit Posted(Option<string> key, ChangeKind kind, Option<string> data) => key.Iter(held => ignore(_buffer.Publish((held, kind, data))));

    public void Dispose() {
        using NoticeBuffer<(string Key, ChangeKind Kind, Option<string> Data)> owned = _buffer;
        _watcher.Dispose();
    }
}
