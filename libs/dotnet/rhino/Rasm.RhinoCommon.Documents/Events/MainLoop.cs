using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CoreFoundation;
using Eto.Forms;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ApplicationEvents {
    public static HostEvent<Unit> Closing { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static h => RhinoApp.Closing += h, static h => RhinoApp.Closing -= h, static deliver => (_, args) => deliver(args)).Signal();

    public static HostEvent<Unit> EscapeKeyPressed { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static h => RhinoApp.EscapeKeyPressed += h, static h => RhinoApp.EscapeKeyPressed -= h, static deliver => (_, args) => deliver(args)).Signal();

    public static HostEvent<Unit> MainLoop { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static h => RhinoApp.MainLoop += h, static h => RhinoApp.MainLoop -= h, static deliver => (_, args) => deliver(args)).Signal();

    public static HostEvent<LicenseStateChangedEventArgs> LicenseStateChanged { get; } =
        HostEvent.Of<LicenseStateChangedEventArgs>(static h => RhinoApp.LicenseStateChanged += h, static h => RhinoApp.LicenseStateChanged -= h);

    public static HostEvent<Unit> RendererChanged { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static h => RhinoApp.RendererChanged += h, static h => RhinoApp.RendererChanged -= h, static deliver => (_, args) => deliver(args)).Signal();
}

public static class MainLoop {

    // --- [TURNS]

    private static readonly Ref<Seq<IO<Unit>>> s_posted = Ref(Seq<IO<Unit>>());

    public static HostEvent<Unit> Idle { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static h => RhinoApp.Idle += h, static h => RhinoApp.Idle -= h, static deliver => (_, args) => deliver(args)).Signal();

    public static IO<Unit> Turn
        => IO.lift(static () => Fault.Unless(!RhinoApp.IsRunningHeadless, RhinoReason.Unavailable, nameof(Turn)))
            .Bind(static _ => IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)))
            .Bind(static turned => Post(IO.lift(() => ignore(turned.TrySetResult()))).Bind(_ => Session.Waited(token => turned.Task.WaitAsync(token).ToUnit())));

    public static IO<Unit> Post(IO<Unit> work)
        => s_posted.Exchange(batch => batch.Add(work)).Bind(static prior => prior.IsEmpty ? ScheduleDrain() : unitIO).Uninterrupted;

    private static IO<Unit> ScheduleDrain()
        => RhinoApp.IsRunningHeadless switch {
            true when Application.Instance is { } app => IO.lift(() => app.AsyncInvoke(DrainPosted)),
            true => IO.lift(static () => ignore(Task.Run(DrainPosted, CancellationToken.None))),
            false => IO.lift(static () => RhinoApp.Idle += Drained) >> (OperatingSystem.IsMacOS()
                ? IO.lift(static () => DispatchQueue.MainQueue.DispatchAsync(DrainPosted))
                : Application.Instance is { } app ? IO.lift(() => app.AsyncInvoke(DrainPosted)) : IO.lift(static () => RhinoApp.InvokeOnUiThread(DrainPosted))),
        };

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
           from owner in IO.lift(static () => Session.Current.ToOption())
           from released in Scopes.Released(pending.Exchange(static _ => (None, false)).Map(unit))
           let flush = owner.Fold(pending.Exchange(static held => (None, held.Live)).Bind(taken => taken.Rows.Traverse(drain).As().Map(unit)),
               static (work, session) => Session.With(session, work))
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
