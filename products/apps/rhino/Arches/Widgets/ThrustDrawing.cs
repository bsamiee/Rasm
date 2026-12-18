using System.Drawing;
using System.Numerics;
using Arches.Masonry;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Geometry;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using Rhino.Display;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace Arches.Widgets;

internal static class ThrustDrawing {
    private static readonly Key s_joint = new Key.Named(nameof(SelectedBed));
    private static readonly Key s_sweep = new Key.Named(nameof(Swept));
    private static readonly MotionCycle s_arrival = MotionCycle.Validated(NodaTime.Duration.FromMilliseconds(880d), repetitions: 1).ThrowIfFail();

    private static readonly ColorBinding s_ink = GuideDrawing.Ink;
    private static readonly ColorBinding s_paper = GuideDrawing.Ground;
    private static (Color Light, Color Dark) Colors(BedPressure pressure) => pressure switch {
        BedPressure.Central => (Color.FromArgb(23, 83, 144), Color.FromArgb(115, 190, 250)),
        BedPressure.Eccentric or BedPressure.Edge => (Color.FromArgb(139, 78, 15), Color.FromArgb(245, 183, 83)),
        BedPressure.Departure => (Color.FromArgb(151, 44, 33), Color.FromArgb(255, 120, 102)),
    };

    private static readonly ColorBinding s_compression = Tone(BedPressure.Central);
    private static readonly ColorBinding s_eccentric = Tone(BedPressure.Eccentric);
    private static readonly ColorBinding s_departure = Tone(BedPressure.Departure);

    private static ColorBinding Tone(BedPressure pressure) {
        (Color light, Color dark) = Colors(pressure);
        return GuideDrawing.Visible(new ColorBinding.Pair(Paint(light), Paint(dark)), 4.5d);
    }

    private static ColorBinding.Set Paint(Color rgb) => new(new Unicolour(ColourSpace.Rgb255, rgb.R, rgb.G, rgb.B));

    private static ColorBinding Fade(ColorBinding color, double alpha) => color.With(new ColorModifier.Adjust(ColorChannel.Alpha, alpha));

    internal static ColorBinding Ink(BedPressure pressure) => pressure switch {
        BedPressure.Central => s_compression,
        BedPressure.Eccentric or BedPressure.Edge => s_eccentric,
        BedPressure.Departure => s_departure,
    };

    internal static Color WireColor(BedPressure pressure, Color background) {
        (Color light, Color dark) = Colors(pressure);
        Color ink = background.GetBrightness() < 0.5f ? dark : light;
        const double share = 0.49d;
        return Color.FromArgb((int)double.Lerp(background.R, ink.R, share),
            (int)double.Lerp(background.G, ink.G, share), (int)double.Lerp(background.B, ink.B, share));
    }

    private static readonly WidgetStyle s_section = new() {
        Stroke = Some<WidgetPaint>(s_compression), Halo = Some<WidgetPaint>(Fade(s_paper, 0.86d)), HaloWidth = 0.85d,
        Width = Some<Scalar>(2.45d), Depth = WidgetDepth.XRay, OccludedOpacity = 0.58d, OccludedDash = (2.5d, 3.5d), Reveal = WidgetReveal.Always,
    };

    private static readonly WidgetStyle s_chart = s_section with { Depth = WidgetDepth.Overlay, HaloWidth = 0d, OccludedOpacity = 1d, OccludedDash = None };

    private static readonly ICache<(Standing Standing, Arch Arch, int Bay, Option<Guid> Owner), Widget> s_sections =
        new ConcurrentLruBuilder<(Standing, Arch, int, Option<Guid>), Widget>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    private static readonly ICache<(Standing Standing, double Span, int Bay, bool Row, SolvedTheme Theme), (Seq<Readout> Captions, double Width)> s_captions =
        new ConcurrentLruBuilder<(Standing, double, int, bool, SolvedTheme), (Seq<Readout>, double)>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    internal static Option<(int Bay, int Bed)> SelectedBed(Option<Key> hovered, Guid owner) => hovered.Bind(key => key switch {
        Key.Path { Segments: [.., var scope, var target, Key.Ordinal { Index: <= int.MaxValue and var bay }, Key.Ordinal { Index: <= int.MaxValue and var bed }] }
            when scope == s_joint && target == Owner(owner) => Some(((int)bay, (int)bed)),
        _ => None,
    });

