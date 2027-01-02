using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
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
    public ReferenceLine(Bound<float> bound) => (Value, Bound) = (bound.Value, Some(bound));

    internal Option<View> Handle(PlotPlane.Track track)
        => from bound in Bound.Filter(static held => held.Settable)
           from value in Value
           select (View)new View.Plotted(track, new Positioned(track.Along.With(Vector2.Zero, value), new View.Layers {
               Key = bound.Key,
               Style = s_handle,
               Behavior = Behavior.None with { Interaction = Some<Interaction>(new Interaction.Drag<float>(bound, Grips.Along(track.Along, Lens.identity<float>()).Grasped())) },
               Accessibility = new AccessibilityProperties {
                   Role = AccessibilityRole.Slider,
                   Label = Label || Some(bound.Name),
               }.Describing(bound),
           }) { Span = track.Along.Cross.With(Vector2.Zero, 1f) });
}

public sealed record AxisGuide(PhysicalAxis Along) {
    public Fraction Edge { get; init; } = Fraction.MinValue;
    public Option<Axis> Axis { get; init; }
    public Option<string> Title { get; init; }
    public Option<Func<float, string>> Format { get; init; }
    public Option<Seq<Tick>> Ticks { get; init; }
    public Seq<ReferenceLine> References { get; init; }
    public Option<StyleLength> Stem { get; init; }
    public bool Grid { get; init; } = true;
    public float Angle { get; init; }

    public static AxisGuide Secondary(PhysicalAxis along, Axis axis) => new(along) { Axis = axis, Edge = Fraction.MaxValue, Grid = false };
}

public sealed record ColorAxis(Axis Axis, ColorRamp Ramp) {
    public Option<Bound<AxisRange>> Filter { get; init; }

    public Option<AxisRange> Window => Filter.Bind(static filter => filter.Value);
    public StyleSheet Rules => new(HashMap((StyleRole.Series, ViewStyle.Empty with { Scale = Ramp })));

    public bool Shows(double value) => Window.ForAll(range => Axis.Contains(range, (float)value));
    public DataSeries Placed(DataSeries series) => series with { Value = series.Value.Map(value => (double)Axis.Fraction((float)value)) };
}

public sealed record LegendEntry(Key Key, string Label) {
    public Figure Figure { get; init; } = new Figure.Region();
    public Option<StyleRole> Role { get; init; }
    public Option<ColorValue> Color { get; init; }
    public Option<double> Value { get; init; }
}

public sealed record Legend(params Seq<LegendEntry> Entries) : View.Component {
    private static readonly Figure s_line = new Figure.Path([new Vector2(0f, 0.5f), new Vector2(1f, 0.5f)]);
    private static readonly Figure s_area = new Figure.Region();

    private static readonly Func<PhysicalAxis, Grips<AxisRange>> s_filter = memo(static (PhysicalAxis along) => Grips.Fixed(AxisRange.Ends.Map(end =>
        Lens<AxisRange, Vector2>.New(range => along.With(new Vector2(0.5f), end.Get(range)), to => range => end.Set(along.Of(to), range))).Strict()));

    private static readonly Mark s_strip = new(s_area) { Style = StyleRole.Well };

    public Option<Bound<Selection>> Shown { get; init; }
    public Option<ColorAxis> Color { get; init; }
    public PhysicalAxis Along { get; init; } = PhysicalAxis.Vertical;
    public Option<PhysicalAxis> RampAxis { get; init; }

    public Selection Visible => Shown.Bind(static shown => shown.Value).IfNone(() => new Selection.Many(Entries.Map(static entry => entry.Key).Distinct().Strict()));

    public override View Build(BuildContext context) {
        PhysicalAxis axis = RampAxis.IfNone(Along);
        return (Color.Map(color => Ramp(color, axis)).ToSeq() + Entries.Head.Map(_ => Swatches(Visible)).ToSeq()) switch {
            [var only] => only,
            var parts => new Flex(axis.Cross, parts),
        };
    }

