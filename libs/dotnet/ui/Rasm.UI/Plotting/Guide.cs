using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Guide(PhysicalAxis Along) {
    public Fraction Edge { get; init; } = Fraction.MinValue;
    public Option<Axis> Axis { get; init; }
    public Option<string> Title { get; init; }
    public Option<Func<float, string>> Format { get; init; }
    public Option<Seq<(float Value, bool Major)>> Ticks { get; init; }
    public bool Grid { get; init; } = true;
    public float Angle { get; init; }

    internal Seq<Vector2> Anchors(PlotPlane plane, Seq<float> values) {
        float crossShare = plane is PlotPlane.Polar && Along == PhysicalAxis.Horizontal && Edge == Fraction.MinValue ? 1f : (float)Edge;
        Vector2 edge = Along.Cross.With(Vector2.Zero, plane.Value(Along.Cross, crossShare));
        return values.Map(value => Along.With(edge, Axis.Match(
            Some: secondary => plane.Value(Along, secondary.Fraction(value)),
            None: () => value)));
    }
}

internal sealed record Gutter(Vector2 Start, Vector2 End) {

    // --- [GUTTERS]

    private static readonly View s_container = new View.Layers();

    private static Gutter Outside(SKRect data, SKRect reach)
        => new(Vector2.Max(Vector2.Zero, (Vector2)data.Location - (Vector2)reach.Location),
            Vector2.Max(Vector2.Zero, new Vector2(reach.Right - data.Right, reach.Bottom - data.Bottom)));

    private Gutter Max(Gutter other) => new(Vector2.Max(Start, other.Start), Vector2.Max(End, other.End));

    private Gutter Along(PhysicalAxis axis) => new(axis.With(Vector2.Zero, axis.Of(Start)), axis.With(Vector2.Zero, axis.Of(End)));

    private SKRect Inside(SKRect box) => SKRect.Create(box.Left + Start.X, box.Top + Start.Y, float.Max(0f, box.Width - Start.X - End.X), float.Max(0f, box.Height - Start.Y - End.Y));

    // --- [PLOTS]

    private sealed record Marked(Guide Guide, Option<float> Spacing, Seq<(float Value, bool Major)> Ticks, Seq<(float Value, LayoutNode Layout)> Labels, Option<LayoutNode> Title) {
        internal Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> Placements(PlotFrame frame, float gap) {
            SKRect data = frame.Box;
            if (frame.Plane is PlotPlane.Polar && Guide.Along == PhysicalAxis.Horizontal) {
                SKPoint center = frame.Projected(Vector2.Zero);
                Seq<SKPoint> rims = frame.Points(Guide.Anchors(frame.Plane, Labels.Map(static label => label.Value)));
                Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> radial = Labels.Zip(rims, (label, rim) => {
                    SKSize turned = Turned(label.Layout);
                    Vector2 at = PolarAt(center, rim, turned, gap);
                    return (label.Layout, Frame: Centered(at, label.Layout.Intrinsic), Reach: Centered(at, turned));
                }).Strict();
                float titleY = data.Top - gap - Title.Map(title => Turned(title).Height / 2f).IfNone(0f);
                return radial + Title.Map(title => (title, Frame: Centered(new Vector2(data.MidX, titleY), title.Intrinsic), Reach: Centered(new Vector2(data.MidX, titleY), Turned(title)))).ToSeq();
            }

            PhysicalAxis cross = Guide.Along.Cross;
            float outward = frame.Sign(cross) * MathF.CopySign(1f, (float)Guide.Edge - (float)Fraction.Half);
            float edge = outward switch { < 0f => cross.Of(data.Location), _ => cross.End(data) };
            Seq<(LayoutNode Layout, SKSize Turned, float Along, float Clear)> labels = Labels.Zip(frame.Points(Guide.Anchors(frame.Plane,
                Labels.Map(static label => label.Value))), (label, at) => (label.Layout, Turned(label.Layout), Guide.Along.Of(at), gap)).Strict();
            float clear = gap + labels.Map(label => cross.Of(label.Turned)).Max(0f) + gap;
            return (labels + Title.Map(title => (Layout: title, Turned: Turned(title),
                Along: Guide.Along.Of(new Vector2(data.MidX, data.MidY)), Clear: clear)).ToSeq()).Map(text => {
                    Vector2 center = Guide.Along.With(cross.With(Vector2.Zero, edge + outward * text.Clear + outward * cross.Of(text.Turned) / 2f), text.Along);
                    return (text.Layout, Frame: Centered(center, text.Layout.Intrinsic), Reach: Centered(center, text.Turned));
                });
        }
    }

