using SuperLinq;
using System.Numerics;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Guide(PhysicalAxis Along) {
    public Fraction Edge { get; init; } = Fraction.MinValue;
    public Option<Axis> Axis { get; init; }
    public Option<string> Title { get; init; }
    public Option<Func<float, string>> Format { get; init; }
    public Option<Seq<(float Value, bool Major)>> Ticks { get; init; }
    public bool Grid { get; init; } = true;
    public float Angle { get; init; }

    public static Guide Secondary(PhysicalAxis along, Axis axis) => new(along) { Axis = axis, Edge = Fraction.MaxValue, Grid = false };

    internal float Primary(PlotPlane plane, float value) => Axis.Map(axis => plane.Value(Along, axis.Fraction(value))).IfNone(value);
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
        internal Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> Placements(PlotFrame frame, float gap, bool fitLabels = true) {
            SKRect data = frame.Box;
            PhysicalAxis along = Guide.Along;
            PhysicalAxis cross = along.Cross;
            bool radial = frame.Plane is PlotPlane.Polar && along == PhysicalAxis.Horizontal;
            float share = radial && Guide.Edge == Fraction.MinValue ? 1f : (float)Guide.Edge;
            Vector2 edge = cross.With(Vector2.Zero, frame.Plane.Value(cross, share));
            Seq<SKPoint> anchors = frame.Points(Labels.Map(label => along.With(edge, Guide.Primary(frame.Plane, label.Value))));
            float outward = frame.Sign(cross) * MathF.CopySign(1f, share - (float)Fraction.Half);
            float origin = outward < 0f ? cross.Of(data.Location) : cross.End(data);
            Vector2 center = new(data.MidX, data.MidY);
            Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> labels = Labels.Zip(anchors, (label, at) => {
                SKSize turned = Turned(label.Layout);
                Vector2 position = radial ? PolarAt(center, at, turned, gap) : OutsideAt(along.Of(at), gap, turned);
                return Place(label.Layout, position, turned);
            }).Strict();
            Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> kept = fitLabels ? Nonoverlapping(labels, along, radial, gap) : labels;
            return kept + Title.Map(title => {
                SKSize turned = Turned(title);
                Vector2 position = radial
                    ? new Vector2(data.MidX, kept.Map(static held => held.Reach.Top).Min(data.Top) - gap - turned.Height / 2f)
                    : OutsideAt(along.Of(center), 2f * gap + kept.Map(held => cross.Of(held.Reach.Size)).Max(0f), turned);
                return Place(title, position, turned);
            }).ToSeq();

            Vector2 OutsideAt(float at, float clear, SKSize turned)
                => along.With(cross.With(Vector2.Zero, origin + outward * (clear + cross.Of(turned) / 2f)), at);

            static (LayoutNode Layout, SKRect Frame, SKRect Reach) Place(LayoutNode layout, Vector2 at, SKSize turned)
                => (layout, Centered(at, layout.Intrinsic), Centered(at, turned));
        }
    }

    internal static LayoutNode Plot(AvailableSpace available, View.Plotted plot) => new Gutter(Vector2.Zero, Vector2.Zero).Plotted(available, plot);

    private LayoutNode Plotted(AvailableSpace available, View.Plotted plot) {
        LayoutNode layout = available.Layout;
        SKRect content = layout.ContentBox;
        AvailableSpace room = available with { Pass = available.Pass with { Mirrors = false } };
        (Seq<LayoutNode> generated, Seq<LayoutNode> callers) = layout.Members.Partition(static member =>
            member.Path.Last.Exists(static last => last == Key.Slot.Grid || last == Key.Slot.Guides));
        return available.Along == PhysicalAxis.Horizontal ? Place(content, plot.Plane.In(content), [], generated) : Measured();

        LayoutNode Place(SKRect data, PlotFrame frame, Seq<LayoutNode> front, Seq<LayoutNode> back, bool measured = false) {
            Seq<LayoutNode> members = front + Layouts.Pins(room, data, callers.Zip(plot.Views), frame.Point);
            return layout with { Data = data, Members = members + back, Children = measured ? members + back : members };
        }

        LayoutNode Measured() {
            RoleStyle tick = layout.Within(StyleRole.Tick);
            float gap = tick[StyleLength.Gap];
            Seq<bool> fitting = [false, true];
            (Gutter reached, Seq<Marked> marks, HashMap<Seq<Key>, LayoutNode> prior) = fitting
                .Fold((Reached: this, Marks: Seq<Marked>(), Prior: Pathed(generated.Bind(static member => member.Members))), (pass, fitLabels) => {
                    SKRect box = pass.Reached.Inside(content);
                    PlotFrame probe = plot.Plane.In(box);
                    Seq<Marked> marked = Marks(room, plot.Guides, probe, tick, fitLabels, pass.Prior);
                    Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> placed = marked.Bind(mark => mark.Placements(probe, gap, fitLabels)).Strict();
                    SKRect extent = placed.Fold(box, static (reach, label) => SKRect.Union(reach, label.Reach));
                    return (pass.Reached.Max(Outside(box, extent)), marked, pass.Prior + Pathed(placed.Map(static label => label.Layout)));
                });
            SKRect data = reached.Inside(content);
            PlotFrame frame = plot.Plane.In(data);
            Seq<View.Mark> grids = from rule in marks.Filter(static mark => mark.Guide.Grid).Map(mark => (mark.Guide.Along, mark.Spacing,
                                       Ticks: mark.Ticks.Map(tick => (Value: mark.Guide.Primary(plot.Plane, tick.Value), tick.Major)).Strict())).Distinct()
                                   from role in Seq(StyleRole.Grid, StyleRole.GridFine)
                                   let major = role == StyleRole.Grid
                                   where rule.Ticks.Exists(at => at.Major == major)
                                   select new View.Mark(new Figure.Grid(rule.Along) { Major = major, Spacing = rule.Spacing, Ticks = rule.Ticks }) {
                                       Style = new(role),
                                   };
            return Place(data, frame, Contained(room, Key.Slot.Grid,
                    grids.Map((grid, index) => (Layout: Built(room, Key.Slot.Grid, new Key.Ordinal((uint)index), None, grid, prior), Frame: data))),
                Contained(room, Key.Slot.Guides, marks.Bind(mark => mark.Placements(frame, gap)).Map(static placed => (placed.Layout, placed.Frame))), measured: true);
        }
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
            Option<string> derivedTitle = guide.Title
                || (from name in axis.Name from unit in axis.Unit select $"{name} ({unit})")
                || axis.Name
                || axis.Unit;
            Option<LayoutNode> title = derivedTitle.Map(text => Text(text, TypeRole.Label, StyleRole.Caption, guide.Along.Map(horizontal: 0f, vertical: -90f), new Key.Named(nameof(Guide.Title))));
            return new Marked(guide, Some(fitted).Filter(_ => guide.Ticks.IsNone), retained, measured, title);

            Seq<(float Value, bool Major)> MarksAt(float least)
                => guide.Ticks.IfNone(() => axis.Ticks(least / frame.Pixels(guide.Along)))
                    .Filter(at => float.IsFinite(at.Value) && axis.Domain.Contains(at.Value))
                    .Map(static at => (Value: Samples.Canonical(at.Value), at.Major))
                    .Distinct().Strict();

            Seq<(float Value, LayoutNode Layout)> Labels(Seq<(float Value, bool Major)> marks)
                => marks.Filter(static at => at.Major)
                    .Map(at => (at.Value, Text(format(at.Value), TypeRole.Note, StyleRole.Tick, guide.Angle,
                        new Key.Ordinal(BitConverter.SingleToUInt32Bits(at.Value))))).Strict();

            LayoutNode Text(string text, TypeRole type, StyleRole role, float degrees, Key key)
                => Built(available, Key.Slot.Guides, group, key, new View.Text(text) {
                    Role = type,
                    MaxLines = 1,
                    Style = new(role) { Transform = Some(degrees).Filter(static turn => turn is not 0f).Map(static turn => SKMatrix.CreateRotationDegrees(turn)) },
                }, earlier);
        }
    }

    private static Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> Nonoverlapping(
        Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> labels, PhysicalAxis along, bool radial, float gap) {
        Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> finite = labels.Filter(static held => float.IsFinite(held.Reach.Left) && float.IsFinite(held.Reach.Top));
        Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> empty = [];
        return radial
            ? finite.Fold(empty, (kept, held) => kept.Exists(prior => SKRect.Inflate(prior.Reach, gap, gap).IntersectsWith(held.Reach)) ? kept : kept.Add(held))
            : toSeq(finite.OrderBy(held => along.End(held.Reach)))
                .Fold((End: float.NegativeInfinity, Kept: empty), (kept, held) => along.Of(held.Reach.Location) >= kept.End
                    ? (along.End(held.Reach) + gap, kept.Kept.Add(held)) : kept).Kept;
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

public closed partial record Figure {
    public sealed record Grid(PhysicalAxis Along) : Figure {
        public bool Major { get; init; } = true;
        public Option<float> Spacing { get; init; }
        public Option<Seq<(float Value, bool Major)>> Ticks { get; init; }

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => System.Array.ForEach(Placed(frame, pen, Some(Major)), at => frame.Plane.GridLine(path, frame, pen, Along, at));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => false;

        internal override float Weight(PlotFrame frame, Pen pen)
            => Major || (Ticks.IsSome && Spacing.IsNone) ? 1f : float.Clamp(Placed(frame, pen, None).Window(2, static pair => MathF.Abs(pair[1] - pair[0])).DefaultIfEmpty(0f).Min()
                * frame.Pixels(Along) / Spacing.IfNone(pen.Spacing) - 1f, 0f, 1f);

        private float[] Placed(PlotFrame frame, Pen pen, Option<bool> major)
            => frame.Plane.Dimension(Along).Map(axis => axis.Fractions([.. Ticks.IfNone(() => axis.Ticks(Spacing.IfNone(pen.Spacing) / frame.Pixels(Along)))
                .Filter(tick => float.IsFinite(tick.Value) && axis.Domain.Contains(tick.Value) && major.ForAll(wanted => tick.Major == wanted)).Map(static tick => tick.Value)]).ToArray()).IfNone([]);
    }
}
