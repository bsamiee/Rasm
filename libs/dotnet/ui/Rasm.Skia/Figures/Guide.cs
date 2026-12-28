using System.ComponentModel;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ReferenceLine {
    private static readonly ElementStyle s_handle = ElementStyle.Styled(StyleRole.Handle, ViewStyle.Unpainted);

    public Option<float> Value { get; }
    public Option<Bound<float>> Bound { get; }
    public Option<string> Label { get; init; }
    public StyleRole Role { get; init; } = StyleRole.Crosshair;

    public ReferenceLine(float value) => Value = value;

    [Description("A line a person drags to change the value, where it can be set")]
    public ReferenceLine(Bound<float> bound) => (Value, Bound) = (bound.Value, Some(bound));

    internal Option<View> Handle(PlotPlane.Track track)
        => from bound in Bound.Filter(static held => held.Settable)
           from value in Value
           select (View)new View.Plotted(track, new Positioned(track.Along.With(Vector2.Zero, value), new View.Layers {
               Key = bound.Key,
               Style = s_handle,
               Behavior = Behavior.None with { Interaction = Some<Interaction>(new Interaction.Drag<float>(bound, Grips.Along(track.Along, Lens.identity<float>()).Grasped())) },
               Spoken = (Accessible.Derived with {
                   Role = AccessRole.Slider,
                   Label = Label || Some(bound.Name),
                   Orientation = track.Along,
                   Value = Some<AccessValue>(new AccessValue.Ranged(track.Axis, value)),
               }).Describing(bound),
           }) { Span = track.Along.Cross.With(Vector2.Zero, 1f) });
}

public sealed record Guide(PhysicalAxis Along) {
    public Fraction Edge { get; init; } = Fraction.MinValue;
    public Option<Axis> Axis { get; init; }
    public Option<string> Title { get; init; }
    public Option<Func<float, string>> Format { get; init; }
    public Option<Seq<Tick>> Ticks { get; init; }
    public Seq<ReferenceLine> References { get; init; }
    public Option<StyleLength> Stem { get; init; }
    public bool Grid { get; init; } = true;
    public float Angle { get; init; }

    public static Guide Secondary(PhysicalAxis along, Axis axis) => new(along) { Axis = axis, Edge = Fraction.MaxValue, Grid = false };
}

internal sealed record PlotMargins(Vector2 Start, Vector2 End) {
    private readonly record struct Line(Figure.Grid Figure, StyleRole Role, SKRect Frame);

    private readonly record struct Placement(LayoutNode Layout, SKRect Frame, SKRect Reach) {
        internal Placement(LayoutNode layout, SKSize turned, Vector2 center) : this(layout, Centered(center, layout.Intrinsic), Centered(center, turned)) { }

        internal bool Placed => float.IsFinite(Reach.Left) && float.IsFinite(Reach.Top);

        internal bool Clears(Placement other, float gap) => !SKRect.Inflate(Reach, gap, gap).IntersectsWith(other.Reach);

        internal static bool Spaced(Seq<Placement> row, float gap)
            => row.Count <= 1 || row.Zip(row.Count > 2 ? row.Tail.Add(row[0]) : row.Tail).ForAll(pair => pair.First.Clears(pair.Second, gap));

        private static SKRect Centered(Vector2 center, SKSize size) => SKRect.Create(center.X - size.Width / 2f, center.Y - size.Height / 2f, size.Width, size.Height);
    }