    private static Key Owner(Guid owner) => new Key.Named(owner.ToString("N"));

    internal static Key BedKey(Guid owner, int bay, int bed) => new Key.Path([s_joint, Owner(owner), new Key.Ordinal((uint)bay), new Key.Ordinal((uint)bed)]);

    private static WidgetPart Stroke(Primitive path, WidgetStyle style) => new(path) { Role = WidgetRole.Trace, Style = style };

    private static Primitive.Path Path(Arch arch, Seq<Complex> points) => new(points.Map(at => (ScalarPoint)arch.At(at)).Strict());

    internal static string Status(Standing standing) => standing.Limiting switch {
        BedPressure.Central => "Compression in the middle third",
        BedPressure.Eccentric => "Compression outside the middle third",
        BedPressure.Edge => "Resultant near a bed edge",
        BedPressure.Departure when standing.Beds.Exists(static bed => bed.Governing.Normal < 0d) => "Trial needs tension across a bed",
        BedPressure.Departure when standing.Beds.Exists(static bed => bed.Governing.Normal == 0d) => "Trial has no compression across a bed",
        BedPressure.Departure => "Trial crosses outside a bed",
    };

    private static string Basis(Standing standing, bool row) => (standing.IncludesFill, row) switch {
        (true, true) => "ring and fill weight per bay",
        (true, false) => "ring and fill weight",
        (false, true) => "ring weight per bay",
        (false, false) => "ring weight",
    };

    private static string Push(Standing standing, QuantityFormat format) => $"Span thrust {Percent(standing.Push, format)}";

    private static string Percent(double share, QuantityFormat format) => format.Write(Scale.Percent.Notation, share);

    internal static Readout ContactReadout(double normal, double clearance, double eccentricity) {
        Readout distance = Readout.Length(double.Abs(clearance));
        string edge = eccentricity < 0d ? "intrados" : "extrados";
        return (normal, clearance) switch {
            (< 0d, _) => "Tension required across bed",
            (0d, _) => "No compression across bed",
            (_, < 0d) => Readout.Of($"{distance} beyond {edge}"),
            _ => Readout.Of($"{distance} to {edge}"),
        };
    }

    private static Readout Caption(Standing.Bed bed, Standing standing, Arch arch, int bay, bool row, QuantityFormat format) {
        JointThrust joint = bed.Governing;
        string name = bed.Name(format.Culture);
        string address = row ? string.Create(format.Culture, $"Bay {bay + 1} · {name}") : name;
        Readout magnitude = Readout.Of(Complex.Abs(joint.Force) / standing.Weight, Scale.Percent.Notation);
        return Readout.Of($"{address}  {magnitude} of weight\n{ContactReadout(joint.Normal, joint.EdgeClearance * arch.Length, joint.Eccentricity)}");
    }

