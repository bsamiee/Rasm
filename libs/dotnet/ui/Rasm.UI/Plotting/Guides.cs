using System.Globalization;
using System.Numerics;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Guide(PhysicalAxis Along) {
    public Fraction Edge { get; init; } = Fraction.MinValue;
    public Option<string> Title { get; init; }
    public Option<Func<float, string>> Format { get; init; }
    public float Angle { get; init; }

    internal float TitleAngle => Along.Map(horizontal: 0f, vertical: -90f);

    internal Vector2 Anchor(PlotPlane plane, float value) => Along.With(Along.Cross.With(Vector2.Zero, plane.Value(Along.Cross, (float)Edge)), value);

    internal string Label(Axis axis, float value, CultureInfo culture) => Format.Match(Some: format => format(value), None: () => axis.Formatted(value, culture));
}

internal sealed record Gutter(Vector2 Start, Vector2 End) {

    // --- [GUTTERS]

    private static readonly Key s_grids = new Key.Named("grid");
    private static readonly Key s_labels = new Key.Named("guides");
    private static readonly View s_container = new View.Box();

    internal static Gutter Empty { get; } = new(Vector2.Zero, Vector2.Zero);

    internal static Gutter Of(LayoutNode plot) => Outside(plot.Data, plot.ContentBox);

    internal static Gutter Outside(SKRect data, SKRect reach) =>
        new(Vector2.Max(Vector2.Zero, (Vector2)data.Location - (Vector2)reach.Location), Vector2.Max(Vector2.Zero, new Vector2(reach.Right - data.Right, reach.Bottom - data.Bottom)));

    internal Gutter Max(Gutter other) => new(Vector2.Max(Start, other.Start), Vector2.Max(End, other.End));

    internal Gutter Along(PhysicalAxis axis) => new(axis.With(Vector2.Zero, axis.Of(Start)), axis.With(Vector2.Zero, axis.Of(End)));

    internal SKRect Inside(SKRect box) => SKRect.Create(box.Left + Start.X, box.Top + Start.Y, float.Max(0f, box.Width - Start.X - End.X), float.Max(0f, box.Height - Start.Y - End.Y));

    // --- [PLOTS]

    private sealed record Marked(Guide Guide, float Spacing, Seq<(float Value, LayoutNode Layout)> Labels, Option<LayoutNode> Title) {
        internal static Gutter Reached(Seq<Marked> marks, PlotPlane plane, SKRect data, float gap) =>
            Outside(data, marks.Bind(marked => marked.Placements(plane, data, gap)).Fold(data, static (reach, placement) => SKRect.Union(reach, placement.Reach)));

        internal Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> Placements(PlotPlane plane, SKRect data, float gap) {
            PlotFrame frame = plane.In(data);
            PhysicalAxis cross = Guide.Along.Cross;
            float outward = frame.Sign(cross) * ((float)Guide.Edge < 0.5f ? -1f : 1f);
            float edge = outward < 0f ? cross.Of(data.Location) : cross.End(data);
            Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> labels = Labels.Map(label =>
                Placement(label.Layout, Guide.Angle, Guide.Along.With(cross.With(Vector2.Zero, edge + (outward * gap)), Guide.Along.Of(frame.Point(Guide.Anchor(plane, label.Value)))), cross, outward));
            float depth = labels.Map(placement => outward < 0f ? edge - cross.Of(placement.Reach.Location) : cross.End(placement.Reach) - edge).Max(gap);
            return labels + Title.Map(title => Placement(title, Guide.TitleAngle, Guide.Along.With(cross.With(Vector2.Zero, edge + (outward * (depth + gap))), Guide.Along.Of(new Vector2(data.MidX, data.MidY))), cross, outward)).ToSeq();
        }
    }

