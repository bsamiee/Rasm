using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MainLoop {

    // --- [TURNS]

    private static readonly Atom<(Seq<IO<Unit>> Rows, Seq<IO<Unit>> Prior)> s_posted = Atom((Rows: Seq<IO<Unit>>(), Prior: Seq<IO<Unit>>()));

    public static HostEvent<Unit> Idle { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static h => RhinoApp.Idle += h, static h => RhinoApp.Idle -= h, static deliver => (_, args) => deliver(args)).Signal;

    public static IO<Unit> Turn
        => IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
            .Bind(static turned => Post(IO.lift(() => ignore(turned.TrySetResult()))).Bind(_ => Session.Waited(token => turned.Task.WaitAsync(token).ToUnit())));

    public static IO<Unit> Post(IO<Unit> work)
        => s_posted.SwapIO(held => (held.Rows.Add(work), held.Rows))
            .Bind(static held => when(held.Prior.IsEmpty, IO.lift(static () => RhinoApp.Idle += Drained)).As());

    private static void Drained(object? sender, EventArgs args)
        => ignore(Session.Run(
            from removed in IO.lift(static () => RhinoApp.Idle -= Drained)
            from taken in s_posted.SwapIO(static held => (Seq<IO<Unit>>(), held.Rows))
            from ran in Products.Each(taken.Prior)
            select unit, nameof(Post)));

    // --- [MAILBOXES]

    public static IO<Func<TKey, TValue, IO<Unit>>> Mailbox<TKey, TValue>(
        Func<HashMap<TKey, TValue>, IO<Unit>> drain, [CallerArgumentExpression(nameof(drain))] string label = "") where TKey : notnull
        => Gathered(HashMap<TKey, TValue>(), static (HashMap<TKey, TValue> rows, (TKey Key, TValue Value) row) => rows.AddOrUpdate(row.Key, row.Value), rows => IO.lift(() => ignore(Session.StartAsync(drain(rows), label))))
            .Map(static post => fun((TKey key, TValue value) => post((key, value))));

    internal static IO<Func<TValue, IO<Unit>>> Gathered<TBatch, TValue>(TBatch empty, Func<TBatch, TValue, TBatch> add, Func<TBatch, IO<Unit>> drain) where TBatch : IEquatable<TBatch>
        => from pending in IO.lift(() => Atom((Rows: empty, Prior: empty, Live: true)))
           from released in Products.Released(() => pending.Swap(_ => (empty, empty, false)))
           select fun((TValue value) => pending.SwapIO(held => held.Live ? (add(held.Rows, value), held.Rows, true) : held)
               .Bind(posted => when(posted.Live && posted.Prior.Equals(empty), Post(
                   pending.SwapIO(held => (empty, held.Rows, held.Live))
                       .Bind(taken => when(!taken.Prior.Equals(empty), drain(taken.Prior)).As()))).As()));

    // --- [HOLDS]

    public static unsafe IO<T> Continuous<T>(IO<T> body) => unitIO.Bind(_ => Native.Available ? (Native.Acquire(nameof(Continuous), Held) >> body).Bracket() : body);

    [SupportedOSPlatform("macos")]
    private static unsafe rasm_rhino_status Held(rasm_rhino_session* session, rasm_rhino_handle* handle) {
        rasm_rhino_hold hold = new() { kind = rasm_rhino_hold_kind.main_loop };
        return DocumentNative.rasm_rhino_hold_add(session, &hold, handle);
    }
}