    private static Readout Summary(Standing standing, QuantityFormat format, Arch bay, bool row, Option<Standing> previous = default) {
        string factor = standing.SafetyFactor is double.PositiveInfinity ? "∞" : standing.SafetyFactor.ToString("0.00", format.Culture);
        string friction = standing.Line.RequiredFriction.ToString("0.00", format.Culture);
        string scope = string.Join(" · ", Seq("Fixed abutments", standing.Mortared ? "Weightless mortar" : "Dry beds")
            + (Standing.HasOutOfPlaneGravity(bay) ? Seq("Projected gravity") : []));
        string status = Status(standing);
        string force = Push(standing, format);
        string chosen = previous.Filter(old => old.Stands && double.IsFinite(old.Push) && Push(old, format) != force)
            .Map(old => $"{force} · Was {Percent(old.Push, format)}").IfNone(force);
        string range = standing.PushRange.Map(bounds => bounds.Greatest.Match(
            Some: high => $"{Percent(bounds.Least, format)}–{Percent(high, format)}",
            None: () => $"{Percent(bounds.Least, format)} and up")).IfNone(string.Empty);
        return standing.Stands
            ? $"Geometric factor {factor} · {status}\n{chosen} · Ring range {range} of {Basis(standing, row)}\n{scope} · Required friction {friction}"
            : $"No compression line fits the ring\nGeometric factor {factor} · {status}\n{scope}";
    }

    internal static Widget Unavailable(Arch arch, Error error) => Notice(arch, Standing.Unavailable(arch, error), s_departure);

    internal static Widget Preview(Arch arch) => Monoid.combine(arch.Stood.Map((bay, index) => Request(bay, held =>
        Section(held, bay, index, None, None) + (held.Stands ? Widget.Empty : Notice(bay, Status(held), s_departure)))));

    private static Widget Request(Arch bay, Func<Standing, Widget> draw)
        => Standing.Known(bay).Match(
            Some: result => result.Match(Succ: draw, Fail: error => Unavailable(bay, error)),
            None: () => Standing.Prepare(bay) + Notice(bay, "Calculating thrust", s_ink));

    internal static Widget Draw(ArchState arch, WidgetState<ArchState> state, bool chart, bool comparing) {
        Seq<Arch> bays = arch.Arch.Stood;
        Seq<Arch> before = comparing && arch.Arch != arch.Placed ? arch.Placed.Stood : [];
        Option<(int Bay, int Bed)> picked = SelectedBed(state.Hovered, arch.Owner);
        bool primary = arch.Owner == state.Value.Owner;
        Option<int> edited = primary ? ArchParts.HoveredBed(state) : None;
        Option<int> selectedBed = picked.Map(static held => held.Bed) | edited;
        int selectedBay = picked.Map(static held => held.Bay).Filter(index => index < bays.Count)
            .IfNone(() => chart && primary && bays.Count > 1 && edited.IsNone ? NearestBay(state, bays) : 0);
        return Monoid.combine(bays.Map((bay, index) => Request(bay, held => DrawBay(bay, index, held))))
            + Monoid.combine(before.Map(Standing.Prepare));

        Widget DrawBay(Arch bay, int index, Standing standing) {
            Option<Arch> oldBay = before.At(index);
            Option<Standing> previous = oldBay.Bind(Standing.Known).Bind(static result => result.ToOption()).Filter(static held => held.Stands);
            Widget past = (from old in oldBay from result in previous select Stroke(Path(old, result.Line.Polygon.Vertices), s_section with {
                Stroke = Some<WidgetPaint>(s_ink), Width = Some<Scalar>(1d), Dash = (3d, 4d), Opacity = Some<Scalar>(0.48d), HaloWidth = 0d,
            })).Map(static part => (Widget)part).IfNone(Widget.Empty);
            Widget line = Section(standing, bay, index, index == selectedBay ? selectedBed : None, arch.Thrust ? Some(arch.Owner) : None);
            Key arrival = new Key.Path([s_sweep, Owner(arch.Owner), new Key.Ordinal((uint)index), new Key.Named(standing.Stands ? "Compression" : "Departure")]);
            Option<Fraction> phase = arch.Thrust ? state.Sampled(arrival, s_arrival) : None;
            Widget swept = phase.Filter(_ => arch.Relatives.IsNone && !state.Held).Map(at => Arrived(standing, bay, (float)at)).IfNone(Widget.Empty);
            Widget graphics = index == selectedBay ? state.Theme.Map(theme => {
                Readout summary = Summary(standing, theme.Host.Format, bay, bays.Count > 1, previous);
                return chart && primary ? Diagram(standing, bay, arch.Owner, index, bays.Count > 1, selectedBed, state, theme, summary)
                    : Notice(bay, summary, Ink(standing.Limiting));
            }).IfNone(() => Notice(bay, Status(standing), Ink(standing.Limiting)))
                : standing.Stands ? Widget.Empty : Notice(bay, Status(standing), s_departure);
            return past + line + swept + graphics;
        }
    }