    private readonly record struct AxisLine(Guide Guide, PlotFrame Frame) {
        internal bool Radial => Polar && Guide.Along == PhysicalAxis.Horizontal;

        internal float Share => Radial && Guide.Edge == Fraction.MinValue ? 1f : (float)Guide.Edge;

        private bool Polar => Frame.Plane is PlotPlane.Polar;

        private bool Outward => Polar || (float)Guide.Edge > 0.5f;

        private Vector2 Center => new(Frame.Box.MidX, Frame.Box.MidY);

        internal SKPoint At(float share) => Frame.Projected(Guide.Along.With(new Vector2(Share), share));

        internal Option<AxisRange> Across(float stem)
            => AxisRange.Validated(Share, Share + (Outward ? stem : -stem) / Frame.Pixels(Guide.Along.Cross)).ToOption();

        internal SKRect Reach(float stem)
            => Polar ? SKRect.Inflate(Frame.Box, stem, stem) : SKRect.Union(Frame.Box, SKRect.Create(Beside(At(0.5f), SKSize.Empty, stem), SKSize.Empty));

        internal Vector2 Beside(SKPoint at, SKSize size, float clear) {
            (PhysicalAxis cross, SKRect box) = (Guide.Along.Cross, Frame.Box);
            int sign = Frame.Sign(cross);
            Vector2 ray = Ray(Radial ? at : At(1f));
            return Polar ? Beyond(at, Radial ? ray : new Vector2(ray.Y, -ray.X), size, clear)
                : Beyond(cross.With(at, cross.Of(box.Location) + (sign < 0 ? 1f - Share : Share) * cross.Of(box.Size)),
                    cross.With(Vector2.Zero, Outward ? sign : -sign), size, clear);
        }

        internal Vector2 Titled(SKSize size, float gap, float stem, Seq<Placement> row) {
            PhysicalAxis cross = Guide.Along.Cross;
            return Radial ? Beyond(new Vector2(Center.X, row.Map(static held => held.Reach.Top).Min(Reach(stem).Top)), -Vector2.UnitY, size, gap)
                : Polar ? Beyond(At(1f), Ray(At(1f)), size, 2f * gap)
                : Beside(Guide.Along.With(Vector2.Zero, Guide.Along.Of(Center)), size, stem + 2f * gap + row.Map(held => cross.Of(held.Reach.Size)).Max(0f));
        }

        private Vector2 Ray(Vector2 at) => at == Center ? Vector2.UnitX : Vector2.Normalize(at - Center);

        private static Vector2 Beyond(Vector2 from, Vector2 toward, SKSize size, float clear)
            => from + toward * (clear + Vector2.Dot(Vector2.Abs(toward) / 2f, new Vector2(size.Width, size.Height)));
    }