    private View Swatches(Selection visible) {
        HashSet<Key> selected = toHashSet(visible.Ordered);
        return new Scroll(Along, new Flex(Along, Entries.Map((entry, ordinal) => (View)new Flex(PhysicalAxis.Horizontal,
            new Plotted(PlotPlane.Cartesian.Unit, new Mark(entry.Figure switch {
                Figure.Points points => new Figure.Points([new Vector2(0.5f)]) { Marker = points.Marker },
                Figure.Curve { Fill.IsSome: true } or Figure.Path { Closed: true } or Figure.Region or Figure.Bars or Figure.Box or Figure.Field => s_area,
                Figure.Path or Figure.Curve or Figure.Grid or Figure.Label => s_line,
            }) {
                Style = new(entry.Role | Some(StyleRole.Series)) { Series = new DataSeries((uint)ordinal) { Color = entry.Color, Value = entry.Value } },
            }) {
                Style = new(StyleRole.Legend) { States = selected.Contains(entry.Key) ? [] : [StyleState.Muted] },
            },
            new Text(entry.Label) { Role = TypeRole.Label }) {
            Key = entry.Key,
            Style = StyleRole.ListRow,
            Baseline = Baseline.Cap,
            Accessibility = new() { Role = AccessibilityRole.Group, Label = entry.Label },
        }))) {
            Style = StyleRole.Panel,
            Behavior = Behavior.None with {
                Interaction = Shown.Filter(static shown => shown.Settable).Map(shown =>
                    (Interaction)new Interaction.Choose(Entries.Map(static entry => entry.Key).Strict(), shown with { Value = visible }) { Toggles = true }),
            },
        }.Stretched(Along);
    }

    private static View Ramp(ColorAxis color, PhysicalAxis along) {
        PlotPlane.Track plane = new(along, color.Axis);
        GradientShape.Linear direction = new(along.Map(horizontal: 0f, vertical: -90f));
        return new Plotted(plane, color.Filter.Match(
            Some: filter => new Interaction.Drag<AxisRange>(filter, s_filter(along)).Drawn(plane, s_strip),
            None: static () => s_strip)) {
            Guides = [new AxisGuide(along)],
            Style = new(StyleRole.Legend) {
                Rules = new(HashMap((StyleRole.Well, ViewStyle.Unpainted with { Fills = Seq<Paint>(new Paint.Gradient(color.Ramp, direction)) }))),
            },
        }.Stretched(along);
    }
}

internal sealed record PlotMargins(Vector2 Start, Vector2 End) {
    private readonly record struct Line(Figure.Grid Figure, StyleRole Role, SKRect Frame);

    private readonly record struct Placement(LayoutNode Layout, SKRect Frame, SKRect Reach) {
        internal Placement(LayoutNode layout, SKSize turned, Vector2 center) : this(layout, Centered(center, layout.Intrinsic), Centered(center, turned)) { }

        internal bool Placed => Figure.Placeable(Reach.Location);

        internal bool Clears(Placement other, float gap) => !SKRect.Inflate(Reach, gap, gap).IntersectsWith(other.Reach);

        internal static bool Spaced(Seq<Placement> row, float gap)
            => row.Count <= 1 || row.Zip(row.Count > 2 ? row.Tail.Add(row[0]) : row.Tail).ForAll(pair => pair.First.Clears(pair.Second, gap));

        private static SKRect Centered(Vector2 center, SKSize size) => SKRect.Create(center.X - size.Width / 2f, center.Y - size.Height / 2f, size.Width, size.Height);
    }