    private static int NearestBay(WidgetState<ArchState> state, Seq<Arch> bays)
        => ArchDetail.InViewport(state, viewport => state.PointerIn(viewport.Id).Map(pointer => bays
            .Map((bay, index) => (Index: index, At: viewport.WorldToClient(bay.Top)))
            .Filter(static bay => bay.At.IsValid)
            .Fold((Index: 0, Distance: double.PositiveInfinity), (nearest, bay) => {
                double distance = bay.At.DistanceTo(pointer);
                return distance < nearest.Distance ? (bay.Index, distance) : nearest;
            }).Index).IfNone(0), 0);

    private static Widget Section(Standing standing, Arch arch, int bay, Option<int> current, Option<Guid> owner)
        => s_sections.GetOrAdd((standing, arch, bay, owner), static key => DrawSection(key.Standing, key.Arch, key.Bay, key.Owner))
            + current.Bind(standing.AtBed).Map(bed => Witness(arch, bed, 1d)).IfNone(Widget.Empty);

    private static Widget DrawSection(Standing standing, Arch arch, int bay, Option<Guid> owner) {
        (Seq<Complex> inside, Seq<Complex> outside) = standing.Band;
        WidgetPart ribbon = Stroke(Path(arch, inside + outside.Rev()) with { Closed = true }, s_section with {
            Width = Some<Scalar>(0d), HaloWidth = 0d, Fill = WidgetStyleSheet.Tint(s_compression, 0.17d),
        });
        WidgetPart edges = new(Path(arch, inside), Path(arch, outside)) {
            Role = WidgetRole.Trace,
            Style = s_section with { Width = Some<Scalar>(0.8d), Dash = (2d, 3d), Opacity = Some<Scalar>(0.78d), HaloWidth = 0d },
        };
        WidgetPart shell = new(new Primitive.Path(arch.Contour.Map(static point => (ScalarPoint)point)) { Closed = true }) {
            Role = WidgetRole.Trace,
            Style = s_section with { Stroke = Some<WidgetPaint>(s_ink), Width = Some<Scalar>(1.05d), Opacity = Some<Scalar>(0.58d), HaloWidth = 0d },
        };
        WidgetPart scale = WidgetPart.Anchored(arch.Top);
        Scalar depth = new Scalar.PointAt(scale);
        Scalar weight = (arch.Section.Map(section => Complex.Abs(section.Across(1d).Span) * arch.Length).IfNone(0d) / (9d * depth))
            .Min(2.55d).Max(1.45d);
        Seq<WidgetPart> trace = standing.Traces.Map(span => Stroke(Path(arch, span.Points), s_section with {
            Stroke = Some<WidgetPaint>(Ink(span.Pressure)), Width = Some(weight), Dash = Broken(span.Pressure),
        }));
        Seq<WidgetPart> marks = standing.Beds.Choose(bed => {
            bool visible = bed.IsBearing || bed.Pressure is BedPressure.Edge or BedPressure.Departure;
            return visible || owner.IsSome ? Some(new WidgetPart(new Primitive.Path(arch.At(Contact(bed.Governing)))) {
                Role = WidgetRole.Modified,
                HoverInstance = owner.Map(target => BedKey(target, bay, bed.Ordinal)),
                Style = MarkerStyle(bed.Pressure, bed.IsBearing, 0d, s_section) with {
                    Opacity = Some<Scalar>(visible ? 1d : 0.72d), Extent = Some<Scalar>(visible ? 5.4d : 2.6d),
                },
                Tooltip = owner.Map(static _ => "Hold D for bed detail"),
            }) : None;
        });
        return new Widget((Seq(shell, ribbon, edges, scale) + trace + marks).Strict());
    }

