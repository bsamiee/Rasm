using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using AppKit;
using CoreFoundation;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Foundation;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rasm.UI.Mounting;
using SkiaSharp;

namespace Rasm.UI.Eto;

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
            AppKit => IO.fail<Unit>(Fault.Of(UIReason.Refused, main)),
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

    internal static T OnUi<T>(Func<T> action)
        => Application.Instance is { IsUIThread: false } app ? app.Invoke(action) : action();

    internal static Unit OnUi(Action action)
        => Application.Instance is { IsUIThread: false } app ? fun(() => app.Invoke(action))() : fun(action)();

    internal static Unit PostUi(Action action)
        => Application.Instance is { } app ? fun(() => app.AsyncInvoke(action))() : fun(action)();

    [SupportedOSPlatform("macos")]
    internal static T OnMain<T>(Func<T> action) {
        if (NSThread.IsMainThread) return action();
        StrongBox<T?> result = new();
        DispatchQueue.MainQueue.DispatchSync(() => result.Value = action());
        return result.Value!;
    }

    [SupportedOSPlatform("macos")]
    internal static Unit OnMain(Action action) {
        if (NSThread.IsMainThread) {
            action();
            return unit;
        }

        DispatchQueue.MainQueue.DispatchSync(action);
        return unit;
    }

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
    private Option<IDisposable> _shown;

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

    public Func<Key, Accessible, IO<Control>> Native { get; init; } = static (_, _) => IO.pure<Control>(new Panel());

    public PaneHost Host { get; }

    // --- [SESSIONS]

    public IO<InterfaceSession<TState>> Show<TState>(Store<TState> store, StateSource<SessionLayout> layout, Interface<TState> declared) where TState : notnull
        => from closed in Closed
           from opened in declared.Open(Host.Hosted, store, layout, _clock)
           from kept in IO.lift(() => PaneHost.OnUi(() => ignore(_shown = Some<IDisposable>(opened))))
           select opened;

    private IO<Unit> Closed
        => IO.lift(() => PaneHost.OnUi(() => {
            Option<IDisposable> prior = _shown;
            _shown = None;
            prior.Iter(static held => held.Dispose());
        }));

    // --- [RELEASE]

    protected override void Dispose(bool disposing)
        => when(!IsDisposed, when(disposing, Closed.Ensuring(IO.lift(Host.Hosted.Dispose))).As().Ensuring(IO.lift(() => base.Dispose(disposing)))).As().Run();
}
