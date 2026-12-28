using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CoreFoundation;
using Eto.Forms;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MainLoop {
    private static readonly Ref<Seq<IO<Unit>>> s_posted = Ref(Seq<IO<Unit>>());

    public static HostEvent<Unit> Idle { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static h => RhinoApp.Idle += h, static h => RhinoApp.Idle -= h, static deliver => (_, args) => deliver(args)).Signal();

    // --- [TURNS]

    public static IO<Unit> Turn
        => IO.lift(static () => Fault.Unless(!RhinoApp.IsRunningHeadless, RhinoReason.Unavailable, nameof(Turn)))
            .Bind(static _ => IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)))
            .Bind(static turned => Post(IO.lift(() => ignore(turned.TrySetResult()))).Bind(_ => Session.Waited(token => turned.Task.WaitAsync(token).ToUnit())));

    public static IO<Unit> Post(IO<Unit> work)
        => (from owner in Session.Owner
            let owned = Session.With(owner, work | @catch(static error => IO.lift(() => Session.Failed(error, nameof(Post)))))
            from prior in s_posted.Exchange(batch => batch.Add(owned))
            from scheduled in prior.IsEmpty ? ScheduleDrain() : unitIO
            select unit).Uninterrupted;

    private static IO<Unit> ScheduleDrain()
        => RhinoApp.IsRunningHeadless switch {
            true when Application.Instance is { } app => IO.lift(() => app.AsyncInvoke(DrainPosted)),
            true => IO.lift(static () => ignore(ThreadPool.UnsafeQueueUserWorkItem(static _ => DrainPosted(), state: null))),
            false => IO.lift(static () => RhinoApp.Idle += Drained) >> (OperatingSystem.IsMacOS()
                ? IO.lift(DispatchDrain)
                : Application.Instance is { } app ? IO.lift(() => app.AsyncInvoke(DrainPosted)) : IO.lift(static () => RhinoApp.InvokeOnUiThread(DrainPosted))),
        };

    [SupportedOSPlatform("macos")]
    private static void DispatchDrain() => DispatchQueue.MainQueue.DispatchAsync(DrainPosted);

    private static void Drained(object? sender, EventArgs args) => DrainPosted();

    private static void DrainPosted()
        => ignore(Session.Joined(
            (RhinoApp.IsRunningHeadless ? unitIO : IO.lift(static () => RhinoApp.Idle -= Drained))
                >> s_posted.Exchange(static _ => []).Bind(static batch => Calls.Each(batch).Map(unit)))
            .IfFail(static error => Session.Failed(error, nameof(Post))));

    // --- [MAILBOXES]

    public static IO<Func<TKey, TValue, IO<Unit>>> Mailbox<TKey, TValue>(
        Func<HashMap<TKey, TValue>, IO<Unit>> drain, [CallerArgumentExpression(nameof(drain))] string label = "") where TKey : notnull
        => Scopes.Attached(
            from latest in IO.lift(static () => Atom(unitIO))
            from drained in Scopes.Released(latest.ValueIO.Bind(static completion => completion))
            from post in Gathered(HashMap<TKey, TValue>(), static (HashMap<TKey, TValue> rows, (TKey Key, TValue Value) row) => rows.AddOrUpdate(row.Key, row.Value),
                rows => IO.lift(() => {
                    IO<Unit> completion = Session.StartJoined(unitIO.Bind(_ => drain(rows)), latest.Value, label);
                    return ignore(latest.Swap(_ => completion));
                }))
            select fun((TKey key, TValue value) => post((key, value))));

    internal static IO<Func<TValue, IO<Unit>>> Gathered<TBatch, TValue>(TBatch empty, Func<TBatch, TValue, TBatch> add, Func<TBatch, IO<Unit>> drain)
        => from pending in IO.lift(static () => Ref((Rows: Option<TBatch>.None, Live: true)))
           from owner in Session.Owner
           from released in Scopes.Released(pending.Exchange(static _ => (None, false)).Map(unit))
           let flush = Session.With(owner, pending.Exchange(static held => (None, held.Live)).Bind(taken => taken.Rows.Traverse(drain).As().Map(unit)))
           select fun((TValue value) => pending.Exchange(held => held.Live ? (Some(add(held.Rows.IfNone(empty), value)), true) : held)
               .Bind(prior => when(prior.Live && prior.Rows.IsNone, Post(flush)).As()).Uninterrupted);

    // --- [HOLDS]

    public static unsafe IO<T> Continuous<T>(IO<T> body) => unitIO.Bind(_ => Native.Available ? (Native.Acquire(nameof(Continuous), DocumentNative.rhino_main_loop_hold_add) >> body).Bracket() : body);
}