    private sealed record LaidGuide(Guide Guide, Axis Axis, float Stem, Option<float> Spacing, Seq<(float Value, bool Major, float Share)> Ticks,
        Seq<(float Value, float Share, LayoutNode Layout)> Labels, Seq<(ReferenceLine Line, float Value, float Share, Option<LayoutNode> Label)> References, Option<LayoutNode> Title) {
        internal Seq<View> Handles => References.Choose(reference => reference.Line.Handle(new PlotPlane.Track(Guide.Along, Axis)));

        internal Seq<Placement> Row(PlotFrame frame, float gap) {
            AxisLine line = new(Guide, frame);
            return Labels.Map(label => Beside(line, label.Share, label.Layout, gap)).Strict();
        }

        internal Seq<Placement> Placements(PlotFrame frame, float gap) {
            AxisLine line = new(Guide, frame);
            Seq<Placement> labels = Row(frame, gap);
            int origin = TensorPrimitives.IndexOfMinMagnitude<float>([.. Labels.Map(static label => label.Value)]);
            Seq<Placement> thinned = labels.IsEmpty ? [] : Enumerable.Range(1, labels.Count)
                .Select(stride => toSeq(labels.Where((held, index) => held.Placed && (index - origin) % stride is 0)).Strict())
                .First(row => Placement.Spaced(row, gap));
            Seq<Placement> named = References.Choose(reference => reference.Label.Map(label => Beside(line, reference.Share, label, gap))).Filter(static held => held.Placed)
                .Fold(Seq<Placement>(), (kept, held) => kept.ForAll(prior => prior.Clears(held, gap)) ? kept.Add(held) : kept);
            Seq<Placement> row = named + thinned.Filter(held => named.ForAll(prior => prior.Clears(held, gap)));
            return row + Title.Map(title => {
                SKSize turned = Turned(title);
                return new Placement(title, turned, line.Titled(turned, gap, Stem, row));
            }).ToSeq();
        }

        internal Seq<Line> Lines(PlotFrame frame) {
            AxisLine line = new(Guide, frame);
            SKRect reach = line.Reach(Stem);
            return (Guide.Grid ? Ruled(AxisRange.Unit, AxisRange.Unit, frame.Box) : [])
                + (from whole in line.Across(Stem)
                   from half in line.Across(Stem / 2f)
                   select Ruled(whole, half, reach).Add(new Line(new Figure.Grid(Guide.Along.Cross) { Positions = Seq((line.Share, true)) }, StyleRole.Grid, reach))).IfNone([])
                + References.Map(reference => new Line(Drawn([(reference.Value, true, reference.Share)]), reference.Line.Role, frame.Box));
        }

        private Seq<Line> Ruled(AxisRange major, AxisRange minor, SKRect reach)
            => Seq((Major: true, Across: major, Role: StyleRole.Grid), (Major: false, Across: minor, Role: StyleRole.GridFine))
                .Filter(line => Ticks.Exists(tick => tick.Major == line.Major))
                .Map(line => new Line(Drawn(Ticks) with { Major = line.Major, Across = line.Across, Spacing = Spacing }, line.Role, reach));

        private Figure.Grid Drawn(Seq<(float Value, bool Major, float Share)> ticks)
            => new(Guide.Along) {
                Positions = ticks.Map(static tick => (tick.Share, tick.Major)).Strict(),
                Ticks = Guide.Axis.IsNone ? ticks.Map(static tick => new Tick(tick.Value, tick.Major)).Strict() : None,
            };

        private Placement Beside(AxisLine line, float share, LayoutNode label, float gap) {
            SKSize turned = Turned(label);
            return new Placement(label, turned, line.Beside(line.At(share), turned, gap + Stem));
        }
    }

    private static readonly View s_container = new View.Layers();

    private static PlotMargins Outside(SKRect data, SKRect reach)
        => new(Vector2.Max(Vector2.Zero, (Vector2)data.Location - (Vector2)reach.Location),
            Vector2.Max(Vector2.Zero, new Vector2(reach.Right - data.Right, reach.Bottom - data.Bottom)));

    private PlotMargins Max(PlotMargins other) => new(Vector2.Max(Start, other.Start), Vector2.Max(End, other.End));

    private PlotMargins Along(PhysicalAxis axis) => new(axis.With(Vector2.Zero, axis.Of(Start)), axis.With(Vector2.Zero, axis.Of(End)));

    private SKRect Inside(SKRect box) => SKRect.Create(box.Left + Start.X, box.Top + Start.Y, float.Max(0f, box.Width - Start.X - End.X), float.Max(0f, box.Height - Start.Y - End.Y));

    // --- [PLOTS]

    internal static LayoutNode Plot(AvailableSpace available, View.Plotted plot) => new PlotMargins(Vector2.Zero, Vector2.Zero).Plotted(available, plot);

