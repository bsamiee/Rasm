using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.UI.Numeric;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino.Resources;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Theme;
using SuperLinq;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CurveChannel(string Name, string Caption, RowValue<Seq<Vector2>> Points, Func<Seq<Vector2>, Func<float, float>> Fit, NumberRange Across, NumberRange Along) {
    public static readonly Lens<Vector2, float> X = Lens<Vector2, float>.New(static point => point.X, static x => point => point with { X = x });
    public static readonly Lens<Vector2, float> Y = Lens<Vector2, float>.New(static point => point.Y, static y => point => point with { Y = y });

    public Option<IO<Seq<float>>> Underlay { get; init; }
    public Option<Seq<Vector2>> Rest { get; init; }

    public Vector2 Clamped(Vector2 point) => new((float)Across.Clamped(point.X), (float)Along.Clamped(point.Y));

    public Seq<Vector2> Moved(Seq<Vector2> points, int index, Vector2 entered)
        => points.Map((point, at) => at == index
            ? new Vector2(
                Between(at is 0 ? (float)Across.Low : float.BitIncrement(points[at - 1].X), at == points.Count - 1 ? (float)Across.High : float.BitDecrement(points[at + 1].X), entered.X).IfNone(point.X),
                (float)Along.Clamped(entered.Y))
            : point).Strict();

    public Seq<Vector2> Inserted(Seq<Vector2> points, Seq<float> inputs)
        => toSeq((points + Fitted(Fit(points), inputs)).DistinctBy(static point => point.X).OrderBy(static point => point.X)).Strict();

    public Option<Seq<Vector2>> Removed(Seq<Vector2> points, int index) => points.Count > 2 && index >= 0 && index < points.Count
        ? Some(toSeq(points.Where((_, at) => at != index)).Strict())
        : None;

    private Seq<Vector2> Fitted(Func<float, float> fit, Seq<float> inputs)
        => inputs.Map(input => (float)Across.Clamped(input)).Map(x => new Vector2(x, (float)Along.Clamped(fit(x))));

    private static Option<float> Between(float low, float high, float x) => low <= high ? Some(float.Clamp(x, low, high)) : None;
}

internal sealed record CurvePlot(CurveChannel Channel) {

    // --- [STATE]

    public Seq<Vector2> Points { get; init; }
    public Option<Func<float, float>> Fit { get; init; }
    public Seq<Func<float, float>> References { get; init; }
    public Option<int> Picked { get; init; }

    public Option<Seq<float>> Underlay { get; init; }

    public Option<Vector2> PickedPoint => Picked.Bind(index => Points.At(index));

    public static float Handle { get; } = SystemFonts.Label().LineHeight / 4f;

    // --- [GEOMETRY]

    public Vector2 Plotted(PointF at, SizeF size)
        => new((float)Channel.Across.Scale.Value(Channel.Across, at.X / float.Max(size.Width - 1f, 1f)),
            (float)Channel.Along.Scale.Value(Channel.Along, 1f - at.Y / float.Max(size.Height - 1f, 1f)));

    public PointF Placed(Vector2 point, SizeF size)
        => new((float)Channel.Across.Scale.Fraction(Channel.Across, point.X) * (size.Width - 1f),
            (1f - (float)Channel.Along.Scale.Fraction(Channel.Along, point.Y)) * (size.Height - 1f));

    public Option<int> Nearest(PointF at, SizeF size)
        => Surfaces.Nearest(Points, point => PointF.Distance(Placed(point, size), at), Handle * 2f);

    // --- [DRAWING]

    public void Paint(Graphics graphics, RectangleF bounds, ThemeZone zone) {
        RectangleF frame = new(0f, 0f, bounds.Width - 1f, bounds.Height - 1f);
        graphics.FillRectangle(zone.Entry.Enabled.Background, frame);
        Underlay.Iter(bins => {
            using SolidBrush brush = new(new Color(zone.Text.Secondary, 0.35f));
            SizeF unit = new(frame.Width / bins.Count, frame.Height / bins.Fold(float.Epsilon, float.Max));
            graphics.FillRectangles(brush, bins.Map((bin, index) => new RectangleF(index * unit.Width, frame.Bottom - bin * unit.Height, unit.Width, bin * unit.Height)));
        });
        graphics.DrawRectangle(zone.Entry.Enabled.Border, frame);
        References.Iter(reference => Traced(graphics, reference, zone.Text.Disabled, bounds.Size));
        Fit.Iter(fit => Traced(graphics, fit, zone.Text.Enabled, bounds.Size));
        Points.ForEach((point, index) => {
            PointF at = Placed(point, bounds.Size);
            RectangleF handle = new(at.X - Handle, at.Y - Handle, Handle * 2f, Handle * 2f);
            graphics.FillEllipse(Picked == Some(index) ? zone.Highlight : zone.Entry.Enabled.Background, handle);
            graphics.DrawEllipse(zone.Text.Enabled, handle);
        });
    }

