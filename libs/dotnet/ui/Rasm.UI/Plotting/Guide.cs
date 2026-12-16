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
    public Option<string> Title { get; init; }
    public Option<Func<float, string>> Format { get; init; }
    public float Angle { get; init; }

    internal Seq<Vector2> Anchors(PlotPlane plane, Seq<float> values) {
        Vector2 edge = Along.Cross.With(Vector2.Zero, plane.Value(Along.Cross, (float)Edge));
        return values.Map(value => Along.With(edge, value));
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

    private SKRect Inside(SKRect box)
        => SKRect.Create(box.Left + Start.X, box.Top + Start.Y, float.Max(0f, box.Width - Start.X - End.X), float.Max(0f, box.Height - Start.Y - End.Y));

    // --- [PLOTS]

    private sealed record Marked(Guide Guide, float Spacing, Seq<(float Value, LayoutNode Layout)> Labels, Option<LayoutNode> Title) {
        internal Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> Placements(PlotFrame frame, SKRect data, float gap) {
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
                (Gutter reached, Seq<Marked> marks, HashMap<Seq<Key>, LayoutNode> earlier) = Seq(float.PositiveInfinity, 0f)
                    .Fold((Reached: held.Shared, Marks: Seq<Marked>(), Earlier: Pathed(held.Generated.Bind(static member => member.Members))), (pass, overlap) => {
                        SKRect box = pass.Reached.Inside(held.Content);
                        PlotFrame boxed = held.Plot.Plane.In(box);
                        Seq<Marked> marked = Marks(held.Room, held.Plot.Guides, boxed, tick, overlap, pass.Earlier);
                        Seq<(LayoutNode Layout, SKRect Frame, SKRect Reach)> placements = marked.Bind(mark => mark.Placements(boxed, box, gap)).Strict();
                        return (pass.Reached.Max(Outside(box, placements.Fold(box, static (reach, placed) => SKRect.Union(reach, placed.Reach)))),
                            marked, pass.Earlier + Pathed(placements.Map(static placed => placed.Layout)));
                    });
                SKRect data = reached.Inside(held.Content);
                PlotFrame frame = held.Plot.Plane.In(data);
                Seq<View.Mark> grids = from mark in marks
                                       from role in Seq(StyleRole.Grid, StyleRole.GridFine)
                                       select new View.Mark(new Figure.Grid(mark.Guide.Along) { Major = role == StyleRole.Grid, Spacing = mark.Spacing }) { Style = new(role) };
                Seq<LayoutNode> members = Contained(held.Room, Key.Slot.Grid,
                    grids.Map((grid, index) => (Layout: Built(held.Room, Key.Slot.Grid, (uint)index, grid, earlier), Frame: data)))
                    + Layouts.Pins(held.Room, data, held.Callers.Zip(held.Plot.Views), frame.Point)
                    + Contained(held.Room, Key.Slot.Guides, marks.Bind(mark => mark.Placements(frame, data, gap)).Map(static placed => (placed.Layout, placed.Frame)));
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
                                        select shared.Plotted(held.Room with {
                                            Layout = row.Child,
                                            Start = row.Child.ContentBox.Top,
                                            Space = row.Child.ContentBox.Height,
                                        }, plot.View)).IfNone(row.Child));
            });

    // --- [LABELS]

    private static Seq<Marked> Marks(AvailableSpace available, Seq<Guide> guides, PlotFrame frame, RoleStyle tick, float overlap, HashMap<Seq<Key>, LayoutNode> earlier)
        => guides.Choose(guide => frame.Plane.Dimension(guide.Along).Map(axis => (Guide: guide, Axis: axis))).Fold((Offset: 0u, Marks: Seq<Marked>()), (held, row) => {
            (Guide guide, Axis axis) = row;
            Func<float, string> format = guide.Format.IfNone(() => axis.Formatter(available.Pass.Format));
            float spacing = tick[StyleLength.Spacing];
            Seq<(float Value, LayoutNode Layout)> labels = Labels(spacing);
            float widest = labels.Map(label => guide.Along.Of(Turned(label.Layout))).Max(0f) + tick[StyleLength.Gap];
            Seq<SKPoint> anchors = frame.Points(guide.Anchors(frame.Plane, labels.Map(static label => label.Value)));
            float apart = anchors.Zip(anchors.Skip(1), (a, b) => float.Abs(guide.Along.Of(b - a))).DefaultIfEmpty(float.PositiveInfinity).Min();
            (float fitted, Seq<(float Value, LayoutNode Layout)> kept) = (widest > apart + overlap, widest > spacing) switch {
                (true, true) => (widest, Labels(widest)),
                (true, false) => (widest, labels),
                (false, _) => (spacing, labels),
            };
            Option<LayoutNode> title = guide.Title.Map(text => Text(text, TypeRole.Label, StyleRole.Caption, guide.Along.Map(horizontal: 0f, vertical: -90f), kept.Count));
            return (held.Offset + (uint)(kept.Count + title.Count()), held.Marks.Add(new Marked(guide, fitted, kept, title)));

            Seq<(float Value, LayoutNode Layout)> Labels(float least)
                => axis.Ticks(least / frame.Pixels(guide.Along)).Filter(static at => at.Major)
                    .Map((at, index) => (at.Value, Text(format(at.Value), TypeRole.Note, StyleRole.Tick, guide.Angle, index))).Strict();

            LayoutNode Text(string text, TypeRole type, StyleRole role, float degrees, int index)
                => Built(available, Key.Slot.Guides, held.Offset + (uint)index, new View.Text(text) {
                    Role = type,
                    Style = new(role) { Transform = Some(degrees).Filter(static turn => turn is not 0f).Map(static turn => SKMatrix.CreateRotationDegrees(turn)) },
                }, earlier);
        }).Marks;

    private static SKSize Turned(LayoutNode text) => text.View.Style.Transform.Map(turn => turn.MapRect(SKRect.Create(text.Intrinsic)).Size).IfNone(text.Intrinsic);

    private static SKRect Centered(Vector2 center, SKSize size) => SKRect.Create(center.X - size.Width / 2f, center.Y - size.Height / 2f, size.Width, size.Height);

    private static HashMap<Seq<Key>, LayoutNode> Pathed(Seq<LayoutNode> layouts) => toHashMap(layouts.Map(static layout => (layout.Path, layout)));

    private static LayoutNode Built(AvailableSpace available, Key layer, uint ordinal, View node, HashMap<Seq<Key>, LayoutNode> earlier) {
        Seq<Key> path = available.Layout.Path.Add(layer).Add(new Key.Ordinal(ordinal));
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