    internal static LayoutNode Plot(AvailableSpace available, View.Plotted plot) => new Gutter(Vector2.Zero, Vector2.Zero).Plotted(available, plot);

    private LayoutNode Plotted(AvailableSpace available, View.Plotted plot) {
        (Seq<LayoutNode> generated, Seq<LayoutNode> callers) = available.Layout.Members.Partition(static member =>
            member.Path.Last.Exists(static last => last == Key.Slot.Grid || last == Key.Slot.Guides));
        return available.Along.Switch(
            (Shared: this, Room: available.Pass.Mirrors ? available with { Pass = available.Pass with { Mirrors = false } }
                : available, Plot: plot, Content: available.Layout.ContentBox, Generated: generated, Callers: callers),
            horizontal: static held => {
                Seq<LayoutNode> provisional = Layouts.Pins(held.Room, held.Content, held.Callers.Zip(held.Plot.Views), held.Plot.Plane.In(held.Content).Point);
                return held.Room.Layout with { Data = held.Content, Members = provisional + held.Generated, Children = provisional };
            },
            vertical: static held => {
                RoleStyle tick = held.Room.Layout.Within(StyleRole.Tick);
                float gap = tick[StyleLength.Gap];
                Seq<bool> passes = [false, true];
                (Gutter reached, Seq<Marked> marks, HashMap<Seq<Key>, LayoutNode> earlier) = passes
                    .Fold((Reached: held.Shared, Marks: Seq<Marked>(), Earlier: Pathed(held.Generated.Bind(static member => member.Members))), (pass, fitLabels) => {
                        SKRect box = pass.Reached.Inside(held.Content);
                        PlotFrame boxed = held.Plot.Plane.In(box);
                        Seq<Marked> marked = Marks(held.Room, held.Plot.Guides, boxed, tick, fitLabels, pass.Earlier);
                        Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> placements = marked.Bind(mark => mark.Placements(boxed, gap)).Strict();
                        return (pass.Reached.Max(Outside(box, placements.Fold(box, static (reach, placed) => SKRect.Union(reach, placed.Reach)))),
                            marked, pass.Earlier + Pathed(placements.Map(static placed => placed.Layout)));
                    });
                SKRect data = reached.Inside(held.Content);
                PlotFrame frame = held.Plot.Plane.In(data);
                Seq<View.Mark> grids = from rule in marks.Filter(static mark => mark.Guide.Grid).Map(mark => (
                                           mark.Guide.Along,
                                           mark.Spacing,
                                           Ticks: mark.Guide.Axis.Match(
                                               Some: secondary => mark.Ticks.Map(tick => (Value: frame.Plane.Value(mark.Guide.Along, secondary.Fraction(tick.Value)), tick.Major)).Strict(),
                                               None: () => mark.Ticks))).Distinct()
                                       from role in Seq(StyleRole.Grid, StyleRole.GridFine)
                                       where rule.Ticks.Exists(at => at.Major == (role == StyleRole.Grid))
                                       select new View.Mark(new Figure.Grid(rule.Along) { Major = role == StyleRole.Grid, Spacing = rule.Spacing, Ticks = rule.Ticks }) { Style = new(role) };
                Seq<LayoutNode> members = Contained(held.Room, Key.Slot.Grid,
                    grids.Map((grid, index) => (Layout: Built(held.Room, Key.Slot.Grid, new Key.Ordinal((uint)index), None, grid, earlier), Frame: data)))
                    + Layouts.Pins(held.Room, data, held.Callers.Zip(held.Plot.Views), frame.Point)
                    + Contained(held.Room, Key.Slot.Guides, marks.Bind(mark => mark.Placements(frame, gap)).Map(static placed => (placed.Layout, placed.Frame)));
                return held.Room.Layout with { Data = data, Members = members, Children = members };
            });
    }