    private LayoutNode Plotted(AvailableSpace available, View.Plotted plot) {
        LayoutNode layout = available.Layout;
        SKRect content = layout.ContentBox;
        AvailableSpace room = available with { Pass = available.Pass with { Mirrors = false } };
        (Seq<LayoutNode> generated, Seq<LayoutNode> callers) = layout.Members.Partition(static member =>
            member.Path.Last.Exists(static last => last == Slots.Grid || last == Slots.Guides));
        return available.Along == PhysicalAxis.Horizontal ? Place(content, plot.Plane.In(content), [], generated) : Measured();

        LayoutNode Place(SKRect data, PlotFrame frame, Seq<LayoutNode> front, Seq<LayoutNode> back, bool measured = false) {
            Seq<LayoutNode> members = front + Layouts.Pins(room, data, callers.Zip(plot.Views), frame.Point);
            return layout with { Data = data, Members = members + back, Children = measured ? members + back : members };
        }

        LayoutNode Measured() {
            RoleStyle tick = layout.Within(StyleRole.Tick);
            float gap = tick[LengthProperty.Gap];
            (PlotMargins reached, Seq<LaidGuide> marks, HashMap<Seq<Key>, LayoutNode> prior) = toSeq(Enumerable.Range(0, 2))
                .Fold((Reached: this, Marks: Seq<LaidGuide>(), Prior: Pathed(generated.Bind(static member => member.Members))), (pass, _) => {
                    SKRect box = pass.Reached.Inside(content);
                    PlotFrame probe = plot.Plane.In(box);
                    Seq<LaidGuide> marked = Marks(room, plot.Guides, probe, tick[LengthProperty.Spacing], gap, pass.Prior);
                    Seq<Placement> placed = marked.Bind(mark => mark.Placements(probe, gap)).Strict();
                    SKRect extent = (placed.Map(static label => label.Reach) + marked.Filter(static mark => mark.Stem > 0f).Map(mark => new AxisLine(mark.Guide, probe).Reach(mark.Stem)))
                        .Fold(box, static (held, reach) => SKRect.Union(held, reach));
                    return (pass.Reached.Max(Outside(box, extent)), marked, pass.Prior + Pathed(placed.Map(static label => label.Layout)));
                });
            SKRect data = reached.Inside(content);
            PlotFrame frame = plot.Plane.In(data);
            Seq<(LayoutNode Layout, SKRect Frame)> handles = (frame.Rectilinear ? marks.Bind(static mark => mark.Handles) : []).Map((handle, index) => (
                Layout: Built(room, Slots.Guides, new Key.Named(nameof(ReferenceLine)), new Key.Ordinal((uint)index), handle, prior), Frame: frame.Box.Standardized));
            return Place(data, frame, Contained(room, Slots.Grid, marks.Bind(mark => mark.Lines(frame)).Distinct().Map((line, index) => (
                    Layout: Built(room, Slots.Grid, new Key.Ordinal((uint)index), None, new View.Mark(line.Figure) { Style = new(line.Role) }, prior), line.Frame))),
                Contained(room, Slots.Guides, marks.Bind(mark => mark.Placements(frame, gap)).Map(static placed => (placed.Layout, placed.Frame)) + handles), measured: true);
        }
    }

    internal static Seq<LayoutNode> Shared(AvailableSpace available, Seq<LayoutNode> placed, PhysicalAxis axis, Func<int, int> line)
        => available.Along.Switch(
            (Room: available, Placed: placed, Axis: axis, Line: line),
            horizontal: static held => held.Placed,
            vertical: static held => {
                Seq<(LayoutNode Child, Option<(View.Plotted View, int Line, PlotMargins Own)> Plot)> rows = held.Placed.Map((child, index) => (child,
                    child.View.Case<View.Plotted>().Map(plot => (plot, held.Line(index), Outside(child.Data, child.ContentBox).Along(held.Axis)))));
                HashMap<int, PlotMargins> widest = rows.Choose(static row => row.Plot)
                    .Fold(HashMap<int, PlotMargins>(), static (lines, plot) => lines.AddOrUpdate(plot.Line, plot.Own.Max, plot.Own));
                return rows.Map(row => (from plot in row.Plot
                                        from shared in widest.Find(plot.Line)
                                        where shared != plot.Own
                                        select shared.Plotted(held.Room with { Layout = row.Child }, plot.View)).IfNone(row.Child));
            });

    // --- [LABELS]

