using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CoreFoundation;
using Eto.Forms;
using Rasm.RhinoCommon.Bindings;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MainLoop {
    private static readonly Ref<(Seq<IO<Unit>> Rows, bool Scheduled)> s_posted = Ref((Seq<IO<Unit>>(), false));

    public static HostEvent<Unit> Idle { get; } =
        HostEvent.Of(static h => RhinoApp.Idle += h, static h => RhinoApp.Idle -= h);

    // --- [TURNS]

    public static IO<Unit> Turn
        => IO.lift(static () => Fault.Unless(!RhinoApp.IsRunningHeadless, RhinoReason.Unavailable, nameof(Turn)))
            .Bind(static _ => IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)))
            .Bind(static turned => Post(IO.lift(() => ignore(turned.TrySetResult()))).Bind(_ => Session.Waited(token => turned.Task.WaitAsync(token).ToUnit())));

    public static IO<Unit> Post(IO<Unit> work)
        => (from owner in Session.Owner
            let owned = Session.With(owner, work | @catch(static error => IO.lift(() => Session.Failed(error, nameof(Post)))))
            from prior in s_posted.Exchange(batch => (batch.Rows.Add(owned), true))
            from scheduled in prior.Scheduled ? unitIO : ScheduleDrain()
            select unit).Uninterrupted;

    private static IO<Unit> ScheduleDrain()
        => IO.lift(static () => new Batch()).Bind(static batch => batch.Schedule)
            | @catch(error => s_posted.Exchange(static held => (held.Rows, false)).Bind(_ => IO.fail<Unit>(error)));

    private sealed class Batch {
        private readonly bool _idle = !RhinoApp.IsRunningHeadless && RhinoApp.IsOnMainThread;
        private bool _claimed;

        internal IO<Unit> Schedule => _idle
            ? IO.lift(() => RhinoApp.Idle += OnIdle) >> (Dispatch | @catch(static error => IO.lift(() => Session.Failed(error, nameof(Post)))))
            : Dispatch;

        private IO<Unit> Dispatch => (RhinoApp.IsRunningHeadless, Application.Instance) switch {
            (false, _) when OperatingSystem.IsMacOS() => IO.lift(DispatchOnMac),
            (_, { } app) => IO.lift(() => app.AsyncInvoke(Drain)),
            (true, _) => IO.lift(() => ignore(ThreadPool.UnsafeQueueUserWorkItem(static batch => batch.Drain(), this, preferLocal: false))),
            _ when _idle => unitIO,
            _ => IO.lift(() => RhinoApp.InvokeOnUiThread(Drain)),
        };

        [SupportedOSPlatform("macos")]
        private void DispatchOnMac() => DispatchQueue.MainQueue.DispatchAsync(Drain);

        private void OnIdle(object? sender, EventArgs args) => Drain();

        private void Drain() {
            if (Interlocked.Exchange(ref _claimed, value: true)) return;
            IO<Unit> next = s_posted.Exchange(static held => (held.Rows, !held.Rows.IsEmpty))
                .Bind(static held => held.Rows.IsEmpty ? unitIO : ScheduleDrain());
            ignore(Session.Joined((when(_idle, IO.lift(() => RhinoApp.Idle -= OnIdle)).As()
                    >> s_posted.Exchange(static _ => ([], true)).Bind(static batch => batch.Rows.RunEvery()))
                .OnMainThread.Ensuring(next)).IfFail(static error => Session.Failed(error, nameof(Post))));
        }
    }

    // --- [MAILBOXES]

    public static IO<Func<TKey, TValue, IO<Unit>>> Mailbox<TKey, TValue>(
        Func<HashMap<TKey, TValue>, IO<Unit>> drain, [CallerArgumentExpression(nameof(drain))] string label = "") where TKey : notnull
        => Scopes.Attached(
            from latest in IO.lift(static () => new DeliveryQueue())
            from drained in Scopes.Released(latest.Close)
            from post in Gathered(HashMap<TKey, TValue>(), static (HashMap<TKey, TValue> rows, (TKey Key, TValue Value) row) => rows.AddOrUpdate(row.Key, row.Value),
                rows => IO.lift(() => latest.Start(unitIO.Bind(_ => drain(rows)), label)))
            select fun((TKey key, TValue value) => post((key, value))));

    private sealed class DeliveryQueue {
        private readonly Lock _gate = new();
        private IO<Unit>? _last = unitIO;

        internal void Start(IO<Unit> work, string label) {
            lock (_gate) _last = _last is { } previous ? Session.StartJoined(work, previous, label) : null;
        }

        internal IO<Unit> Close => IO.lift(() => {
            lock (_gate) {
                IO<Unit>? pending = _last;
                _last = null;
                return pending ?? unitIO;
            }
        }).Flatten();
    }

    internal static IO<Func<TValue, IO<Unit>>> Gathered<TBatch, TValue>(TBatch empty, Func<TBatch, TValue, TBatch> add, Func<TBatch, IO<Unit>> drain)
        => from pending in IO.lift(static () => Ref((Rows: Option<TBatch>.None, Live: true)))
           from owner in Session.Owner
           from released in Scopes.Released(pending.Exchange(static _ => (None, false)).Map(unit))
           let flush = Session.With(owner, pending.Exchange(static held => (None, held.Live)).Bind(taken => taken.Rows.Traverse(drain).As().Map(unit)))
           select fun((TValue value) => pending.Exchange(held => held.Live ? (Some(add(held.Rows.IfNone(empty), value)), true) : held)
               .Bind(prior => when(prior.Live && prior.Rows.IsNone, Post(flush)).As()).Uninterrupted);

    // --- [HOLDS]

    public static unsafe IO<T> Continuous<T>(IO<T> body) => unitIO.Bind(_ => Native.Available ? (Native.Acquire(nameof(Continuous), NativeMethods.rhino_main_loop_hold_add) >> body).Bracket() : body);
}
