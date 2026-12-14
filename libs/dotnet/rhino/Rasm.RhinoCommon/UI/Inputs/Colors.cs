using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.UI.Numeric;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Theme;
using SuperLinq;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorRamp {
    private ColorRamp(Seq<ColorStop> stops, bool stepped) => (Stops, Stepped) = (toSeq(stops.OrderBy(static stop => stop.Position)).Strict(), stepped);

    public Seq<ColorStop> Stops { get; }
    public bool Stepped { get; init; }

    public static ColorRamp Of(ColorStop first, params Seq<ColorStop> rest) => new(first.Cons(rest), stepped: false);

    public static Fin<ColorRamp> Of(ColorGradient gradient)
        => from stops in Pure(toSeq(gradient.GetColorStops())).ToFin()
           from present in Fault.Unless(!stops.IsEmpty, RhinoReason.Missing, stops.Count)
           select new ColorRamp(stops, stepped: false);

    public IO<Unit> Write(ColorGradient gradient) => IO.lift(() => gradient.SetColorStops(Stops));

    public System.Drawing.Color At(double position)
        => ~Stops.AsSpan().BinarySearch(new Following(position)) switch {
            0 => Stops[0].Color,
            var after when Stepped || after == Stops.Count => Stops[after - 1].Color,
            var after => new Color4f(Stops[after - 1].Color)
                .BlendTo((float)((position - Stops[after - 1].Position) / (Stops[after].Position - Stops[after - 1].Position)), new Color4f(Stops[after].Color)).AsSystemColor(),
        };

    public (ColorRamp Ramp, int Index) WithStop(int index, ColorStop stop) => Placed(Stops.Map((held, at) => at == index ? stop : held), (stop.Position, index));

    public (ColorRamp Ramp, int Index) Added(double position) => Placed(Stops.Add(new ColorStop(At(position), position)), (position, Stops.Count));

    public Option<ColorRamp> Removed(int index) => Stops.Count > 1 ? Some(new ColorRamp(toSeq(Stops.Where((_, at) => at != index)), Stepped)) : None;

    private (ColorRamp Ramp, int Index) Placed(Seq<ColorStop> stops, (double Position, int Index) placed)
        => (new ColorRamp(stops, Stepped), stops.Map(static (held, at) => (held.Position, Index: at)).Filter(held => held.CompareTo(placed) < 0).Count);

    private readonly record struct Following(double Position) : IComparable<ColorStop> {
        public int CompareTo(ColorStop other) => other.Position <= Position ? 1 : -1;
    }
}

public sealed record ColorSource(DisplayAndPrintColorSourceMode Source, System.Drawing.Color Color);

public sealed record ColorPair(ColorSource Display, ColorSource Print);

internal sealed record RampShown(Option<ColorRamp> Ramp) {

    // --- [STATE]

    public Option<(int Current, int Opening)> Picked { get; init; }

    public Option<(int At, ColorStop Stop)> Chosen
        => from picked in Picked
           from ramp in Ramp
           from held in ramp.Stops.At(picked.Current)
           select (picked.Current, held);

    // --- [GEOMETRY]

    public static double Position(PointF at, float width) => double.Clamp(at.X / float.Max(width, 1f), 0d, 1d);

    public Option<int> Nearest(PointF at, SizeF size)
        => Surfaces.Nearest(Ramp.Map(static ramp => ramp.Stops).IfNone([]), stop => (float)double.Abs(stop.Position - Position(at, size.Width)) * size.Width, Marker(size.Height) * 2f);

    private static float Marker(float height) => height / 4f;

    // --- [DRAWING]

    public void Paint(Graphics graphics, RectangleF bounds, ThemeZone zone) {
        float marker = Marker(bounds.Height);
        RectangleF band = new(0f, 0f, bounds.Width, float.Max(bounds.Height - marker * 2f, 1f));
        Ramp.Iter(ramp => {
            Seq<ColorStop> stops = new ColorStop(ramp.Stops[0].Color, 0d).Cons(ramp.Stops).Add(new ColorStop(ramp.Stops[^1].Color, 1d));
            stops.Zip(stops.Skip(1)).Filter(static pair => pair.Second.Position > pair.First.Position).Iter(pair => {
                RectangleF segment = new((float)pair.First.Position * band.Width, 0f, (float)(pair.Second.Position - pair.First.Position) * band.Width, band.Height);
                using Brush brush = ramp.Stepped ? new SolidBrush(pair.First.Color.ToEto()) : new LinearGradientBrush(pair.First.Color.ToEto(), pair.Second.Color.ToEto(), segment.TopLeft, segment.TopRight);
                graphics.FillRectangle(brush, segment);
            });
            ramp.Stops.ForEach((stop, index) => {
                float x = (float)stop.Position * band.Width;
                PointF[] tip = [new(x, band.Bottom), new(x - marker, band.Bottom + marker * 2f), new(x + marker, band.Bottom + marker * 2f)];
                graphics.FillPolygon(Picked.Map(static picked => picked.Current) == Some(index) ? zone.Highlight : zone.Text.Enabled, tip);
            });
        });
        graphics.DrawRectangle(zone.Entry.Enabled.Border, band);
    }
}

