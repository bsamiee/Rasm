using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.UI.Numeric;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.Display;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Theme;
using SuperLinq;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorRamp {
    private ColorRamp(Seq<ColorStop> stops, bool stepped) => (Stops, Stepped) = (toSeq(stops.OrderBy(static stop => stop.Position)), stepped);

    public Seq<ColorStop> Stops { get; }
    public bool Stepped { get; init; }

    public static ColorRamp Of(ColorStop first, params Seq<ColorStop> rest) => new(first.Cons(rest), stepped: false);

    public static Fin<ColorRamp> Of(ColorGradient gradient)
        => toSeq(gradient.GetColorStops()) switch {
            var stops => Fault.Unless(!stops.IsEmpty, RhinoReason.Missing, stops.Count).Map(_ => new ColorRamp(stops, stepped: false)),
        };

    public IO<Unit> Write(ColorGradient gradient) => IO.lift(() => gradient.SetColorStops(Stops));

    public System.Drawing.Color At(double position)
        => (Before: Stops.Filter(stop => stop.Position <= position).Last, After: Stops.Filter(stop => stop.Position > position).Head) switch {
            var near => (Stepped
                    ? Option<System.Drawing.Color>.None
                    : from before in near.Before
                      from after in near.After
                      select new Color4f(before.Color).BlendTo((float)((position - before.Position) / (after.Position - before.Position)), new Color4f(after.Color)).AsSystemColor())
                .IfNone(() => (near.Before | near.After).Map(static stop => stop.Color).IfNone(Stops[0].Color)),
        };

    public (ColorRamp Ramp, int Index) WithStop(int index, ColorStop stop) => Placed(Stops.Map((held, at) => at == index ? stop : held), (stop.Position, index));

    public (ColorRamp Ramp, int Index) Added(double position) => Placed(Stops.Add(new ColorStop(At(position), position)), (position, Stops.Count));

    public Option<ColorRamp> Removed(int index) => Stops.Count > 1 ? Some(new ColorRamp(Stops.Take(index) + Stops.Skip(index + 1), Stepped)) : None;

    private (ColorRamp Ramp, int Index) Placed(Seq<ColorStop> stops, (double Position, int Index) placed)
        => (new ColorRamp(stops, Stepped), stops.Map(static (held, at) => (held.Position, Index: at)).Filter(held => held.CompareTo(placed) < 0).Count);
}

public sealed record ColorSource(DisplayAndPrintColorSourceMode Source, System.Drawing.Color Color);

public sealed record ColorPair(ColorSource Display, ColorSource Print);

internal sealed record RampShown(ColorRamp Ramp) {

    // --- [STATE]

    public Option<(int Current, int Opening)> Picked { get; init; }

    public Option<(int At, int Opening, ColorStop Held)> Chosen(ColorRamp ramp)
        => from picked in Picked
           from held in ramp.Stops.At(picked.Current)
           select (picked.Current, picked.Opening, held);

    // --- [GEOMETRY]

    public static double Position(PointF at, float width) => double.Clamp(at.X / float.Max(width, 1f), 0d, 1d);

    public Option<int> Nearest(PointF at, SizeF size)
        => Ramp.Stops
            .Map((stop, index) => (Distance: double.Abs(stop.Position - Position(at, size.Width)) * size.Width, Index: index))
            .Filter(held => held.Distance <= Marker(size.Height) * 2f)
            .Min<Seq, (double Distance, int Index)>()
            .Map(static near => near.Index);

    private static float Marker(float height) => height / 4f;

    // --- [DRAWING]