    private static Seq<LaidGuide> Marks(AvailableSpace available, Seq<Guide> guides, PlotFrame frame, float spacing, float gap, HashMap<Seq<Key>, LayoutNode> earlier) {
        return guides.Map((guide, index) => (Guide: guide, Group: new Key.Ordinal((uint)index)))
            .Choose(row => from axis in row.Guide.Axis || frame.Plane.Dimension(row.Guide.Along)
                           let pixels = frame.Pixels(row.Guide.Along)
                           where pixels is > 0f and < float.PositiveInfinity
                           select Measured(row.Guide, row.Group, axis, pixels)).Strict();

        LaidGuide Measured(Guide guide, Key group, Axis axis, float pixels) {
            PhysicalAxis along = guide.Along;
            Seq<LayoutNode> captions = (guide.Title.ToSeq() + (from name in axis.Name from unit in axis.Unit select $"{name} ({unit})").ToSeq() + axis.Name.ToSeq() + axis.Unit.ToSeq())
                .Map(text => Text(text, TypeRole.Label, new(StyleRole.Caption), along.Map(horizontal: 0f, vertical: -90f), new Key.Named(nameof(Guide.Title)))).Strict();
            Option<LayoutNode> title = (captions.Find(caption => along.Of(Turned(caption)) <= along.Of(frame.Box.Size))
                || toSeq(captions.OrderBy(caption => along.Of(Turned(caption)))).Head).Filter(static caption => caption.Intrinsic.Width > 0f);
            return Fitted(spacing / pixels);

            LaidGuide Fitted(float least) {
                Func<float, string> format = guide.Format.IfNone(() => axis.Formatter(available.Pass.Format, least));
                Seq<(float Value, bool Major, float Share)> ticks = toSeq(axis.Placed(guide.Ticks, least).OrderBy(static tick => tick.Share)).Strict();
                LaidGuide marked = new(guide, axis, guide.Stem.Map(available.Layout.Cascade.Theme.Points).IfNone(0f), guide.Ticks.IsNone ? Some(spacing) : None, ticks,
                    ticks.Filter(static tick => tick.Major && Shown(tick.Share)).Choose(tick => Label(format(tick.Value), [], new Key.Ordinal(BitConverter.SingleToUInt32Bits(tick.Value)))
                        .Map(layout => (tick.Value, tick.Share, layout))).Strict(),
                    guide.References.Map(static (line, index) => (Line: line, Index: index)).Choose(held => held.Line.Value.Map(value => (held.Line, Value: value, Share: axis.Fraction(value),
                        Label: Label(held.Line.Label.IfNone(() => format(value)), [StyleState.Chosen], new Key.Ordinal((uint)held.Index).Under(new Key.Named(nameof(Guide.References)))))))
                        .Filter(static reference => Shown(reference.Share)).Strict(), title);
                float needed = (marked.Labels.Map(label => Extent(Turned(label.Layout))).Max(0f) + gap) / pixels;
                return guide.Ticks.IsNone && needed > least && !Placement.Spaced(marked.Row(frame, gap), gap) ? Fitted(needed) : marked;
            }

            float Extent(SKSize label) => frame.Plane is PlotPlane.Polar ? float.Max(label.Width, label.Height) : along.Of(label);

            static bool Shown(float share) => share is >= 0f and <= 1f;

            Option<LayoutNode> Label(string text, HashSet<StyleState> states, Key key)
                => Some(text).Filter(static written => !string.IsNullOrWhiteSpace(written))
                    .Map(written => Text(written, TypeRole.Note, new(StyleRole.Tick) { States = states }, guide.Angle, key));

            LayoutNode Text(string text, TypeRole type, ElementStyle style, float degrees, Key key)
                => Built(available, Slots.Guides, group, key, new View.Text(text) {
                    Role = type,
                    MaxLines = 1,
                    Style = style with { Transform = Some(degrees).Filter(static turn => turn is not 0f).Map(static turn => SKMatrix.CreateRotationDegrees(turn)) },
                }, earlier);
        }
    }

    private static SKSize Turned(LayoutNode text) => text.View.Style.Transform.Map(turn => turn.MapRect(SKRect.Create(text.Intrinsic)).Size).IfNone(text.Intrinsic);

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