    internal static Seq<LayoutNode> Shared(AvailableSpace available, Seq<LayoutNode> placed, PhysicalAxis axis, Func<int, int> line)
        => available.Along.Switch(
            (Room: available, Placed: placed, Axis: axis, Line: line),
            horizontal: static held => held.Placed,
            vertical: static held => {
                Seq<(LayoutNode Child, Option<(View.Plotted View, int Line, Gutter Own)> Plot)> rows = held.Placed.Map((child, index) => (child,
                    child.View.Case<View.Plotted>().Map(plot => (plot, held.Line(index), Outside(child.Data, child.ContentBox).Along(held.Axis)))));
                HashMap<int, Gutter> widest = rows.Choose(static row => row.Plot)
                    .Fold(HashMap<int, Gutter>(), static (lines, plot) => lines.AddOrUpdate(plot.Line, plot.Own.Max, plot.Own));
                return rows.Map(row => (from plot in row.Plot
                                        from shared in widest.Find(plot.Line)
                                        where shared != plot.Own
                                        select shared.Plotted(held.Room with { Layout = row.Child }, plot.View)).IfNone(row.Child));
            });

    // --- [LABELS]

    private static Seq<Marked> Marks(AvailableSpace available, Seq<Guide> guides, PlotFrame frame, RoleStyle tick, bool fitLabels, HashMap<Seq<Key>, LayoutNode> earlier) {
        return guides.Map((guide, index) => (Guide: guide, Group: new Key.Ordinal((uint)index)))
            .Choose(row => from axis in row.Guide.Axis || frame.Plane.Dimension(row.Guide.Along)
                           where frame.Pixels(row.Guide.Along) is > 0f and < float.PositiveInfinity
                           select Measured(row.Guide, row.Group, axis)).Strict();

        Marked Measured(Guide guide, Key group, Axis axis) {
            Func<float, string> format = guide.Format.IfNone(() => axis.Formatter(available.Pass.Format));
            float spacing = tick[StyleLength.Spacing];
            Seq<(float Value, bool Major)> ticks = MarksAt(spacing);
            Seq<(float Value, LayoutNode Layout)> labels = Labels(ticks);
            float gap = tick[StyleLength.Gap];
            float widest = labels.Map(label => guide.Along.Of(Turned(label.Layout))).Max(0f) + gap;
            float fitted = fitLabels ? float.Max(widest, spacing) : spacing;
            Seq<(float Value, bool Major)> retained = guide.Ticks.IsNone && fitted > spacing ? MarksAt(fitted) : ticks;
            Seq<(float Value, LayoutNode Layout)> measured = retained == ticks ? labels : Labels(retained);
            Seq<(float Value, LayoutNode Layout)> kept = fitLabels ? Nonoverlapping(measured, guide, frame, gap) : measured;
            Option<string> derivedTitle = guide.Title
                || (from name in axis.Name from unit in axis.Unit select $"{name} ({unit})")
                || axis.Name
                || axis.Unit;
            Option<LayoutNode> title = derivedTitle.Map(text => Text(text, TypeRole.Label, StyleRole.Caption, guide.Along.Map(horizontal: 0f, vertical: -90f), new Key.Named(nameof(Guide.Title))));
            return new Marked(guide, Some(fitted).Filter(_ => guide.Ticks.IsNone), retained, kept, title);

            Seq<(float Value, bool Major)> MarksAt(float least)
                => guide.Ticks.IfNone(() => axis.Ticks(least / frame.Pixels(guide.Along)))
                    .Filter(at => float.IsFinite(at.Value) && axis.Domain.Contains(at.Value))
                    .Map(static at => (Value: Samples.Canonical(at.Value), at.Major))
                    .Distinct().Strict();

            Seq<(float Value, LayoutNode Layout)> Labels(Seq<(float Value, bool Major)> marks)
                => marks.Filter(static at => at.Major)
                    .Map(at => (at.Value, Text(format(at.Value), TypeRole.Note, StyleRole.Tick, guide.Angle,
                        new Key.Ordinal(BitConverter.SingleToUInt32Bits(Samples.Canonical(at.Value)))))).Strict();

            LayoutNode Text(string text, TypeRole type, StyleRole role, float degrees, Key key)
                => Built(available, Key.Slot.Guides, group, key, new View.Text(text) {
                    Role = type,
                    MaxLines = 1,
                    Style = new(role) { Transform = Some(degrees).Filter(static turn => turn is not 0f).Map(static turn => SKMatrix.CreateRotationDegrees(turn)) },
                }, earlier);
        }
    }