    public void Paint(Graphics graphics, RectangleF bounds, ThemeZone zone) {
        float marker = Marker(bounds.Height);
        RectangleF band = new(0f, 0f, bounds.Width, float.Max(bounds.Height - (marker * 2f), 1f));
        Ramp.Stops.Zip(Ramp.Stops.Skip(1)).Iter(pair => {
            RectangleF segment = new((float)pair.First.Position * band.Width, 0f, (float)(pair.Second.Position - pair.First.Position) * band.Width, band.Height);
            using Brush brush = Ramp.Stepped ? new SolidBrush(pair.First.Color.ToEto()) : new LinearGradientBrush(pair.First.Color.ToEto(), pair.Second.Color.ToEto(), segment.TopLeft, segment.TopRight);
            graphics.FillRectangle(brush, segment);
        });
        graphics.FillRectangle(Ramp.Stops[0].Color.ToEto(), new RectangleF(0f, 0f, (float)Ramp.Stops[0].Position * band.Width, band.Height));
        Ramp.Stops.Last.Iter(last => graphics.FillRectangle(last.Color.ToEto(), new RectangleF((float)last.Position * band.Width, 0f, (float)(1d - last.Position) * band.Width, band.Height)));
        graphics.DrawRectangle(zone.Entry.Enabled.Border, band);
        Ramp.Stops.ForEach((stop, index) => {
            float x = (float)stop.Position * band.Width;
            PointF[] tip = [new(x, band.Bottom), new(x - marker, band.Bottom + (marker * 2f)), new(x + marker, band.Bottom + (marker * 2f))];
            graphics.FillPolygon(Picked.Map(static picked => picked.Current) == Some(index) ? zone.Highlight : zone.Text.Enabled, tip);
        });
    }
}

public sealed record SwatchesRow(Seq<Color4f> Colors, Func<Edit<Seq<Color4f>>, IO<Unit>> Edited) : IRow<SwatchesRow> {
    public RowShape Shape { get; init; } = RowShape.Block;

    static IO<RowCells> IRow<SwatchesRow>.Realize(IO<SwatchesRow> latest, LocalizeStringPair label, RowScope scope)
        => from picked in atomIO(Option<int>.None)
           from pickers in IO.lift(static () => Ref(HashMap<int, Owned<Func<Option<Color4f>, IO<Unit>>>>()))
           from owned in use(static () => EnvIO.New(token: CancellationToken.None))
           from strip in Containers.Frame(static () => new StackLayout { Orientation = Orientation.Horizontal, Spacing = RhinoLayout.Spacing(RhinoLayout.SpacingType.Table).Width })
           let selected = from row in latest from held in picked.ValueIO select held.Filter(at => at < row.Colors.Count)
           let removable = from row in latest from held in selected select held.Filter(_ => row.Colors.Count > 1).Map(index => (Row: row, Index: index))
           let shown =
               from row in latest
               from held in pickers.ValueIO
               from made in toSeq(Range(0, row.Colors.Count)).Filter(index => !held.ContainsKey(index))
                   .TraverseM(index => Products.Replace(pickers, index, Swatched(latest, picked, strip, index)).Scoped(owned)).As()
               from dropped in toSeq(held.Keys).Filter(index => index >= row.Colors.Count).TraverseM(index => Products.Clear(pickers, index).Scoped(owned)).As()
               from kept in pickers.ValueIO
               from colored in row.Colors.Map(static (color, index) => (Color: color, Index: index))
                   .TraverseM(entry => kept.Find(entry.Index).Traverse(swatch => swatch.Value(Some(entry.Color))).As()).As()
               select unit
           let add = new Command<Invoke>.Run(new CommandAppearance("color-add", "Add Color"), new Invoke.Effect(_ =>
               from row in latest
               from held in selected
               from next in IO.lift(Conversions.Required((held.Bind(index => row.Colors.At(index)) | row.Colors.Last).Map(row.Colors.Add)))
               from edited in row.Edited(new Edit<Seq<Color4f>>.Changed(Applies: true, next))
               from chosen in picked.SwapIO(_ => Some(next.Count - 1))
               select unit)) { Enabled = new RowRule(_ => latest.Map(static row => !row.Colors.IsEmpty)) }
           let remove = new Command<Invoke>.Run(new CommandAppearance("color-remove", "Remove Color"), new Invoke.Effect(_ =>
               from held in removable
               from removed in held.Traverse(cut =>
                   from edited in cut.Row.Edited(new Edit<Seq<Color4f>>.Changed(Applies: true, cut.Row.Colors.Take(cut.Index) + cut.Row.Colors.Skip(cut.Index + 1)))
                   from chosen in picked.SwapIO(_ => Some(int.Min(cut.Index, cut.Row.Colors.Count - 2)))
                   select unit).As()
               select unit)) { Enabled = new RowRule(_ => removable.Map(static cut => cut.IsSome)) }
           from pair in CommandControl.AddRemove(add, remove, scope)
           from body in Containers.Frame(() => new StackLayout(new StackLayoutItem(pair.Control, HorizontalAlignment.Left), new StackLayoutItem(strip, HorizontalAlignment.Stretch)) {
               HorizontalContentAlignment = HorizontalAlignment.Stretch,
           })
           select new RowCells(body, shown.Bind(_ => pair.Refresh)) {
               Menu = [[Values.Named(
                from row in latest from at in selected select at.Bind(index => row.Colors.At(index)),
                edit => from at in selected from sent in at.Traverse(index => Recolored(latest, index, edit)).As() select unit)]],
           };

