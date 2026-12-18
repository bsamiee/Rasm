using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MainLoop {

    // --- [TURNS]

    private static readonly Ref<Seq<IO<Unit>>> s_posted = Ref(Seq<IO<Unit>>());

    public static HostEvent<Unit> Idle { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static h => RhinoApp.Idle += h, static h => RhinoApp.Idle -= h, static deliver => (_, args) => deliver(args)).Signal();

    public static IO<Unit> Turn
        => IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
            .Bind(static turned => Post(IO.lift(() => ignore(turned.TrySetResult()))).Bind(_ => Session.Waited(token => turned.Task.WaitAsync(token).ToUnit())));

    public static IO<Unit> Post(IO<Unit> work)
        => s_posted.Exchange(rows => rows.Add(work))
            .Bind(static prior => when(prior.IsEmpty, IO.lift(static () => RhinoApp.Idle += Drained)).As()).Uninterrupted;

    private static void Drained(object? sender, EventArgs args)
        => ignore(Session.Run(
            from removed in IO.lift(static () => RhinoApp.Idle -= Drained)
            from batch in s_posted.Exchange(static _ => [])
            from ran in Calls.Each(batch)
            select unit, nameof(Post)));

    // --- [MAILBOXES]

    public static IO<Func<TKey, TValue, IO<Unit>>> Mailbox<TKey, TValue>(
        Func<HashMap<TKey, TValue>, IO<Unit>> drain, [CallerArgumentExpression(nameof(drain))] string label = "") where TKey : notnull
        => Gathered(HashMap<TKey, TValue>(), static (HashMap<TKey, TValue> rows, (TKey Key, TValue Value) row) => rows.AddOrUpdate(row.Key, row.Value),
                rows => IO.lift(() => ignore(Session.StartAsync(drain(rows), label))))
            .Map(static post => fun((TKey key, TValue value) => post((key, value))));

    internal static IO<Func<TValue, IO<Unit>>> Gathered<TBatch, TValue>(TBatch empty, Func<TBatch, TValue, TBatch> add, Func<TBatch, IO<Unit>> drain)
        => from pending in IO.lift(static () => Ref((Rows: Option<TBatch>.None, Live: true)))
           from released in Scopes.Released(pending.Exchange(static _ => (None, false)).Map(unit))
           let flush = pending.Exchange(static held => (None, held.Live)).Bind(taken => taken.Rows.Traverse(drain).As().Map(unit))
           select fun((TValue value) => pending.Exchange(held => held.Live ? (Some(add(held.Rows.IfNone(empty), value)), true) : held)
               .Bind(prior => when(prior.Live && prior.Rows.IsNone, Post(flush)).As()).Uninterrupted);

    // --- [HOLDS]

    public static unsafe IO<T> Continuous<T>(IO<T> body) => unitIO.Bind(_ => Native.Available ? (Native.Acquire(nameof(Continuous), Held) >> body).Bracket() : body);

    [SupportedOSPlatform("macos")]
    private static unsafe rhino_status Held(rhino_session* session, rhino_handle* handle) {
        rhino_hold hold = new() { kind = rhino_hold_kind.main_loop };
        return DocumentNative.rhino_hold_add(session, &hold, handle);
    }
}