public sealed record SwatchesRow(RowValue<Seq<Color4f>> Value) : IRow<SwatchesRow> {
    public RowShape Shape { get; init; } = RowShape.Block;

    static IO<RowCells> IRow<SwatchesRow>.Realize(IO<SwatchesRow> latest, LocalizeStringPair label, RowScope scope)
        => from editor in RowEditor<Seq<Color4f>>.Open(latest.Map(static row => row.Value))
           from picked in atomIO(Option<int>.None)
           from pickers in IO.lift(static () => Ref(HashMap<int, Owned<Func<Option<Color4f>, IO<Unit>>>>()))
           from owned in use(static () => EnvIO.New(token: CancellationToken.None))
           from strip in Containers.Frame(static () => new StackLayout { Orientation = Orientation.Horizontal, Spacing = RhinoLayout.Spacing(RhinoLayout.SpacingType.Table).Width })
           let colors = editor.Shown.Map(static held => held.IfNone([]))
           let selected = from held in colors from at in picked.ValueIO select at.Filter(index => index < held.Count)
           let shown =
               from current in colors
               from held in pickers.ValueIO
               from made in toSeq(Range(0, current.Count)).Filter(index => !held.ContainsKey(index))
                   .MapM(index => Products.Replace(pickers, index, Swatched(editor, picked, strip, index)).Scoped(owned))
               from dropped in toSeq(held.Keys).Filter(index => index >= current.Count).MapM(index => Products.Clear(pickers, index).Scoped(owned))
               from kept in pickers.ValueIO
               from colored in current.Map(static (color, index) => (Color: color, Index: index))
                   .MapM(entry => kept.Find(entry.Index).Traverse(swatch => swatch.Value(Some(entry.Color))).As())
               select unit
           let add = new Command<Invoke>.Run(new CommandAppearance("color-add", "Add Color"), new Invoke.Effect(_ =>
               from at in selected
               from edited in Changed(editor, held => held.Add((at.Bind(index => held.At(index)) | held.Last).IfNone(Color4f.Black)))
               from next in colors
               from chosen in picked.SwapIO(_ => Some(next.Count - 1))
               select unit))
           let remove = new Command<Invoke>.Run(new CommandAppearance("color-remove", "Remove Color"), new Invoke.Effect(_ =>
               from held in selected
               from removed in held.Traverse(cut =>
                   from edited in Changed(editor, current => current.Count > 1 ? toSeq(current.Where((_, at) => at != cut)).Strict() : current)
                   from next in colors
                   from chosen in picked.SwapIO(_ => Some(int.Min(cut, next.Count - 1)))
                   select unit).As()
               select unit)) { Enabled = new RowRule(_ => from current in colors from held in selected select held.IsSome && current.Count > 1) }
           let named = Values.Named(
               from current in colors from at in selected select at.Bind(index => current.At(index)),
               edit => from at in selected from sent in at.Traverse(index => Recolored(editor, index, edit)).As() select unit)
           from commands in CommandHost.Open([[add, remove], [named]], scope)
           from pair in commands.AddRemove(IO.pure((add, remove)))
           from body in Containers.Stacked(RhinoLayout.SpacingType.Table, new StackLayoutItem(pair, HorizontalAlignment.Left), new StackLayoutItem(strip))
           let whole = shown >> commands.Refresh
           from following in editor.Following(whole)
           select new RowCells(body, whole >> following) { Menu = Some(commands) };

    private static IO<Func<Option<Color4f>, IO<Unit>>> Swatched(RowEditor<Seq<Color4f>> editor, Atom<Option<int>> picked, StackLayout strip, int index)
        => from picker in use(static () => new ColorPicker { AllowAlpha = true })
           from show in Values.Bound(picker, Values.Colored(picker), Values.Picking, Some(IHostPlatform.Current.Picked(picker)), edit => Recolored(editor, index, edit))
           from focused in Subscriptions.On<EventArgs>(h => picker.GotFocus += h, h => picker.GotFocus -= h).Attach(_ => picked.SwapIO(_ => Some(index)).Map(unit))
           let item = new StackLayoutItem { Control = picker }
           from placed in IO.lift(() => strip.Items.Add(item)) >> Products.Released(() => strip.Items.Remove(item))
           select show;

    private static IO<Unit> Changed(RowEditor<Seq<Color4f>> editor, Func<Seq<Color4f>, Seq<Color4f>> change)
        => editor.Changed(new Edit<Func<Option<Seq<Color4f>>, Fin<Option<Seq<Color4f>>>>>.Changed(Applies: true, held => Some(change(held.IfNone([])))));

    private static IO<Unit> Recolored(RowEditor<Seq<Color4f>> editor, int index, Edit<Color4f> edit)
        => editor.Changed(edit.Mapped(color => fun((Option<Seq<Color4f>> held) => (Fin<Option<Seq<Color4f>>>)held.Map(colors => colors.Map((prior, at) => at == index ? color : prior).Strict()))));
}

public sealed record GradientRow(RowValue<ColorRamp> Value) : IRow<GradientRow> {
    public RowShape Shape { get; init; } = RowShape.Block;

