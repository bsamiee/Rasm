using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CoreFoundation;
using Eto.Forms;
using Microsoft.VisualStudio.Threading;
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

    private static readonly Lock s_postGate = new();
    private static readonly List<IO<Unit>> s_posted = [];

    public static HostEvent<Unit> Idle { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static h => RhinoApp.Idle += h, static h => RhinoApp.Idle -= h, static deliver => (_, args) => deliver(args)).Signal();

    public static IO<Unit> Turn
        => IO.lift(static () => Fault.Unless(!RhinoApp.IsRunningHeadless, RhinoReason.Unavailable, nameof(Turn)))
            .Bind(static _ => IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)))
            .Bind(static turned => Post(IO.lift(() => ignore(turned.TrySetResult()))).Bind(_ => Session.Waited(token => turned.Task.WaitAsync(token).ToUnit())));

    public static IO<Unit> Post(IO<Unit> work)
        => IO.lift(() => {
            bool first;
            lock (s_postGate) {
                first = s_posted.Count is 0;
                s_posted.Add(work);
            }
            if (first) ScheduleDrain();
        }).Uninterrupted;

    private static void ScheduleDrain() {
        if (!RhinoApp.IsRunningHeadless) {
            RhinoApp.Idle += Drained;
            if (OperatingSystem.IsMacOS()) DispatchQueue.MainQueue.DispatchAsync(DrainPosted);
            else if (Application.Instance is { } app) app.AsyncInvoke(DrainPosted);
            else RhinoApp.InvokeOnUiThread(DrainPosted);
            return;
        }
        if (Application.Instance is { } headlessApp) headlessApp.AsyncInvoke(DrainPosted);
        else ignore(Session.StartAsync(Session.PostHeadless(IO.lift(DrainPosted)), nameof(Post)));
    }

    private static void Drained(object? sender, EventArgs args) => DrainPosted();

    private static void DrainPosted() {
        if (!RhinoApp.IsRunningHeadless) RhinoApp.Idle -= Drained;
        Seq<IO<Unit>> batch;
        lock (s_postGate) {
            if (s_posted.Count is 0) return;
            batch = toSeq(s_posted).Strict();
            s_posted.Clear();
        }
        ignore(Session.Run(Calls.Each(batch).Map(unit), nameof(Post)));
    }

    // --- [MAILBOXES]

    public static IO<Func<TKey, TValue, IO<Unit>>> Mailbox<TKey, TValue>(
        Func<HashMap<TKey, TValue>, IO<Unit>> drain, [CallerArgumentExpression(nameof(drain))] string label = "") where TKey : notnull
        => Scopes.Attached(
            from gate in Scopes.Acquired(IO.lift(static () => new AsyncSemaphore(1)))
            from latest in IO.lift(static () => Ref(Option<IO<Unit>>.None))
            from drained in Scopes.Released(latest.Exchange(static _ => None).Bind(static join => join.IfNone(unitIO)))
            from post in Gathered(HashMap<TKey, TValue>(), static (HashMap<TKey, TValue> rows, (TKey Key, TValue Value) row) => rows.AddOrUpdate(row.Key, row.Value),
                rows => IO.lift(() => {
                    Task<AsyncSemaphore.Releaser> entered = gate.EnterAsync(CancellationToken.None);
                    IO<Unit> join = Session.StartJoined(
                        IO.liftVAsync(async environment => {
                            using AsyncSemaphore.Releaser held = await entered.ConfigureAwait(false);
                            return await drain(rows).RunAsync(environment).ConfigureAwait(false);
                        }),
                        () => ignore(ReleaseSkippedAsync(entered)),
                        label);
                    return ignore(latest.Swap(_ => Some(join)));
                }))
            select fun((TKey key, TValue value) => post((key, value))));

    private static async Task ReleaseSkippedAsync(Task<AsyncSemaphore.Releaser> entered) {
        using AsyncSemaphore.Releaser held = await entered.ConfigureAwait(false);
    }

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