    private sealed record LaidGuide(AxisGuide Guide, Axis Axis, PlotFrame Frame, float Gap, float Stem, Option<float> Spacing, Seq<(float Value, bool Major, float Share)> Ticks,
        Seq<(float Value, float Share, LayoutNode Layout)> Labels, Seq<(ReferenceLine Line, float Value, float Share, Option<LayoutNode> Label)> References, Option<LayoutNode> Title) {
        internal Seq<View> Handles => References.Choose(reference => reference.Line.Handle(new PlotPlane.Track(Guide.Along, Axis)));

        internal SKRect Reach
            => Polar ? SKRect.Inflate(Frame.Box, Stem, Stem) : SKRect.Union(Frame.Box, SKRect.Create(Beside(At(0.5f), SKSize.Empty, Stem), SKSize.Empty));

        internal Seq<Placement> Row => Labels.Map(label => Placed(label.Share, label.Layout)).Strict();

        internal Seq<Placement> Placements {
            get {
                Seq<Placement> labels = Row;
                int origin = TensorPrimitives.IndexOfMinMagnitude<float>([.. Labels.Map(static label => label.Value)]);
                Seq<Placement> thinned = labels.IsEmpty ? [] : Enumerable.Range(1, labels.Count)
                    .Select(stride => toSeq(Enumerable.InfiniteSequence(origin % stride, stride).TakeWhile(index => index < labels.Count)
                        .Select(index => labels[index]).Where(static held => held.Placed)).Strict())
                    .First(row => Placement.Spaced(row, Gap));
                Seq<Placement> named = References.Choose(reference => reference.Label.Map(label => Placed(reference.Share, label))).Filter(static held => held.Placed)
                    .Fold(Seq<Placement>(), (kept, held) => kept.ForAll(prior => prior.Clears(held, Gap)) ? kept.Add(held) : kept);
                Seq<Placement> row = named + thinned.Filter(held => named.ForAll(prior => prior.Clears(held, Gap)));
                return row + (from title in Title let size = Turned(title) select new Placement(title, size, Titled(size, row))).ToSeq();
            }
        }

        private bool Polar => Frame.Plane is PlotPlane.Polar;
        private bool Radial => Polar && Guide.Along == PhysicalAxis.Horizontal;
        private bool Outward => Polar || (float)Guide.Edge > 0.5f;
        private float Share => Radial && Guide.Edge == Fraction.MinValue ? 1f : (float)Guide.Edge;
        private Vector2 Center => new(Frame.Box.MidX, Frame.Box.MidY);

        // --- [LINES]

        internal Seq<Line> Lines {
            get {
                Figure.Grid grid = Drawn(Ticks) with { Spacing = Spacing };
                Seq<(bool Major, StyleRole Role)> rules = Seq((Major: true, Role: StyleRole.Grid), (Major: false, Role: StyleRole.GridFine))
                    .Filter(line => Ticks.Exists(tick => tick.Major == line.Major)).Strict();
                return (Guide.Grid ? rules.Map(rule => new Line(grid with { Major = rule.Major }, rule.Role, Frame.Box)) : [])
                    + (from whole in Across(Stem)
                       from half in Across(Stem / 2f)
                       select rules.Map(rule => new Line(grid with { Major = rule.Major, Across = rule.Major ? whole : half }, rule.Role, Reach))
                           .Add(new Line(new Figure.Grid(Guide.Along.Cross) { Positions = Seq((Share, true)) }, StyleRole.Grid, Reach))).IfNone([])
                    + References.Map(reference => new Line(Drawn([(reference.Value, true, reference.Share)]), reference.Line.Role, Frame.Box));

                Option<AxisRange> Across(float stem) => AxisRange.Validated(Share, Share + (Outward ? stem : -stem) / Frame.Pixels(Guide.Along.Cross)).ToOption();
            }
        }

        private Figure.Grid Drawn(Seq<(float Value, bool Major, float Share)> ticks)
            => new(Guide.Along) {
                Positions = ticks.Map(static tick => (tick.Share, tick.Major)).Strict(),
                Ticks = Guide.Axis.IsNone ? ticks.Map(static tick => new Tick(tick.Value, tick.Major)).Strict() : None,
            };

        // --- [PLACEMENT]

        private SKPoint At(float share) => Frame.Projected(Guide.Along.With(new Vector2(Share), share));

        private Placement Placed(float share, LayoutNode label) {
            SKSize size = Turned(label);
            return new(label, size, Beside(At(share), size, Gap + Stem));
        }

        private Vector2 Beside(SKPoint at, SKSize size, float clear) {
            (PhysicalAxis cross, SKRect box) = (Guide.Along.Cross, Frame.Box);
            int sign = Frame.Sign(cross);
            return Polar ? Beyond(at, Radial ? Ray(at) : Perpendicular(Ray(At(1f))), size, clear)
                : Beyond(cross.With(at, cross.Of(box.Location) + (sign < 0 ? 1f - Share : Share) * cross.Of(box.Size)),
                    cross.With(Vector2.Zero, Outward ? sign : -sign), size, clear);

            static Vector2 Perpendicular(Vector2 ray) => new(ray.Y, -ray.X);
        }

        private Vector2 Titled(SKSize size, Seq<Placement> row) {
            PhysicalAxis cross = Guide.Along.Cross;
            return Radial ? Beyond(new Vector2(Center.X, row.Map(static held => held.Reach.Top).Min(Reach.Top)), -Vector2.UnitY, size, Gap)
                : Polar ? Beyond(At(1f), Ray(At(1f)), size, 2f * Gap)
                : Beside(Guide.Along.With(Vector2.Zero, Guide.Along.Of(Center)), size, Stem + 2f * Gap + row.Map(held => cross.Of(held.Reach.Size)).Max(0f));
        }

        private Vector2 Ray(Vector2 at) => at == Center ? Vector2.UnitX : Vector2.Normalize(at - Center);

        private static Vector2 Beyond(Vector2 from, Vector2 toward, SKSize size, float clear)
            => from + toward * (clear + Vector2.Dot(Vector2.Abs(toward) / 2f, new Vector2(size.Width, size.Height)));
    }

