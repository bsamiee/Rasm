using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.UI;
using Rhino.UI.Theme;

namespace Rasm.RhinoCommon.UI;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
internal abstract partial record Drag {
    internal sealed record Pressed(PointF From) : Drag;

    internal sealed record Moved : Drag;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Surface<TState> : Drawable where TState : notnull {
    private readonly Atom<TState> _state;
    private readonly Action<Graphics, RectangleF, TState, ThemeZone> _paint;

    public Surface(TState initial, Action<Graphics, RectangleF, TState, ThemeZone> paint) => (_state, _paint) = (Atom(initial), paint);

    public TState State => _state.Value;

    public IO<Unit> Show(TState next) => _state.SwapIO(_ => next).Bind(_ => IO.lift(() => Invalidate()));

    internal bool Stepped(NodaTime.Duration now, Func<NodaTime.Duration, TState, Option<TState>> step)
        => step(now, _state.Value).Match(
            Some: next => {
                _state.Swap(_ => next);
                Invalidate();
                return true;
            },
            None: static () => false);

    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        _paint(e.Graphics, new RectangleF(PointF.Empty, Size), _state.Value, ThemeSettings.Content);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Surfaces {

    // --- [SURFACES]

    public static IO<Surface<TState>> Of<TState>(TState initial, Action<Graphics, RectangleF, TState, ThemeZone> paint) where TState : notnull
        => from surface in use(() => new Surface<TState>(initial, paint))
           from themed in HostTheme.Applied(surface, IO.lift(surface.Invalidate))
           select surface;

    // --- [DRAGS]

    public static IO<Unit> Dragged<T>(Control surface, Func<PointF, T> at, Func<Edit<T>, IO<Unit>> edited) where T : notnull
        => from drag in IO.lift(static () => Ref(Option<Drag>.None))
           from loaded in ViewOps.Loaded(surface, Products.Released(() => {
               if (surface.IsMouseCaptured)
                   surface.ReleaseMouseCapture();
           }))
           from pressed in Subscriptions.On<MouseEventArgs>(h => surface.MouseDown += h, h => surface.MouseDown -= h).Attach(args =>
               from focused in IO.lift(surface.Focus)
               from captured in IO.lift(() => args.Buttons is MouseButtons.Primary && surface.CaptureMouse())
               from begun in drag.Exchange(held => captured ? Some<Drag>(new Drag.Pressed(args.Location)) : held)
               select unit)
           from moved in Subscriptions.On<MouseEventArgs>(h => surface.MouseMove += h, h => surface.MouseMove -= h).Attach(args =>
               from live in IO.lift(() => surface.IsMouseCaptured)
               from next in atomicIO(() => drag.Swap(held => held.Filter(_ => live).Map(current => current is Drag.Pressed { From: var origin } && origin == args.Location ? current : new Drag.Moved())))
               from previewed in when(next.Exists(static current => current is Drag.Moved), edited(new Edit<T>.Changed(Applies: false, at(args.Location)))).As()
               select unit)
           from released in Subscriptions.On<MouseEventArgs>(h => surface.MouseUp += h, h => surface.MouseUp -= h).Attach(args =>
               from live in IO.lift(() => surface.IsMouseCaptured)
               from prior in drag.Exchange(static _ => None)
               from freed in when(live, IO.lift(surface.ReleaseMouseCapture)).As()
               from sent in when(live && prior.Exists(static held => held is Drag.Moved),
                   IO.lift<Edit<T>>(() => Mouse.IsAnyButtonPressed(MouseButtons.Primary) ? new Edit<T>.Cancel() : new Edit<T>.Changed(Applies: true, at(args.Location))).Bind(edited)).As()
               select unit)
           select unit;

    // --- [FRAMES]

    public static IO<IO<Unit>> Animated<TState>(Surface<TState> surface, Func<NodaTime.Duration, TState, Option<TState>> step) where TState : notnull
        => from running in IO.lift(static () => Ref(Option<Func<bool, IO<Unit>>>.None))
           from linked in ViewOps.Loaded(surface,
               from link in IHostPlatform.Current.FrameLink(surface, now => surface.Stepped(now, step))
               from held in Products.Changed(() => running.Value, next => atomic(() => running.Value = next), Some(link))
               select unit)
           select running.ValueIO.Bind(static held => held.Match(Some: static run => run(true), None: static () => IO.pure(unit)));
}
