using Eto;
using Eto.Forms;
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
    public sealed record AppKit(AppKitPaneHost Host) : PaneHost;

    public sealed record Raster(RasterPaneHost Host) : PaneHost;

    public IPaneHost Hosted => this switch { AppKit appKit => appKit.Host, Raster raster => raster.Host };

    internal static Option<(UnitPoint Edge, SKRect Frame)> Edged(SKRect union, SKRect docked)
        => docked.IsEmpty || union.IsEmpty ? None : Some(Seq(
                (Edge: UnitPoint.Trailing, Exposed: (docked.Right - union.Right) / docked.Width),
                (Edge: UnitPoint.Leading, Exposed: (union.Left - docked.Left) / docked.Width),
                (Edge: UnitPoint.Bottom, Exposed: (docked.Bottom - union.Bottom) / docked.Height),
                (Edge: UnitPoint.Top, Exposed: (union.Top - docked.Top) / docked.Height))
            .MaxBy(static side => float.Min(side.Exposed, 1f)))
            .Filter(static side => side.Exposed > 0f)
            .Map(side => (side.Edge, SKRect.Create(docked.Left - union.Left, docked.Top - union.Top, docked.Width, docked.Height)));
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
           from kept in IO.lift(() => ignore(_shown = Some<IDisposable>(opened)))
           select opened;

    private IO<Unit> Closed
        => IO.lift(() => {
            Option<IDisposable> prior = _shown;
            _shown = None;
            return prior.Iter(static held => held.Dispose());
        });

    // --- [RELEASE]

    protected override void Dispose(bool disposing)
        => when(!IsDisposed, when(disposing, Closed.Ensuring(IO.lift(Host.Hosted.Dispose))).As().Ensuring(IO.lift(() => base.Dispose(disposing)))).As().Run();
}