    private static readonly View s_container = new View.Layers();

    private static LayoutNode Built(AvailableSpace available, Key layer, Key group, Option<Key> key, View node, HashMap<Seq<Key>, LayoutNode> earlier) {
        Seq<Key> path = available.Layout.Path.Add(layer).Add(key.Map(held => held.Under(group)).IfNone(group));
        return Layouts.Built(available.Pass, available.Layout.Inner, path, node, earlier.Find(path) || available.Pass.Prior.Find(path));
    }

    // --- [PLOTS]

    internal static LayoutNode Plot(AvailableSpace available, View.Plotted plot) => new PlotMargins(Vector2.Zero, Vector2.Zero).Plotted(available, plot);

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
                    Seq<Placement> placed = marked.Bind(static mark => mark.Placements).Strict();
                    SKRect extent = (placed.Map(static label => label.Reach) + marked.Filter(static mark => mark.Stem > 0f).Map(static mark => mark.Reach))
                        .Fold(box, static (held, reach) => SKRect.Union(held, reach));
                    return (pass.Reached.Max(Outside(box, extent)), marked, pass.Prior + Pathed(placed.Map(static label => label.Layout)));
                });
            SKRect data = reached.Inside(content);
            PlotFrame frame = plot.Plane.In(data);
            Seq<LaidGuide> laid = marks.Map(mark => mark with { Frame = frame }).Strict();
            Seq<(LayoutNode Layout, SKRect Frame)> handles = (frame.Rectilinear ? laid.Bind(static mark => mark.Handles) : []).Map((handle, index) => (
                Layout: Built(room, Slots.Guides, new Key.Named(nameof(ReferenceLine)), new Key.Ordinal((uint)index), handle, prior), Frame: frame.Box.Standardized));
            return Place(data, frame, Contained(room, Slots.Grid, laid.Bind(static mark => mark.Lines).Distinct().Map((line, index) => (
                    Layout: Built(room, Slots.Grid, new Key.Ordinal((uint)index), None, new View.Mark(line.Figure) { Style = new(line.Role) }, prior), line.Frame))),
                Contained(room, Slots.Guides, laid.Bind(static mark => mark.Placements).Map(static placed => (placed.Layout, placed.Frame)) + handles), measured: true);
        }
    }

    private PlotMargins Max(PlotMargins other) => new(Vector2.Max(Start, other.Start), Vector2.Max(End, other.End));
    private PlotMargins Along(PhysicalAxis axis) => new(axis.With(Vector2.Zero, axis.Of(Start)), axis.With(Vector2.Zero, axis.Of(End)));
    private SKRect Inside(SKRect box) => SKRect.Create(box.Left + Start.X, box.Top + Start.Y, float.Max(0f, box.Width - Start.X - End.X), float.Max(0f, box.Height - Start.Y - End.Y));

    private static PlotMargins Outside(SKRect data, SKRect reach)
        => new(Vector2.Max(Vector2.Zero, (Vector2)data.Location - (Vector2)reach.Location),
            Vector2.Max(Vector2.Zero, new Vector2(reach.Right - data.Right, reach.Bottom - data.Bottom)));

    private static HashMap<Seq<Key>, LayoutNode> Pathed(Seq<LayoutNode> layouts) => toHashMap(layouts.Map(static layout => (layout.Path, layout)));

    private static Seq<LayoutNode> Contained(AvailableSpace available, Key layer, Seq<(LayoutNode Layout, SKRect Frame)> placed)
        => placed.Map(held => Layouts.Framed(available.Pass, held.Layout, SKRect.Create(held.Frame.Location - available.Layout.ContentBox.Location, held.Frame.Size))).Match(
            Empty: static () => Seq<LayoutNode>(),
            Seq: children => [new LayoutNode.Box(available.Layout.Inner) {
                Path = available.Layout.Path.Add(layer),
                View = s_container,
                Cascade = available.Layout.Inner,
                Frame = available.Layout.ContentBox,
                Members = children,
                Children = children,
            }]);

    // --- [LABELS]

    private static Seq<LaidGuide> Marks(AvailableSpace available, Seq<AxisGuide> guides, PlotFrame frame, float spacing, float gap, HashMap<Seq<Key>, LayoutNode> earlier) {
        return guides.Map((guide, index) => (Guide: guide, Group: new Key.Ordinal((uint)index)))
            .Choose(row => from stated in row.Guide.Axis || frame.Plane.Dimension(row.Guide.Along)
                           let axis = stated.In(available.Pass.Format.Culture)
                           let pixels = frame.Pixels(row.Guide.Along)
                           where pixels is > 0f and < float.PositiveInfinity
                           select Measured(row.Guide, row.Group, axis, pixels)).Strict();

        LaidGuide Measured(AxisGuide guide, Key group, Axis axis, float pixels) {
            PhysicalAxis along = guide.Along;
            Seq<LayoutNode> captions = (guide.Title.ToSeq() + (from name in axis.Name from unit in axis.Unit select $"{name} ({unit})").ToSeq() + axis.Name.ToSeq() + axis.Unit.ToSeq())
                .Map(text => Text(text, TypeRole.Label, new(StyleRole.Caption), along.Map(horizontal: 0f, vertical: -90f), new Key.Named(nameof(AxisGuide.Title))));
            Option<LayoutNode> title = (captions.Find(caption => along.Of(Turned(caption)) <= along.Of(frame.Box.Size))
                || toSeq(captions.OrderBy(caption => along.Of(Turned(caption)))).Head).Filter(static caption => caption.Intrinsic.Width > 0f);
            return Fitted(spacing / pixels);

            LaidGuide Fitted(float least) {
                Func<float, string> format = guide.Format.IfNone(() => axis.Formatter(available.Pass.Format, least));
                Seq<(float Value, bool Major, float Share)> ticks = toSeq(axis.Placed(guide.Ticks, least).OrderBy(static tick => tick.Share)).Strict();
                LaidGuide marked = new(guide, axis, frame, gap, guide.Stem.Map(available.Layout.Cascade.Theme.Points).IfNone(0f), guide.Ticks.IsNone ? Some(spacing) : None, ticks,
                    ticks.Filter(static tick => tick.Major && Shown(tick.Share)).Choose(tick => Label(format(tick.Value), [], new Key.Ordinal(BitConverter.SingleToUInt32Bits(tick.Value)))
                        .Map(layout => (tick.Value, tick.Share, layout))).Strict(),
                    guide.References.Map(static (line, index) => (Line: line, Index: index)).Choose(held => held.Line.Value.Map(value => (held.Line, Value: value, Share: axis.Fraction(value),
                        Label: Label(held.Line.Label.IfNone(() => format(value)), [StyleState.Chosen], new Key.Ordinal((uint)held.Index).Under(new Key.Named(nameof(AxisGuide.References)))))))
                        .Filter(static reference => Shown(reference.Share)).Strict(), title);
                float needed = (marked.Labels.Map(label => Extent(Turned(label.Layout))).Max(0f) + gap) / pixels;
                return guide.Ticks.IsNone && needed > least && !Placement.Spaced(marked.Row, gap) ? Fitted(needed) : marked;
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
}