    private static Option<(double On, double Off)> Broken(BedPressure pressure) => pressure is BedPressure.Departure ? Some((4d, 3d)) : None;

    private static Complex Contact(JointThrust joint) => joint.Joint.At(double.IsFinite(joint.Eccentricity) ? double.Clamp(joint.Eccentricity, -1d, 1d) : 0d);

    private static PointStyle Symbol(BedPressure pressure, bool bearing) => (pressure, bearing) switch {
        (BedPressure.Departure, _) => PointStyle.X,
        (_, true) => PointStyle.Diamond,
        (BedPressure.Central, _) => PointStyle.RoundDot,
        _ => PointStyle.Circle,
    };

    private static WidgetPart Marker(ScalarPoint at, BedPressure pressure, bool bearing, Scalar strength, WidgetStyle style) => new(new Primitive.Path(at)) {
        Role = WidgetRole.Modified,
        Style = MarkerStyle(pressure, bearing, strength, style),
    };

    private static WidgetStyle MarkerStyle(BedPressure pressure, bool bearing, Scalar strength, WidgetStyle style) => style with {
        Point = Symbol(pressure, bearing), Stroke = Some<WidgetPaint>(Ink(pressure)),
        Fill = WidgetStyleSheet.Tint(Ink(pressure), pressure is BedPressure.Central ? 1d : 0d),
        Extent = Some((bearing ? 5.8d : 3.8d) + 3d * strength), Width = Some(1.25d + 0.45d * strength), PickboxRadius = 6d,
    };

    private static Widget Witness(Arch arch, Standing.Bed current, Scalar strength) {
        Joint bed = current.Governing.Joint;
        double third = (double)ThrustBand.MiddleThird;
        return Stroke(new Primitive.Path(arch.At(bed.Intrados), arch.At(bed.Extrados)), s_section with {
            Stroke = Some<WidgetPaint>(s_ink), Width = Some<Scalar>(1d), Opacity = Some(0.55d + 0.45d * strength),
        }) + Stroke(new Primitive.Path(arch.At(bed.At(-third)), arch.At(bed.At(third))), s_section with {
            Width = Some<Scalar>(2.7d), Opacity = Some(0.60d + 0.40d * strength), HaloWidth = 0d,
        }) + Marker(arch.At(Contact(current.Governing)), current.Pressure, current.IsBearing, strength, s_section);
    }

    private static Widget Arrived(Standing standing, Arch bay, double phase) {
        double strength = double.SinPi(phase);
        if (standing.Stands)
            return Swept(standing, bay, phase);

        return toSeq(standing.Beds.Filter(static bed => bed.Pressure is BedPressure.Departure)
            .OrderBy(static bed => (bed.Governing.Normal > 0d, bed.Governing.Normal <= 0d ? bed.Governing.Normal : bed.Governing.EdgeClearance)))
            .Head.Map(bed => (Widget)Marker(bay.At(Contact(bed.Governing)), bed.Pressure, bed.IsBearing, 0.64d * strength, s_section with {
                Opacity = Some<Scalar>(0.56d * strength), OccludedOpacity = 0.60d,
            })).IfNone(Widget.Empty);
    }

    private static Widget Swept(Standing standing, Arch bay, double phase) {
        ColorBinding sheen = Ink(standing.Limiting).With(new ColorModifier.Mix(s_ink, 0.5d));
        return new(standing.Sweep(phase, 0.095d).Map(path => Stroke(Path(bay, path), s_section with {
            Stroke = Some<WidgetPaint>(sheen), Width = Some<Scalar>(2.7d), HaloWidth = 0d, Opacity = Some<Scalar>(0.58d * double.SinPi(phase)),
        })));
    }