    static IO<RowCells> IRow<GradientRow>.Realize(IO<GradientRow> latest, LocalizeStringPair label, RowScope scope)
        => from editor in RowEditor<ColorRamp>.Open(latest.Map(static row => row.Value))
           from strip in Surfaces.Of(new RampShown(None), static (graphics, bounds, shown, zone) => shown.Paint(graphics, bounds, zone))
           from sized in IO.lift(() => { (strip.Height, strip.CanFocus) = ((int)MathF.Ceiling(SystemFonts.Label().LineHeight * 2f), true); })
           let stop = fun((Edit<Color4f> edit) => Restopped(editor, strip, edit.Mapped(color => fun((ColorStop held) => new ColorStop(color.AsSystemColor(), held.Position)))))
           let place = fun((Edit<double> edit) => Restopped(editor, strip, edit.Mapped(position => fun((ColorStop held) => new ColorStop(held.Color, position)))))
           from swatch in use(static () => new ColorPicker { AllowAlpha = true })
           from colored in Values.Bound(swatch, Values.Colored(swatch), Values.Picking, Some(IHostPlatform.Current.Picked(swatch)), stop)
           from position in NumberFields.Scalar(new NumberRange(0d, 1d) { Step = Some(0.01d), Decimals = Some(2) }, place)
           let shown =
               from ramp in editor.Shown
               from drawn in strip.Show(strip.State with { Ramp = ramp })
               let chosen = strip.State.Chosen.Map(static held => held.Stop)
               from enabled in IO.lift(() => { (swatch.Enabled, position.Control.Enabled) = (chosen.IsSome, chosen.IsSome); })
               from painted in colored(chosen.Map(static held => new Color4f(held.Color)))
               from placed in position.Show(chosen.Map(static held => held.Position))
               select unit
           let pick = fun((Option<int> at) => strip.Show(strip.State with { Picked = at.Map(static index => (Current: index, Opening: index)) }))
           let write = fun((Option<int> at, ColorRamp ramp) => pick(at) >> editor.Edited(new Edit<ColorRamp>.Changed(Applies: true, ramp)))
           from handled in Surfaces.Edited(strip, at => RampShown.Position(at, strip.Width), place, new SurfaceHandles(at => strip.State.Nearest(at, strip.Size), pick,
               at => editor.Shown.Bind(held => held.Map(ramp => ramp.Added(RampShown.Position(at, strip.Width))).Traverse(placed => write(Some(placed.Index), placed.Ramp)).As()).Map(static _ => unit),
               editor.Shown.Bind(held => (from ramp in held from chosen in strip.State.Chosen from next in ramp.Removed(chosen.At) select next).Traverse(next => write(None, next)).As()).Map(static _ => unit)),
               shown)
           from mode in CommandHost.Open([[CommandRows.Choices(new CommandAppearance("gradient-mode", "Interpolation"),
               held => new RowValue<bool>(editor.Shown.Map(static ramp => ramp.Map(static current => current.Stepped)), edit => edit.Applied.Traverse(stepped => Reshaped(editor, stepped)).As().Map(static _ => unit)),
               [false, true],
               static stepped => stepped ? new CommandAppearance("gradient-stepped", "Stepped") : new CommandAppearance("gradient-smooth", "Smooth"))]], scope)
           from strips in mode.Buttons(IconSlot.Small)
           from menu in CommandHost.Open([[Values.Named(IO.lift(() => strip.State.Chosen.Map(static held => new Color4f(held.Stop.Color))), stop)]], scope)
           from line in Containers.Grid(new TableRow(swatch, new TableCell(position.Control, scaleWidth: true)))
           let whole = shown >> mode.Refresh
           from following in editor.Following(whole)
           select new RowCells(strips, whole >> following) {
               Lines = [new RowLine(None, strip), new RowLine(Some("Stop"), line)],
               Menu = Some(menu),
           };

    private static IO<Unit> Reshaped(RowEditor<ColorRamp> editor, bool stepped)
        => editor.Changed(new Edit<Func<Option<ColorRamp>, Fin<Option<ColorRamp>>>>.Changed(Applies: true, held => held.Map(ramp => ramp with { Stepped = stepped })));

    private static IO<Unit> Restopped(RowEditor<ColorRamp> editor, Surface<RampShown> strip, Edit<Func<ColorStop, ColorStop>> edit)
        => strip.State.Picked.Traverse(picked =>
            from prior in editor.Shown
            let moved = from ramp in prior
                        from change in edit.Held
                        from stop in ramp.Stops.At(picked.Current)
                        select ramp.WithStop(picked.Current, change(stop))
            from edited in moved.Match(
                Some: next => editor.Edited(new Edit<ColorRamp>.Changed(edit.Applied.IsSome, next.Ramp)),
                None: () => editor.Edited(new Edit<ColorRamp>.Cancel()))
            let at = moved.Map(static next => next.Index).IfNone(picked.Opening)
            from marked in strip.Show(strip.State with { Picked = Some((Current: at, Opening: edit.Applied.IsSome || moved.IsNone ? at : picked.Opening)) })
            select unit).As().Map(static _ => unit);
}
