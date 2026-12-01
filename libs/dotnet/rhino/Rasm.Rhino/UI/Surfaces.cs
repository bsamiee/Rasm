using Eto.Drawing;
using Eto.Forms;
using Rasm.Rhino.UI.Rows;
using Rasm.Rhino.UI.Styling;
using Rhino.UI;
using Rhino.UI.Theme;

namespace Rasm.Rhino.UI;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Surface<TState> : Drawable where TState : notnull {
    private readonly Atom<TState> state;
    private readonly Action<Graphics, RectangleF, TState, ThemeZone> paint;

    public Surface(TState initial, Action<Graphics, RectangleF, TState, ThemeZone> paint) => (state, this.paint) = (Atom(initial), paint);

    public TState State => state.Value;

    public IO<Unit> Show(TState next) => state.SwapIO(_ => next).Bind(_ => IO.lift(() => Invalidate()));

    internal bool Stepped(Duration now, Func<Duration, TState, Option<TState>> step) =>
        step(now, state.Value).Match(
            Some: next => {
                state.Swap(_ => next);
                Invalidate();
                return true;
            },
            None: static () => false);

    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        paint(e.Graphics, new RectangleF(PointF.Empty, Size), state.Value, ThemeSettings.Content);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Surfaces {

    // --- [SURFACES]

    public static IO<Surface<TState>> Of<TState>(TState initial, Action<Graphics, RectangleF, TState, ThemeZone> paint) where TState : notnull =>
        from surface in use(() => new Surface<TState>(initial, paint))
        from captured in ViewOps.Loaded(surface, Products.Released(() => { if (surface.IsMouseCaptured) surface.ReleaseMouseCapture(); }))
        from themed in HostTheme.Applied(surface, IO.lift(surface.Invalidate))
        select surface;

    // --- [DRAGS]

    public static IO<Unit> Dragged<TState, T>(Surface<TState> surface, Func<PointF, T> at, Func<Edit<T>, IO<Unit>> edited) where TState : notnull where T : notnull =>
        from pressed in Subscriptions.On<MouseEventArgs>(h => surface.MouseDown += h, h => surface.MouseDown -= h).Attach(args => IO.lift(() => {
            surface.Focus();
            if (args.Buttons is MouseButtons.Primary) surface.CaptureMouse();
        }))
        from moved in Subscriptions.On<MouseEventArgs>(h => surface.MouseMove += h, h => surface.MouseMove -= h).Attach(args =>
            IO.lift(() => surface.IsMouseCaptured && Mouse.IsAnyButtonPressed(MouseButtons.Primary))
                .Bind(held => when(held, edited(new Edit<T>.Changed(Applies: false, at(args.Location)))).As()))
        from released in Subscriptions.On<MouseEventArgs>(h => surface.MouseUp += h, h => surface.MouseUp -= h).Attach(args =>
            IO.lift(() => surface.IsMouseCaptured).Bind(held => when(held,
                IO.lift(surface.ReleaseMouseCapture)
                >> IO.lift<Edit<T>>(() => Mouse.IsAnyButtonPressed(MouseButtons.Primary) ? new Edit<T>.Cancel() : new Edit<T>.Changed(Applies: true, at(args.Location)))
                    .Bind(edited)).As()))
        select unit;

    // --- [FRAMES]

    public static IO<IO<Unit>> Animated<TState>(Surface<TState> surface, Func<Duration, TState, Option<TState>> step) where TState : notnull =>
        from running in IO.lift(static () => Ref(Option<Func<bool, IO<Unit>>>.None))
        from linked in ViewOps.Loaded(surface,
            from link in IHostPlatform.Current.FrameLink(surface, now => surface.Stepped(now, step))
            from held in Products.Changed(() => running.Value, next => atomic(() => running.Value = next), Some(link))
            select unit)
        select running.ValueIO.Bind(static held => held.Match(Some: static run => run(true), None: static () => IO.pure(unit)));
}