    private static WidgetPart Notice(Arch arch, Readout words, ColorBinding ink) => new(new Primitive.Label(words, arch.Top) {
        Places = [new(new Vector2d(0d, 46d)) { Vertical = TextVerticalAlignment.Bottom }, .. LabelPlace.Beside], Priority = 35,
    }) {
        Role = WidgetRole.Label,
        Style = new WidgetStyle { Ink = Some<WidgetPaint>(ink), Reveal = WidgetReveal.Always },
    };

    private static Widget Diagram(Standing standing, Arch arch, Guid owner, int bay, bool row, Option<int> inspected,
        WidgetState<ArchState> state, SolvedTheme theme, Readout summary) {
        Seq<Standing.Bed> beds = standing.Beds;
        Seq<Complex> forces = beds.Map(bed => bed.Result.Force / standing.Weight).Strict();
        double lowX = double.Min(0d, forces.Min(static value => value.Real));
        double highX = double.Max(0d, forces.Max(static value => value.Real));
        double lowY = double.Min(0d, forces.Min(static value => value.Imaginary));
        double highY = double.Max(0d, forces.Max(static value => value.Imaginary));
        double reach = double.Max(highX - lowX, highY - lowY);
        double font = theme.Typed(TypeRole.Note).Size;
        double gap = theme.Points(new Metric.Gaps(Gap.Cell));
        double plotSize = 7.25d * font;
        if (!(reach > 0d && double.IsFinite(reach)))
            return Notice(arch, summary, Ink(standing.Limiting));

        double horizontal = highX - lowX;
        double vertical = highY - lowY;
        double scale = plotSize / reach;
        double AxisScale(double interval) => interval is > 0d && interval < reach / 3.5d && double.IsFinite(plotSize / interval)
            ? plotSize / (3.5d * interval) : scale;
        double xScale = AxisScale(horizontal);
        double yScale = AxisScale(vertical);
        bool scaled = xScale != yScale;
        double plotWidth = horizontal * xScale;
        double plotHeight = vertical * yScale;
        double dataHeight = double.Max(plotHeight, 2d * font);
        double height = dataHeight + 5d * font + 4d * gap;
        double axisRatio = double.Max(xScale, yScale) / double.Min(xScale, yScale);
        string axis = xScale > yScale ? "X" : "Y";
        Readout heading = scaled && double.IsFinite(axisRatio)
            ? Readout.Of($"Thrust polygon  ·  {axis} expanded {Readout.Of(axisRatio, new Notation.Number(2))}×")
            : "Thrust polygon";
        WidgetStyle text = new() { FontSize = Some<Scalar>(font), Weight = Font.FontWeight.Normal, Fill = WidgetStyleSheet.Tint(s_paper, 0d) };
        (Seq<Readout> captions, double captionWidth) = s_captions.GetOrAdd((standing, arch.Length, bay, row, theme), _ => {
            Seq<Readout> words = beds.Map(bed => Caption(bed, standing, arch, bay, row, theme.Host.Format)).Strict();
            return (words, words.Max(readout => Width(readout, text)));
        });
        WidgetStyle title = text with { Weight = Font.FontWeight.Semibold };
        double width = double.Max(double.Max(plotWidth, captionWidth), double.Max(Width(summary, text), Width(heading, title))) + 4d * gap;
        return ArchDetail.InViewport(state, viewport =>
            GraphAnchor(viewport, arch, width, height, gap, row).Map(Plot).IfNone(() => Notice(arch, summary, Ink(standing.Limiting))).In(viewport),
            Notice(arch, summary, Ink(standing.Limiting))) + Bearings(standing, arch, scale);

        double Width(Readout words, WidgetStyle style) => words.Written(theme.Host.Format, ScalarScope.Still).Split('\n')
            .Max(line => state.Width(line, font, style));

        Widget Plot(Point3d origin) {
            PartFrame frame = new PartFrame.Facing(origin);
            double center = (dataHeight - plotHeight) / 2d;
            double baseY = height / 2d - 2d * font - 2d * gap - plotHeight - center;
            ScalarPoint Graph(Complex value) => new((value.Real - lowX) * xScale - plotWidth / 2d, baseY + (value.Imaginary - lowY) * yScale, 0d);
            ScalarPoint pole = Graph(Complex.Zero);
            ColorBinding datum = s_ink.With(new ColorModifier.Mix(s_paper, 0.44d));
            Seq<ScalarPoint> points = forces.Map(Graph).Strict();
            Seq<WidgetPart> marks = beds.Bind(bed => {
                (BedPressure pressure, bool bearing) = (bed.Pressure, bed.IsBearing);
                double lit = inspected == Some(bed.Ordinal) ? 1d : 0d;
                double quiet = bearing ? 0.76d + 0.24d * lit : 0.22d + 0.78d * lit;
                ScalarPoint point = points[bed.Ordinal];
                return Seq(
                    Stroke(new Primitive.Path(pole, point), s_chart with {
                        Stroke = Some<WidgetPaint>(bearing ? Ink(pressure) : datum), Width = Some((bearing ? 1.3d : 0.7d) + 1d * lit),
                        Opacity = Some<Scalar>(quiet), Dash = Broken(pressure),
                    }),
                    Marker(point, pressure, bearing, lit, s_chart) with {
                        HoverInstance = Some(BedKey(owner, bay, bed.Ordinal)), Tooltip = "Hold D for bed detail",
                    });
            });
            WidgetPart plate = Handles.Plate(origin, Vector2d.Zero, new Vector2d(width, height)) with {
                Style = s_chart with {
                    Stroke = Some<WidgetPaint>(Fade(s_ink, 0.22d)), Width = Some<Scalar>(0.75d),
                    Fill = WidgetStyleSheet.Tint(s_paper.With(new ColorModifier.Mix(s_ink, 0.045d)), 0.96d),
                    Corners = Corners.Round(5f).ThrowIfFail(),
                },
            };
            WidgetPart baseline = Stroke(new Primitive.Path(Graph(new Complex(lowX, 0d)), Graph(new Complex(highX, 0d))), s_chart with {
                Stroke = Some<WidgetPaint>(datum), Width = Some<Scalar>(0.8d), Dash = (2d, 3d), Opacity = Some<Scalar>(0.58d),
            }) with { Frame = frame };
            WidgetPart hub = Marker(pole, BedPressure.Central, bearing: false, 0d, s_chart) with {
                Style = s_chart with { Point = PointStyle.Circle, Stroke = Some<WidgetPaint>(datum), Extent = Some<Scalar>(4.7d) }, Frame = frame,
            };
            WidgetPart trace = Stroke(new Primitive.Path(points), s_chart with {
                Stroke = Some<WidgetPaint>(datum), Width = Some<Scalar>(1.25d), Opacity = Some<Scalar>(0.82d),
            });
            Readout caption = inspected.Bind(captions.At).IfNone(summary);
            return new Widget(Seq(plate, baseline, hub) + (marks + Seq(trace,
                Words(caption, -height / 2d + 1.25d * font + gap, text),
                Words(heading, height / 2d - gap - 0.6d * font, title)))
                .Map(part => part with { Frame = frame }));
        }
    }

