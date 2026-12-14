using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.UI;
using Rhino.UI.Theme;

namespace Rasm.RhinoCommon.UI;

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

internal sealed record SurfaceHandles(Func<PointF, Option<int>> Nearest, Func<Option<int>, IO<Unit>> Pick, Func<PointF, IO<Unit>> Add, IO<Unit> Remove);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Surfaces {

    // --- [SURFACES]

    public static IO<Surface<TState>> Of<TState>(TState initial, Action<Graphics, RectangleF, TState, ThemeZone> paint) where TState : notnull
        => from surface in use(() => new Surface<TState>(initial, paint))
           from themed in HostTheme.Applied(surface, IO.lift(surface.Invalidate))
           select surface;

    // --- [DRAGS]

    public static IO<Unit> Dragged<T>(Control surface, Func<PointF, T> at, Func<Edit<T>, IO<Unit>> edited) where T : notnull
        => Dragged(surface, at, edited, static _ => unitIO);

    private static IO<Unit> Dragged<T>(Control surface, Func<PointF, T> at, Func<Edit<T>, IO<Unit>> edited, Func<MouseEventArgs, IO<Unit>> pressed) where T : notnull
        => from drag in atomIO(Option<(PointF From, bool Moved)>.None)
           let captured = IO.lift(() => surface.IsMouseCaptured)
           let freed = IO.lift(surface.ReleaseMouseCapture)
           from loaded in ViewOps.Loaded(surface, Products.Released(when(captured, freed).As()))
           from down in Subscriptions.On<MouseEventArgs>(h => surface.MouseDown += h, h => surface.MouseDown -= h).Attach(args =>
               from focused in IO.lift(surface.Focus)
               from begun in when(IO.lift(() => args.Buttons is MouseButtons.Primary && surface.CaptureMouse()), IO.lift(() => ignore(drag.Swap(_ => Some((args.Location, Moved: false)))))).As()
               from hit in pressed(args)
               select unit)
           from moved in ViewOps.Admitted<MouseEventArgs>(h => surface.MouseMove += h, h => surface.MouseMove -= h,
                   args => surface.IsMouseCaptured && drag.Value.Exists(held => held.Moved || held.From != args.Location))
               .Attach(args =>
                   from marked in IO.lift(() => drag.Swap(static held => held.Map(static current => current with { Moved = true })))
                   from previewed in edited(new Edit<T>.Changed(Applies: false, at(args.Location)))
                   select unit)
           from released in Subscriptions.On<MouseEventArgs>(h => surface.MouseUp += h, h => surface.MouseUp -= h).Attach(args =>
               from live in captured
               from prior in drag.ValueIO
               from cleared in IO.lift(() => drag.Swap(static _ => None))
               from loosed in when(live, freed).As()
               from sent in when(live && prior.Exists(static held => held.Moved),
                   IO.lift<Edit<T>>(() => Mouse.IsAnyButtonPressed(MouseButtons.Primary) ? new Edit<T>.Cancel() : new Edit<T>.Changed(Applies: true, at(args.Location))).Bind(edited)).As()
               select unit)
           select unit;

    // --- [HANDLES]

    internal static Option<int> Nearest<T>(Seq<T> handles, Func<T, float> distance, float reach)
        => handles.Map((handle, index) => (Distance: distance(handle), Index: index))
            .Filter(held => held.Distance <= reach)
            .Min<Seq, (float Distance, int Index)>()
            .Map(static near => near.Index);

    internal static IO<Unit> Edited<T>(Control surface, Func<PointF, T> at, Func<Edit<T>, IO<Unit>> edited, SurfaceHandles handles, IO<Unit> shown) where T : notnull
        => from dragged in Dragged(surface, at, edit => edited(edit) >> shown, args =>
               from near in IO.lift(() => handles.Nearest(args.Location))
               let primary = args.Buttons is MouseButtons.Primary
               from picked in when(IO.lift(() => primary || !surface.IsMouseCaptured), handles.Pick(near)).As()
               from added in when(primary && near.IsNone, handles.Add(args.Location)).As()
               from redrawn in shown
               select unit)
           from keyed in Subscriptions.On<KeyEventArgs>(h => surface.KeyDown += h, h => surface.KeyDown -= h).Within(args =>
               when(args.Key is Keys.Delete or Keys.Backspace, handles.Remove >> IO.lift(() => { args.Handled = true; }) >> shown).As())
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
