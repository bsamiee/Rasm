using Eto;
using Eto.Forms;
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
    public PaneHost Made(TimeProvider clock, Func<Key, Accessible, IO<Control>> native);
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record PaneHost {
    public sealed record AppKit(AppKitPaneHost Host) : PaneHost;

    public sealed record Raster(RasterPaneHost Host) : PaneHost;

    public IPaneHost Hosted => this switch { AppKit appKit => appKit.Host, Raster raster => raster.Host };

    internal static bool Holds(TouchShape shape, SKPoint at)
        => shape.Frame.Contains(at) && Seq(
                (Radius: shape.Corners.TopLeft, Center: new SKPoint(shape.Frame.Left + shape.Corners.TopLeft, shape.Frame.Top + shape.Corners.TopLeft), Beyond: new SKPoint(-1f, -1f)),
                (Radius: shape.Corners.TopRight, Center: new SKPoint(shape.Frame.Right - shape.Corners.TopRight, shape.Frame.Top + shape.Corners.TopRight), Beyond: new SKPoint(1f, -1f)),
                (Radius: shape.Corners.BottomRight, Center: new SKPoint(shape.Frame.Right - shape.Corners.BottomRight, shape.Frame.Bottom - shape.Corners.BottomRight), Beyond: new SKPoint(1f, 1f)),
                (Radius: shape.Corners.BottomLeft, Center: new SKPoint(shape.Frame.Left + shape.Corners.BottomLeft, shape.Frame.Bottom - shape.Corners.BottomLeft), Beyond: new SKPoint(-1f, 1f)))
            .ForAll(corner => (at.X - corner.Center.X) * corner.Beyond.X <= 0f || (at.Y - corner.Center.Y) * corner.Beyond.Y <= 0f || SKPoint.Distance(at, corner.Center) <= corner.Radius);

    internal static Option<(UnitPoint Edge, SKRect Frame)> Edged(SKRect union, SKRect docked)
        => Seq(
                (Touches: docked.Left >= union.Right, Edge: new UnitPoint(Fraction.MaxValue, Fraction.Half)),
                (Touches: docked.Right <= union.Left, Edge: new UnitPoint(Fraction.MinValue, Fraction.Half)),
                (Touches: docked.Top >= union.Bottom, Edge: new UnitPoint(Fraction.Half, Fraction.MaxValue)),
                (Touches: docked.Bottom <= union.Top, Edge: new UnitPoint(Fraction.Half, Fraction.MinValue)))
            .Find(static row => row.Touches)
            .Map(row => (row.Edge, SKRect.Create(docked.Left - union.Left, docked.Top - union.Top, docked.Width, docked.Height)));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class InterfaceControl : Panel {

    // --- [STATE]

    private readonly TimeProvider _clock;
    private Option<IDisposable> _shown;

    public InterfaceControl(TimeProvider clock) {
        _clock = clock;
        Host = Platform.Instance.Supports<IPaneHostHandler>()
            ? Platform.Instance.CreateShared<IPaneHostHandler>().Made(clock, (key, spoken) => Native(key, spoken))
            : new PaneHost.Raster(new RasterPaneHost(clock) { Native = (key, node) => Native(key, node.Map(static held => held.Spoken).IfNone(Accessible.Derived)) });
        Content = Host switch {
            PaneHost.Raster raster => raster.Host.Docked,
            PaneHost.AppKit appKit when OperatingSystem.IsMacOS() => appKit.Host.Docked,
            PaneHost.AppKit => null,
        };
    }

    public Func<Key, Accessible, IO<Control>> Native { get; init; } = static (_, _) => IO.pure<Control>(new Panel());

    public PaneHost Host { get; }

    // --- [SESSIONS]

    public IO<InterfaceSession<TState>> Show<TState>(Store<TState> store, StateSource<SessionLayout> layout, Interface<TState> declared) where TState : notnull
        => from closed in Closed
           from opened in InterfaceSession<TState>.Open(Host.Hosted, store, layout, declared, _clock)
           from kept in IO.lift(() => ignore(_shown = Some<IDisposable>(opened)))
           select opened;

    private IO<Unit> Closed
        => IO.lift(() => {
            _shown.Iter(static held => held.Dispose());
            _shown = None;
        });

    // --- [RELEASE]

    protected override void Dispose(bool disposing)
        => when(!IsDisposed, when(disposing, Closed.Bind(_ => IO.lift(Host.Hosted.Dispose))).As().Bind(_ => IO.lift(() => base.Dispose(disposing)))).As().Run();
}