    private static IO<Func<Option<Color4f>, IO<Unit>>> Swatched(IO<SwatchesRow> latest, Atom<Option<int>> picked, StackLayout strip, int index)
        => from picker in use(static () => new ColorPicker { AllowAlpha = true })
           from show in Values.Bound(picker, Values.Colored(picker), static _ => true, Some(Values.Closed(picker)), None, edit => Recolored(latest, index, edit))
           from focused in Subscriptions.On<EventArgs>(h => picker.GotFocus += h, h => picker.GotFocus -= h).Attach(_ => picked.SwapIO(_ => Some(index)).Map(unit))
           let item = new StackLayoutItem { Control = picker }
           from placed in IO.lift(() => strip.Items.Add(item)) >> Products.Released(() => strip.Items.Remove(item))
           select show;

    private static IO<Unit> Recolored(IO<SwatchesRow> latest, int index, Edit<Color4f> edit)
        => latest.Bind(row => row.Edited(edit.Mapped(color => row.Colors.Map((held, at) => at == index ? color : held))));
}

public sealed record GradientRow(ColorRamp Ramp, Func<Edit<ColorRamp>, IO<Unit>> Edited) : IRow<GradientRow> {
    public RowShape Shape { get; init; } = RowShape.Block;

    static IO<RowCells> IRow<GradientRow>.Realize(IO<GradientRow> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from strip in Surfaces.Of(new RampShown(first.Ramp), static (graphics, bounds, shown, zone) => shown.Paint(graphics, bounds, zone))
           from sized in IO.lift(() => { (strip.Height, strip.CanFocus) = ((int)MathF.Ceiling(SystemFonts.Label().LineHeight * 2f), true); })
           let stop = Stopped(latest, strip)
           from swatch in use(static () => new ColorPicker { AllowAlpha = true })
           from colored in Values.Bound(swatch, Values.Colored(swatch), static _ => true, Some(Values.Closed(swatch)), None, stop)
           from position in NumberFields.Scalar(new NumberRange(0d, 1d) { Step = Some(0.01d), Decimals = Some(2) }, edit => Positioned(latest, strip, edit))
           let shown =
               from row in latest
               from drawn in strip.Show(strip.State with { Ramp = row.Ramp })
               let chosen = strip.State.Chosen(row.Ramp)
               from enabled in IO.lift(() => { (swatch.Enabled, position.Control.Enabled) = (chosen.IsSome, chosen.IsSome); })
               from painted in colored(chosen.Map(static held => new Color4f(held.Held.Color)))
               from placed in position.Show(chosen.Map(static held => held.Held.Position))
               select unit
           from dragged in Surfaces.Dragged(strip, at => RampShown.Position(at, strip.Width), edit => Positioned(latest, strip, edit) >> shown)
           from pressed in Subscriptions.On<MouseEventArgs>(h => strip.MouseDown += h, h => strip.MouseDown -= h).Attach(args =>
               from row in latest
               let primary = args.Buttons is MouseButtons.Primary
               let near = primary || !strip.IsMouseCaptured
                   ? strip.State.Nearest(args.Location, strip.Size).Map(static index => (Current: index, Opening: index))
                   : strip.State.Picked
               let added = Conversions.Present(near.IsNone && primary, RampShown.Position(args.Location, strip.Width)).Map(row.Ramp.Added)
               from chosen in strip.Show(strip.State with { Picked = near | added.Map(static placed => (Current: placed.Index, Opening: placed.Index)) })
               from edited in added.Traverse(placed => row.Edited(new Edit<ColorRamp>.Changed(Applies: true, placed.Ramp))).As()
               from redrawn in shown
               select unit)
           from keyed in Subscriptions.Inline<KeyEventArgs>(h => strip.KeyDown += h, h => strip.KeyDown -= h).Attach(args =>
               when(args.Key is Keys.Delete or Keys.Backspace,
                   from row in latest
                   let removed = strip.State.Chosen(row.Ramp).Bind(held => row.Ramp.Removed(held.At))
                   from cleared in strip.Show(strip.State with { Picked = strip.State.Picked.Filter(_ => removed.IsNone) })
                   from edited in removed.Traverse(next => row.Edited(new Edit<ColorRamp>.Changed(Applies: true, next))).As()
                   from handled in IO.lift(() => { args.Handled = true; })
                   from redrawn in shown
                   select unit).As())
           from mode in CommandControl.Button(
               new Command<Invoke>.Choice(new CommandAppearance("gradient-mode", "Interpolation"), [
                   Moded(latest, "gradient-smooth", "Smooth", stepped: false),
                Moded(latest, "gradient-stepped", "Stepped", stepped: true),
               ]),
               IconSlot.Small, scope)
           from line in RowTable.Lined([new TableCell(swatch), new TableCell(position.Control, scaleWidth: true)])
           select new RowCells(mode.Control, shown.Bind(_ => mode.Refresh)) {
               Lines = [new RowLine(None, strip), new RowLine(Some("Stop"), line)],
               Menu = [[Values.Named(latest.Map(row => strip.State.Chosen(row.Ramp).Map(static held => new Color4f(held.Held.Color))), stop)]],
           };

    private static Command<Invoke>.Run Moded(IO<GradientRow> latest, string name, string caption, bool stepped)
        => new(new CommandAppearance(name, caption), new Invoke.Effect(_ => latest.Bind(row => row.Edited(new Edit<ColorRamp>.Changed(Applies: true, row.Ramp with { Stepped = stepped }))))) {
            Marked = new RowRule(_ => latest.Map(row => row.Ramp.Stepped == stepped)),
        };

    private static Func<Edit<Color4f>, IO<Unit>> Stopped(IO<GradientRow> latest, Surface<RampShown> strip)
        => edit => from row in latest
                   from edited in strip.State.Chosen(row.Ramp).Traverse(stop => row.Edited(edit.Mapped(color => row.Ramp.WithStop(stop.At, new ColorStop(color.AsSystemColor(), stop.Held.Position)).Ramp))).As()
                   select unit;

    private static IO<Unit> Positioned(IO<GradientRow> latest, Surface<RampShown> strip, Edit<double> edit)
        => from row in latest
           from moved in strip.State.Chosen(row.Ramp).Traverse(stop => edit.Switch(
               (Row: row, Strip: strip, Stop: stop),
               changed: static (held, changed) => held.Row.Ramp.WithStop(held.Stop.At, new ColorStop(held.Stop.Held.Color, changed.Value)) switch {
                   var placed => held.Row.Edited(new Edit<ColorRamp>.Changed(changed.Applies, placed.Ramp))
                       >> held.Strip.Show(held.Strip.State with { Picked = Some((Current: placed.Index, Opening: changed.Applies ? placed.Index : held.Stop.Opening)) }),
               },
               cancel: static (held, _) => held.Row.Edited(new Edit<ColorRamp>.Cancel())
                   >> held.Strip.Show(held.Strip.State with { Picked = Some((Current: held.Stop.Opening, held.Stop.Opening)) }))).As()
           select unit;
}