    private static WidgetPart Words(Readout words, double y, WidgetStyle style)
        => new(new Primitive.Label(words, new ScalarPoint(0d, y, 0d)) { Priority = 42 }) { Role = WidgetRole.Content, Style = style };

    private static Option<Point3d> GraphAnchor(RhinoViewport viewport, Arch arch, double width, double height, double breathingRoom, bool row) {
        double dpi = viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d;
        Point2d Project(Point3d at) => viewport.WorldToClient(at) / dpi;
        Seq<Point2d> contour = arch.Contour.Map(Project).Strict();
        if (contour.IsEmpty || !contour.ForAll(static at => at.IsValid))
            return None;

        Point2d crown = Project(arch.Top);
        double left = contour.Min(static point => point.X);
        double right = contour.Max(static point => point.X);
        double top = contour.Min(static point => point.Y);
        double bottom = contour.Max(static point => point.Y);
        double w = width / 2d + breathingRoom;
        double h = height / 2d + breathingRoom;
        Seq<Point2d> intrados = arch.Shape.Profile.Line.Sampled().Map(point => Project(arch.At(point))).Strict();
        Seq<(Point2d First, Point2d Second)> edges = intrados.Zip(intrados.Tail.Add(intrados[0])).Strict();
        bool Inside(Point2d at) => int.IsOddInteger(edges.Count(edge => (edge.First.Y > at.Y) != (edge.Second.Y > at.Y)
            && at.X < double.Lerp(edge.First.X, edge.Second.X, (at.Y - edge.First.Y) / (edge.Second.Y - edge.First.Y))));
        bool Fits(Point2d at) => at.X >= w && at.X <= viewport.Size.Width / dpi - w && at.Y >= h + 24d && at.Y <= viewport.Size.Height / dpi - h;
        Point2d opening = Project(arch.At(new Complex(0d, 0.4d * arch.Shape.Profile.Rise)));
        Seq<Point2d> center = Seq(opening).Filter(at => Seq(new Point2d(-w, -h), new Point2d(w, -h), new Point2d(w, h), new Point2d(-w, h))
            .ForAll(corner => Inside(at + new Vector2d(corner.X, corner.Y))));
        Seq<Point2d> ends = Seq(new Point2d(right + w, double.Lerp(top, bottom, 0.55d)), new Point2d(left - w, double.Lerp(top, bottom, 0.55d)));
        Seq<Point2d> levels = Seq(new Point2d(crown.X, top - h - 27d), new Point2d(crown.X, bottom + h));
        Seq<Point2d> sites = center + (row ? levels + ends : ends + levels);
        Rhino.Geometry.Plane depth = new(arch.Top, viewport.CameraDirection);
        return sites.Filter(Fits).Choose(at => viewport.GetFrustumLine(at.X * dpi, at.Y * dpi, out Line sight)
            && Rhino.Geometry.Intersect.Intersection.LinePlane(sight, depth, out double station) && station is >= 0d and <= 1d
                ? Some(sight.PointAt(station)) : None).Head;
    }

