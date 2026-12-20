using Microsoft.VisualStudio.Threading;

namespace Rasm.Skia.Mounting;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class TurnGate<TItem> : IDisposable {
    private readonly AsyncSemaphore _serial = new(1);
    private readonly Lock _gate = new();
    private bool _disposed;
    private int _activeThreadId;
    private ImmutableQueue<(TItem Item, Option<Action> OnDrop)> _reentrant = [];

    internal bool IsDisposed => Volatile.Read(ref _disposed);

    internal async ValueTask<Option<TResult>> RunAsync<TResult>(TItem item, Option<Action> onDrop, Option<Action> onEnqueued,
        Func<ValueTask<TResult>> run, CancellationToken token) where TResult : notnull {
        bool enqueued;
        lock (_gate) {
            enqueued = !_disposed && _activeThreadId == Environment.CurrentManagedThreadId;
            if (enqueued) _reentrant = _reentrant.Enqueue((item, onDrop));
        }

        if (enqueued) {
            onEnqueued.Iter(static queued => queued());
            return None;
        }

        bool acquired = false;
        try {
            using AsyncSemaphore.Releaser lease = await _serial.EnterAsync(token).ConfigureAwait(false);
            acquired = true;
            return Some(await run().ConfigureAwait(false));
        } catch (ObjectDisposedException) when (!acquired) {
            return None;
        } finally {
            if (!acquired) onDrop.Iter(static release => release());
        }
    }

    internal TResult RunReentrant<TResult>(Func<TResult> run) {
        lock (_gate) _activeThreadId = Environment.CurrentManagedThreadId;
        try {
            return run();
        } finally {
            lock (_gate) _activeThreadId = 0;
        }
    }

    internal Option<(TItem Item, Option<Action> OnDrop)> DequeueReentrant() {
        lock (_gate) {
            if (_disposed || _reentrant.IsEmpty) return None;
            _reentrant = _reentrant.Dequeue(out (TItem Item, Option<Action> OnDrop) next);
            return Some(next);
        }
    }

    internal Option<Seq<Action>> Close() {
        ImmutableQueue<(TItem Item, Option<Action> OnDrop)> reentrant;
        lock (_gate) {
            if (_disposed) return None;
            _disposed = true;
            reentrant = _reentrant;
            _reentrant = [];
        }

        _serial.Dispose();
        return Some(toSeq(reentrant).Choose(static queued => queued.OnDrop).Strict());
    }

    public void Dispose() => Close().Iter(static dropped => dropped.Iter(static release => release()));
}