    internal LayoutNode Plot(AvailableSpace available, View.Plot plot) {
        LayoutNode layout = available.Layout;
        SKRect content = layout.ContentBox;
        Seq<LayoutNode> callers = layout.Members.Filter(static member => !Generated(member));
        if (available.Along == PhysicalAxis.Horizontal) {
            Seq<LayoutNode> provisional = Layouts.Pins(available, content, callers, plot.Plane.In(content).Point, Layouts.Filled);
            return layout with { Data = content, Members = provisional + layout.Members.Filter(Generated), Children = provisional };
        }
        RoleStyle tick = layout.Within(StyleRole.Tick);
        float gap = tick.Metrics[Metric.Gap];
        Seq<LayoutNode> earlier = layout.Members.Filter(Generated).Bind(static held => held.Members);
        SKRect first = Inside(content);
        Gutter rough = Max(Marked.Reached(Marks(available, plot, first, tick, refit: false, earlier), plot.Plane, first, gap));
        SKRect second = rough.Inside(content);
        Seq<Marked> marks = Marks(available, plot, second, tick, refit: true, earlier);
        SKRect data = rough.Max(Marked.Reached(marks, plot.Plane, second, gap)).Inside(content);
        Seq<LayoutNode> grids = toSeq(from marked in marks
                                      from role in Seq(StyleRole.Grid, StyleRole.GridFine)
                                      select (View)new View.Mark(new Figure.Grid(marked.Guide.Along) { Major = role == StyleRole.Grid, Spacing = Some(marked.Spacing) }) { Role = role })
            .Map((node, index) => Built(available, layout.Path.Add(s_grids).Add(new Key.Ordinal((uint)index)), node, earlier));
        Seq<LayoutNode> members = Contained(layout, s_grids, grids.Map(grid => Layouts.Framed(available.Pass, grid, Local(data, content))))
            + Layouts.Pins(available, data, callers, plot.Plane.In(data).Point, (room, member) => Layouts.Framed(room.Pass, member, data))
            + Contained(layout, s_labels, marks.Bind(marked => marked.Placements(plot.Plane, data, gap)).Map(placement => Layouts.Framed(available.Pass, placement.Layout, Local(placement.Frame, content))));
        return layout with { Data = data, Members = members, Children = members };
    }

    internal static Seq<LayoutNode> Shared(AvailableSpace available, Seq<LayoutNode> placed, PhysicalAxis axis, Func<int, int> line) {
        if (available.Along != PhysicalAxis.Vertical) return placed;
        HashMap<int, Gutter> widest = placed.Map((child, index) => (Child: child, Line: line(index))).Filter(static held => held.Child.View is View.Plot)
            .Fold(HashMap<int, Gutter>(), (held, plot) => held.AddOrUpdate(plot.Line, Some: shared => shared.Max(Of(plot.Child).Along(axis)), None: () => Of(plot.Child).Along(axis)));
        return placed.Map((child, index) => (from plot in Optional(child.View as View.Plot)
                                             from shared in widest.Find(line(index))
                                             where shared != Of(child).Along(axis)
                                             select shared.Plot(available with { Layout = child, Start = child.ContentBox.Top, Space = child.ContentBox.Height }, plot)).IfNone(child));
    }

    // --- [LABELS]

    private static Seq<Marked> Marks(AvailableSpace available, View.Plot plot, SKRect data, RoleStyle tick, bool refit, Seq<LayoutNode> earlier) =>
        plot.Guides.Fold((Offset: 0u, Marks: Seq<Marked>()), (held, guide) => plot.Plane.Dimension(guide.Along).Match(
            Some: axis => Mark(available, plot, guide, axis, plot.Plane.In(data), tick, refit, held.Offset, earlier) switch {
                var marked => (held.Offset + (uint)marked.Labels.Count + (marked.Title.IsSome ? 1u : 0u), held.Marks.Add(marked)),
            },
            None: () => held)).Marks;