    private static Widget Bearings(Standing standing, Arch arch, double scale) {
        if (!standing.Stands || !(scale > 0d && double.IsFinite(scale)))
            return Widget.Empty;

        Rhino.Geometry.Plane face = arch.Facing;
        return new(Seq((Bed: standing.Beds[0], Sign: -1d), (Bed: standing.Beds[^1], Sign: 1d)).Choose(bearing => {
            JointThrust joint = bearing.Bed.Governing;
            Complex force = bearing.Sign * joint.Force / standing.Weight;
            return Complex.Abs(force) > 0d ? Some(Arrow(joint, force, bearing.Bed.Pressure)) : None;
        }));

        WidgetPart Arrow(JointThrust joint, Complex force, BedPressure pressure) {
            Point3d origin = arch.At(joint.At);
            Vector3d axis = force.Real * face.XAxis + force.Imaginary * face.YAxis;
            Rhino.Geometry.Plane bearing = new(origin, axis, Vector3d.CrossProduct(face.ZAxis, axis));
            return Stroke(new Primitive.Path(ScalarPoint.Origin, new ScalarPoint(scale * Complex.Abs(force), 0d, 0d)) {
                End = DimensionStyle.ArrowType.OpenArrow,
            }, s_section with { Stroke = Some<WidgetPaint>(Ink(pressure)), Width = Some<Scalar>(1.8d), Extent = Some<Scalar>(6d) })
                with { Frame = new PartFrame.Sized(bearing) };
        }
    }
}
