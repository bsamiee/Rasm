using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using AppKit;
using CoreFoundation;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Foundation;
using Rasm.Traversals;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Eto.Panes;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Mounting;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Eto;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IPaneHostHandler {
    public PaneHost Made(TimeProvider clock, Func<Key, Option<AccessibilityNode>, IO<Control>> native, Option<Func<KeyGuardContext, bool>> interceptsKey);
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record PaneHost {
    public static ActivitySource Activities { get; } = new(typeof(PaneHost).Namespace ?? nameof(PaneHost), typeof(PaneHost).Assembly.GetName().Version?.ToString());

    public sealed record AppKit(AppKitPaneHost Host) : PaneHost;

    public sealed record Raster(RasterPaneHost Host) : PaneHost;

    public IPaneHost Hosted => this switch { AppKit appKit => appKit.Host, Raster raster => raster.Host };

    public IO<Unit> Cover(Window main, HashMap<Key, (Window Owner, RectangleF Frame)> regions)
        => this switch {
            Raster raster => raster.Host.Cover(main, regions),
            AppKit appKit when OperatingSystem.IsMacOS() => CoverAppKit(appKit.Host, main, regions),
            AppKit => IO.fail<Unit>(Fault.Of(SkiaReason.Refused, main)),
        };

    [SupportedOSPlatform("macos")]
    private static IO<Unit> CoverAppKit(AppKitPaneHost host, Window main, HashMap<Key, (Window Owner, RectangleF Frame)> regions)
        => IO.lift(() => (
            Origin: Optional(main.ControlObject as NSWindow),
            Views: toHashMap(regions.AsIterable().Choose(static entry =>
                Optional(entry.Value.Owner.ControlObject as NSWindow)
                    .Bind(static window => Optional(window.ContentView))
                    .Map(view => (entry.Key, view)))))).Bind(bound => host.Cover(bound.Origin, bound.Views));

    internal static Option<(UnitPoint Edge, SKRect Frame)> Edged(SKRect union, SKRect docked)
        => docked.IsEmpty || union.IsEmpty ? None : Some(Seq(
                (Edge: UnitPoint.Trailing, Exposed: (docked.Right - union.Right) / docked.Width),
                (Edge: UnitPoint.Leading, Exposed: (union.Left - docked.Left) / docked.Width),
                (Edge: UnitPoint.Bottom, Exposed: (docked.Bottom - union.Bottom) / docked.Height),
                (Edge: UnitPoint.Top, Exposed: (union.Top - docked.Top) / docked.Height))
            .MaxBy(static side => float.Min(side.Exposed, 1f)))
            .Filter(static side => side.Exposed > 0f)
            .Map(side => (side.Edge, SKRect.Create(docked.Left - union.Left, docked.Top - union.Top, docked.Width, docked.Height)));

    internal static SKRect RegionUnion(Seq<RectangleF> frames, SKPoint origin)
        => frames.Select(frame => SKRect.Create(frame.X - origin.X, frame.Y - origin.Y, frame.Width, frame.Height)).Aggregate(SKRect.Union);

    internal static Unit Recorded(string operation, Error error, Option<Action<Error>> faulted) {
        if (!error.IsCancellation) {
            using Activity? span = Activities.StartActivity(operation);
            _ = span.Failed(error);
            faulted.Iter(log => log(error));
        }

        return unit;
    }

    internal static Fin<T> Observed<T>(Fin<T> result, string operation, Option<Action<Error>> faulted)
        => result.MapFail(error => Recorded(operation, error, faulted).Return(error));

    internal static Unit Observed(Fin<Unit> result, string operation, Option<Action<Error>> faulted)
        => result.IfFail(error => Recorded(operation, error, faulted));

    internal static void Prefetch(Painter painter, Painting painting, float scale, Action invalidate, Action<Error> faulted, CancellationToken token) {
        ResourceLease lease = painting.Retain();
        EnvIO scope = EnvIO.New(token: token);
        painter.Prefetch(painting, scale, Some(invalidate))
            .Try().Run().As()
            .Map(result => Observed(result, nameof(Painter.Prefetch), Some(faulted)))
            .Ensuring(IO.lift(Released))
            .Fork().RunSafe(scope)
            .IfFail(error => {
                Released();
                _ = Recorded(nameof(Painter.Prefetch), error, Some(faulted));
            });

        void Released() {
            lease.Dispose();
            scope.Dispose();
        }
    }

    internal static T OnUi<T>(Func<T> action)
        => Application.Instance is { IsUIThread: false } app ? app.Invoke(action) : action();

    internal static Unit OnUi(Action action) => OnUi(fun(action));

    internal static Unit PostUi(Action action)
        => Application.Instance is { } app ? fun(() => app.AsyncInvoke(action))() : fun(action)();

    [SupportedOSPlatform("macos")]
    internal static T OnMain<T>(Func<T> action) {
        if (NSThread.IsMain) return action();
        StrongBox<Fin<T>> result = new();
        DispatchQueue.MainQueue.DispatchSync(() => result.Value = Try.lift(action).Run());
        return result.Value!.ThrowIfFail();
    }

    [SupportedOSPlatform("macos")]
    internal static Unit OnMain(Action action) => OnMain(fun(action));

    [SupportedOSPlatform("macos")]
    internal static Unit PostMain(Action action) {
        DispatchQueue.MainQueue.DispatchAsync(action);
        return unit;
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class InterfaceControl : Panel {

    // --- [STATE]

    private readonly TimeProvider _clock;
    private readonly Lock _sessionGate = new();
    private readonly CancellationTokenSource _stopping = new();
    private Task _opening = Task.CompletedTask;
    private Option<IDisposable> _shown;
    private volatile bool _closed;
    private bool _detached;

    public InterfaceControl(TimeProvider clock, Option<Func<KeyGuardContext, bool>> interceptsKey = default) {
        _clock = clock;
        IO<Control> Placed(Key key, Option<AccessibilityNode> node) => Native(key, node.Map(static held => held.Spoken).IfNone(Accessible.Derived));

        Host = Platform.Instance.Supports<IPaneHostHandler>()
            ? Platform.Instance.CreateShared<IPaneHostHandler>().Made(clock, Placed, interceptsKey)
            : new PaneHost.Raster(new RasterPaneHost(clock) { Native = Placed });
        Content = Host switch {
            PaneHost.Raster raster => raster.Host.Docked,
            PaneHost.AppKit appKit when OperatingSystem.IsMacOS() => appKit.Host.Docked,
            PaneHost.AppKit => throw new PlatformNotSupportedException(),
        };
    }

    public Func<Key, Accessible, IO<Control>> Native { get; init; } = static (_, _) => IO.lift<Control>(static () => new Panel());

    public PaneHost Host { get; }

    // --- [SESSIONS]

    public IO<InterfaceSession<TState>> Show<TState>(Store<TState> store, StateSource<SessionLayout> layout, Interface<TState> declared) where TState : notnull
        => IO.liftVAsync(environment => ShowAsync(declared.Open(Host.Hosted, store, layout, _clock), environment))
            .Bind(static result => IO.lift(result));

    private async ValueTask<Fin<InterfaceSession<TState>>> ShowAsync<TState>(IO<InterfaceSession<TState>> open, EnvIO environment) where TState : notnull {
        TaskCompletionSource turn = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Task predecessor;
        lock (_sessionGate) {
            if (_closed) return Fault.Of(SkiaReason.Refused, nameof(InterfaceControl));
            (predecessor, _opening) = (_opening, turn.Task);
        }

        try {
            await predecessor.ConfigureAwait(false);
            using CancellationTokenSource stopping = CancellationTokenSource.CreateLinkedTokenSource(environment.Token, _stopping.Token);
            using EnvIO scope = EnvIO.New(environment.Resources, stopping.Token, stopping, environment.SyncContext);
            IO<InterfaceSession<TState>> showing = IO.lift<Unit>(Started).Bind(_ => open.Transferring(Adopt, Abandon));
            return await PaneHost.OnUi(() => showing.RunSafeAsync(scope).AsTask()).ConfigureAwait(false);
        } finally {
            bool release;
            lock (_sessionGate) {
                turn.SetResult();
                release = _detached && ReferenceEquals(_opening, turn.Task);
            }

            if (release) _ = PaneHost.OnUi(Released);
        }

        Fin<Unit> Started() => Fault.Unless(!_closed, SkiaReason.Refused, nameof(InterfaceControl)).Map(_ => Closed());

        IO<InterfaceSession<TState>> Adopt(InterfaceSession<TState> session)
            => IO.lift<InterfaceSession<TState>>(() => PaneHost.OnUi(() => Adopted(session)));

        static IO<Unit> Abandon(InterfaceSession<TState> session) => IO.lift(() => PaneHost.OnUi(session.Dispose));

        Fin<InterfaceSession<TState>> Adopted(InterfaceSession<TState> session)
            => Fault.Unless(!_closed, SkiaReason.Refused, nameof(InterfaceControl)).Map(_ => {
                _shown = Some<IDisposable>(session);
                return session;
            });
    }

    private Unit Closed() {
        Option<IDisposable> prior = _shown;
        _shown = None;
        return prior.Iter(static held => held.Dispose());
    }

    private Unit Released() {
        try {
            return Closed();
        } finally {
            _stopping.Dispose();
            Host.Hosted.Dispose();
        }
    }

    // --- [RELEASE]

    protected override void Dispose(bool disposing) {
        if (!disposing) {
            base.Dispose(disposing);
            return;
        }

        lock (_sessionGate) {
            if (_closed) return;
            _closed = true;
        }

        try {
            _stopping.Cancel();
            Content = null;
        } finally {
            bool release;
            lock (_sessionGate) {
                _detached = true;
                release = _opening.IsCompleted;
            }

            try {
                if (release) _ = Released();
            } finally {
                base.Dispose(disposing);
            }
        }
    }
}