    private static Marked Mark(AvailableSpace available, View.Plot plot, Guide guide, Axis axis, PlotFrame frame, RoleStyle tick, bool refit, uint offset, Seq<LayoutNode> earlier) {
        float pixels = frame.Pixels(guide.Along);
        float spacing = tick.Metrics[Metric.Spacing];
        Seq<(float Value, LayoutNode Layout)> labels = Label(available, guide, axis, spacing / pixels, offset, earlier);
        float widest = labels.Map(label => guide.Along.Of(Turned(label.Layout.Intrinsic, guide.Angle))).Max(0f) + tick.Metrics[Metric.Gap];
        float apart = toSeq(frame.Points(labels.Map(label => guide.Anchor(plot.Plane, label.Value))).Map(at => guide.Along.Of(at)).Window(2).Select(static pair => MathF.Abs(pair[1] - pair[0]))).Min(float.PositiveInfinity);
        float fitted = refit && widest > apart ? widest : spacing;
        Seq<(float Value, LayoutNode Layout)> kept = fitted > spacing ? Label(available, guide, axis, fitted / pixels, offset, earlier) : labels;
        return new Marked(guide, fitted, kept, guide.Title.Map(title => Built(available, available.Layout.Path.Add(s_labels).Add(new Key.Ordinal(offset + (uint)kept.Count)),
            new View.Text([title]) { Role = StyleRole.Caption, Align = UnitPoint.Center, Transform = Rotation(guide.TitleAngle) }, earlier)));
    }

    private static Seq<(float Value, LayoutNode Layout)> Label(AvailableSpace available, Guide guide, Axis axis, float least, uint offset, Seq<LayoutNode> earlier) =>
        axis.Ticks(least).Filter(static tick => tick.Major).Map((tick, index) => (tick.Value, Built(available, available.Layout.Path.Add(s_labels).Add(new Key.Ordinal(offset + (uint)index)),
            new View.Text([guide.Label(axis, tick.Value, available.Pass.Culture)]) { Role = StyleRole.Tick, Align = UnitPoint.Center, Transform = Rotation(guide.Angle) }, earlier)));

    private static (LayoutNode Layout, SKRect Frame, SKRect Reach) Placement(LayoutNode layout, float degrees, Vector2 near, PhysicalAxis cross, float outward) {
        SKSize turned = Turned(layout.Intrinsic, degrees);
        Vector2 center = cross.With(near, cross.Of(near) + (outward * cross.Of(turned) / 2f));
        return (layout, Centered(center, layout.Intrinsic), Centered(center, turned));
    }

    private static SKSize Turned(SKSize size, float degrees) => SKMatrix.CreateRotationDegrees(degrees).MapRect(SKRect.Create(size)).Size;

    private static SKRect Centered(Vector2 center, SKSize size) => SKRect.Create(center.X - (size.Width / 2f), center.Y - (size.Height / 2f), size.Width, size.Height);

    private static Option<Matrix4x4> Rotation(float degrees) => degrees.CompareTo(0f) is 0 ? None : Some(Matrix4x4.CreateRotationZ(float.DegreesToRadians(degrees)));

    private static LayoutNode Built(AvailableSpace available, Seq<Key> path, View node, Seq<LayoutNode> earlier) =>
        Layouts.Built(available.Pass, available.Layout.Inner, path, node, Layouts.Held(available.Pass, earlier, path));

    private static Seq<LayoutNode> Contained(LayoutNode plot, Key key, Seq<LayoutNode> children) =>
        children.IsEmpty ? [] : [new LayoutNode.Box { Path = plot.Path.Add(key), View = s_container, Cascade = plot.Inner, Inner = plot.Inner, Style = plot.Inner.Enclosing, Frame = plot.ContentBox, Members = children, Children = children }];

    private static SKRect Local(SKRect rect, SKRect content) => SKRect.Create(rect.Location - content.Location, rect.Size);

    private static bool Generated(LayoutNode member) => member.Path.Last.Exists(static last => last == s_grids || last == s_labels);
}