    private void Traced(Graphics graphics, Func<float, float> fit, Color color, SizeF size) {
        int samples = int.Max((int)MathF.Ceiling(size.Width), 2);
        using Pen pen = new(color);
        graphics.DrawLines(pen, Enumerable.Range(0, samples + 1)
            .Select(step => (float)Channel.Across.Scale.Value(Channel.Across, (double)step / samples))
            .Select(x => Placed(Channel.Clamped(new Vector2(x, fit(x))), size)));
    }
}

public sealed record CurveRow(IterableNE<CurveChannel> Channels) : IRow<CurveRow> {

    // --- [STATE]

    public IterableNE<CurveChannel> Channels { get; } = Conversions.Unique(toSeq(Channels), static channel => channel.Name, StringComparer.Ordinal).Map(_ => Channels).ThrowIfFail();

    public Option<Func<CurveChannel, IO<Seq<float>>>> Pick { get; init; }

    public RowShape Shape { get; init; } = RowShape.Block;

    public CurveChannel Channel(string name) => toSeq(Channels).Find(channel => string.Equals(channel.Name, name, StringComparison.Ordinal)).IfNone(Channels.Head);

    // --- [REALIZATION]

    static IO<RowCells> IRow<CurveRow>.Realize(IO<CurveRow> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from view in Surfaces.Of(new CurvePlot(first.Channels.Head), static (graphics, bounds, plot, zone) => plot.Paint(graphics, bounds, zone))
           from sized in IO.lift(() => { (view.Height, view.CanFocus) = (RhinoLayout.FixedWidth(RhinoLayout.WidthControlType.Numeric) * 2, true); })
           let active = latest.Map(row => row.Channel(view.State.Channel.Name))
           from editor in RowEditor<Seq<Vector2>>.Open(active.Map(static channel => channel.Points))
           from across in Axis(view, editor, active, CurveChannel.X, static channel => channel.Across)
           from along in Axis(view, editor, active, CurveChannel.Y, static channel => channel.Along)
           let drawn =
               from row in latest
               let channel = row.Channel(view.State.Channel.Name)
               from held in editor.Shown
               from references in toSeq(row.Channels).Filter(other => !ReferenceEquals(other, channel) && other.Across == channel.Across && other.Along == channel.Along)
                   .MapM(static other => other.Points.Shown.Map(points => points.Map(other.Fit)))
               let points = held.IfNone([])
               from plotted in view.Show(view.State with {
                   Channel = channel,
                   Points = points,
                   Fit = held.Map(channel.Fit),
                   References = references.Somes(),
                   Picked = view.State.Picked.Filter(at => at < points.Count),
               })
               from tipped in IO.lift(() => { view.ToolTip = $"{label.Local}: {LocalText.Of(channel.Caption).Local}"; })
               from inputs in across.Show
               from outputs in along.Show
               select unit
           from following in editor.Following(drawn)
           let shown = drawn >> following
           from handled in Surfaces.Edited(view, at => view.State.Plotted(at, view.Size), edit => Moved(editor, active, view, edit.Mapped(static point => fun((Vector2 _) => point))), new SurfaceHandles(
               at => view.State.Nearest(at, view.Size),
               at => view.Show(view.State with { Picked = at }),
               at => Inserted(editor, active, view, [view.State.Plotted(at, view.Size).X]),
               Removed(editor, active, view)), shown)
           from chooser in CommandHost.Open(latest.Map(row => Seq(Seq<Command<Invoke>>(CommandRows.Choices(
               new CommandAppearance("curve-channels", label.English),
               _ => new RowValue<CurveChannel>(active.Map(Some), edit => edit.Applied.Traverse(channel => Switched(view, channel).Bind(_ => shown)).As().Map(static _ => unit)),
               toSeq(row.Channels),
               static channel => new CommandAppearance(channel.Name, channel.Caption))))), scope)
           from strip in chooser.Buttons(IconSlot.Small)
           from picker in first.Pick.Traverse(_ => CommandHost.Open([[
               new Command<Invoke>.Run(
                   new CommandAppearance("curve-pick", "Pick Point") { Icon = Some(new IconResource(Assets.Rhino.Assembly, ResourceIds.SVGEditorEyeDropperSvg)) },
                   new Invoke.Effect(_ =>
                       from row in latest
                       from channel in active
                       from inputs in row.Pick.Traverse(read => read(channel)).As()
                       from inserted in Inserted(editor, active, view, inputs.IfNone([]))
                       from redrawn in shown
                       select unit)),
           ]], scope)).As()
           from eyedropper in picker.Traverse(static held => held.Buttons(IconSlot.Small)).As()
           from menu in CommandHost.Open([Commands(editor, active, view, shown)], scope)
           from body in Containers.Stacked(RhinoLayout.SpacingType.Table, new StackLayoutItem(strip, HorizontalAlignment.Left), new StackLayoutItem(view))
           let chosen = latest.Bind(row => IO.lift(() => { strip.Visible = toSeq(row.Channels).Count > 1; }))
           select new RowCells(body, shown >> chosen >> chooser.Refresh >> picker.Traverse(static held => held.Refresh).As().Map(static _ => unit)) {
               Pick = eyedropper,
               Lines = [new RowLine(Some("Input"), across.Control), new RowLine(Some("Output"), along.Control)],
               Menu = Some(menu),
           };

    private static IO<(Control Control, IO<Unit> Show)> Axis(
        Surface<CurvePlot> view, RowEditor<Seq<Vector2>> editor, IO<CurveChannel> active, Lens<Vector2, float> axis, Func<CurveChannel, NumberRange> range)
        => from first in active
           from field in NumberFields.Scalar(range(first), edit => Moved(editor, active, view, edit.Mapped(value => fun((Vector2 point) => axis.Set((float)value, point)))))
           select ((Control)field.Control,
               from ranged in field.Control.Ranged(range(view.State.Channel))
               from enabled in IO.lift(() => { field.Control.Enabled = view.State.PickedPoint.IsSome; })
               from written in field.Show(view.State.PickedPoint.Map(point => (double)axis.Get(point)))
               select unit);

    private static IO<Unit> Switched(Surface<CurvePlot> view, CurveChannel channel)
        => from underlay in view.State.Underlay.IsSome ? channel.Underlay.Traverse(static read => read).As() : IO.pure(Option<Seq<float>>.None)
           from changed in view.Show(new CurvePlot(channel) { Underlay = underlay })
           select unit;

    private static Seq<Command<Invoke>> Commands(RowEditor<Seq<Vector2>> editor, IO<CurveChannel> active, Surface<CurvePlot> view, IO<Unit> shown) => [
        new Command<Invoke>.Run(new CommandAppearance("curve-reset", "Reset Curve"),
            new Invoke.Effect(_ =>
                from channel in active
                from reset in channel.Rest.Traverse(rest => editor.Edited(new Edit<Seq<Vector2>>.Changed(Applies: true, rest))).As()
                from cleared in view.Show(view.State with { Picked = None })
                from redrawn in shown
                select unit)) {
            Enabled = new RowRule(_ => from channel in active from points in editor.Shown select channel.Rest.Exists(rest => points != Some(rest))),
        },
        new Command<Invoke>.Run(new CommandAppearance("curve-underlay", "Underlay"),
            new Invoke.Effect(_ =>
                from channel in active
                from underlay in view.State.Underlay.IsSome ? IO.pure(Option<Seq<float>>.None) : channel.Underlay.Traverse(static read => read).As()
                from changed in view.Show(view.State with { Underlay = underlay })
                from redrawn in shown
                select unit)) {
            Enabled = new RowRule(_ => active.Map(static channel => channel.Underlay.IsSome)),
            Marked = new RowRule(_ => IO.lift(() => view.State.Underlay.IsSome)),
        },
    ];

    // --- [POINTS]

    private static IO<Unit> Inserted(RowEditor<Seq<Vector2>> editor, IO<CurveChannel> active, Surface<CurvePlot> view, Seq<float> inputs)
        => from channel in active
           from edited in unless(inputs.IsEmpty, editor.Changed(new Edit<Func<Option<Seq<Vector2>>, Fin<Option<Seq<Vector2>>>>>.Changed(
               Applies: true, held => held.Map(points => channel.Inserted(points, inputs)).Filter(next => next != held.IfNone([]))))).As()
           from points in editor.Shown
           from chosen in view.Show(view.State with {
               Picked = (from input in inputs.Last
                         from held in points
                         from near in Conversions.Present(held.Exists(point => point.X == (float)channel.Across.Clamped(input)), held.Filter(point => point.X < (float)channel.Across.Clamped(input)).Count)
                         select near) | view.State.Picked,
           })
           select unit;

    private static IO<Unit> Removed(RowEditor<Seq<Vector2>> editor, IO<CurveChannel> active, Surface<CurvePlot> view)
        => from channel in active
           from removed in view.State.Picked.Traverse(index => editor.Changed(new Edit<Func<Option<Seq<Vector2>>, Fin<Option<Seq<Vector2>>>>>.Changed(
               Applies: true, held => held.Bind(points => channel.Removed(points, index))))).As()
           from cleared in unless(view.State.Points.Count <= 2, view.Show(view.State with { Picked = None })).As()
           select unit;

    private static IO<Unit> Moved(RowEditor<Seq<Vector2>> editor, IO<CurveChannel> active, Surface<CurvePlot> view, Edit<Func<Vector2, Vector2>> edit)
        => from channel in active
           from moved in view.State.Picked.Traverse(index => editor.Changed(edit.Mapped(change => fun((Option<Seq<Vector2>> held) =>
               (Fin<Option<Seq<Vector2>>>)held.Filter(points => index < points.Count).Map(points => channel.Moved(points, index, change(points[index]))))))).As()
           select unit;
}