    private static Seq<(float Value, LayoutNode Layout)> Nonoverlapping(Seq<(float Value, LayoutNode Layout)> labels, Guide guide, PlotFrame frame, float gap) {
        Seq<SKPoint> anchors = frame.Points(guide.Anchors(frame.Plane, labels.Map(static label => label.Value)));
        if (frame.Plane is PlotPlane.Polar && guide.Along == PhysicalAxis.Horizontal) {
            SKPoint center = frame.Projected(Vector2.Zero);
            return labels.Zip(anchors, (label, rim) => {
                SKSize turned = Turned(label.Layout);
                Vector2 at = PolarAt(center, rim, turned, gap);
                return (Label: label, Box: SKRect.Inflate(Centered(at, turned), gap / 2f, gap / 2f));
            }).Filter(static held => float.IsFinite(held.Box.Left) && float.IsFinite(held.Box.Top))
                .Fold((Placed: Seq<SKRect>(), Kept: Seq<(float Value, LayoutNode Layout)>()),
                    static (acc, held) => acc.Placed.Exists(box => box.IntersectsWith(held.Box))
                        ? acc
                        : (acc.Placed.Add(held.Box), acc.Kept.Add(held.Label))).Kept;
        }

        return toSeq(labels.Zip(anchors, (label, at) => {
            float center = guide.Along.Of(at);
            float half = guide.Along.Of(Turned(label.Layout)) / 2f;
            return (Label: label, From: center - half, To: center + half);
        }).Where(static held => float.IsFinite(held.From) && float.IsFinite(held.To)).OrderBy(static held => held.To))
            .Fold((End: float.NegativeInfinity, Kept: Seq<(float Value, LayoutNode Layout)>()),
                (kept, held) => held.From >= kept.End ? (held.To + gap, kept.Kept.Add(held.Label)) : kept).Kept;
    }

    private static SKSize Turned(LayoutNode text) => text.View.Style.Transform.Map(turn => turn.MapRect(SKRect.Create(text.Intrinsic)).Size).IfNone(text.Intrinsic);

    private static SKRect Centered(Vector2 center, SKSize size) => SKRect.Create(center.X - size.Width / 2f, center.Y - size.Height / 2f, size.Width, size.Height);

    private static Vector2 PolarAt(SKPoint center, SKPoint rim, SKSize turned, float gap) {
        Vector2 delta = new(rim.X - center.X, rim.Y - center.Y);
        float length = delta.Length();
        Vector2 dir = length > 0f ? delta / length : Vector2.UnitX;
        return new Vector2(rim.X + dir.X * (gap + turned.Width / 2f), rim.Y + dir.Y * (gap + turned.Height / 2f));
    }

    private static HashMap<Seq<Key>, LayoutNode> Pathed(Seq<LayoutNode> layouts) => toHashMap(layouts.Map(static layout => (layout.Path, layout)));

    private static LayoutNode Built(AvailableSpace available, Key layer, Key group, Option<Key> key, View node, HashMap<Seq<Key>, LayoutNode> earlier) {
        Seq<Key> path = available.Layout.Path.Add(layer).Add(key.Map(held => held.Under(group)).IfNone(group));
        return Layouts.Built(available.Pass, available.Layout.Inner, path, node, earlier.Find(path) || available.Pass.Prior.Find(path));
    }

    private static Seq<LayoutNode> Contained(AvailableSpace available, Key layer, Seq<(LayoutNode Layout, SKRect Frame)> placed)
        => placed.Map(held => Layouts.Framed(available.Pass, held.Layout, SKRect.Create(held.Frame.Location - available.Layout.ContentBox.Location, held.Frame.Size))).Match(
            Empty: static () => Seq<LayoutNode>(),
            Seq: children => [new LayoutNode.Box {
                Path = available.Layout.Path.Add(layer),
                View = s_container,
                Cascade = available.Layout.Inner,
                Inner = available.Layout.Inner,
                Style = available.Layout.Inner.Enclosing,
                Frame = available.Layout.ContentBox,
                Members = children,
                Children = children,
            }]);
}
