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
        => from pending in IO.lift(static () => Atom((Rows: HashMap<TKey, TValue>(), Prior: HashMap<TKey, TValue>(), Live: true)))
           from released in Products.Released(IO.lift(() => ignore(pending.Swap(static _ => (HashMap<TKey, TValue>(), HashMap<TKey, TValue>(), false)))))
           select fun((TKey key, TValue value) => pending.SwapIO(held => held.Live ? (held.Rows.AddOrUpdate(key, value), held.Rows, true) : held)
               .Bind(posted => when(posted.Live && posted.Prior.IsEmpty, Post(
                   pending.SwapIO(static held => (HashMap<TKey, TValue>(), held.Rows, held.Live))
                       .Bind(taken => when(!taken.Prior.IsEmpty, IO.lift(() => ignore(Session.Start(drain(taken.Prior), label)))).As()))).As()));

    // --- [HOLDS]

    public static IO<T> Continuous<T>(IO<T> body) => Native.Available ? Native.Acquire(nameof(Continuous), Held).Bind(_ => body).Bracket() : body;

    [SupportedOSPlatform("macos")]
    private static unsafe rasm_rhino_status Held(rasm_rhino_session* session, rasm_rhino_handle* handle) {
        rasm_rhino_hold hold = new() { kind = rasm_rhino_hold_kind.main_loop };
        return DocumentNative.rasm_rhino_hold_add(session, &hold, handle);
    }
}
