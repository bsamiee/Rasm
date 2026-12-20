using System.Drawing;
using System.Numerics;
using Arches.Masonry;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Geometry;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Media;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Styling;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;
using Wacton.Unicolour;

namespace Arches.Widgets;

internal static class ThrustDrawing {
    private static readonly Key s_joint = new Key.Named(nameof(SelectedBed));
    private static readonly Key s_sweep = new Key.Named(nameof(Swept));
    private static readonly Key s_bay = new Key.Named(nameof(BayFocus));
    private static readonly MotionCycle s_arrival = MotionCycle.Validated(NodaTime.Duration.FromMilliseconds(880d), repetitions: 1).ThrowIfFail();
    private static readonly TimingCurve s_instant = new TimingCurve.Instant();

    private readonly record struct BayFocus(int Index) : IInterpolated<BayFocus> {
        public Option<BayFocus> Toward(BayFocus to, float progress) => Some(to);
        public float Distance(BayFocus to) => Index == to.Index ? 0f : 1f;
    }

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
        const double Share = 0.49d;
        return Color.FromArgb((int)double.Lerp(background.R, ink.R, Share),
            (int)double.Lerp(background.G, ink.G, Share), (int)double.Lerp(background.B, ink.B, Share));
    }

    private static readonly WidgetStyle s_section = new() {
        Stroke = Some<WidgetPaint>(s_compression), Halo = Some<WidgetPaint>(Fade(s_paper, 0.86d)), HaloWidth = 0.85d,
        Width = Some<Scalar>(2.45d), Depth = WidgetDepth.XRay, OccludedOpacity = 0.67d, OccludedDash = (3d, 3d), Reveal = WidgetReveal.Always,
    };

    private static readonly WidgetStyle s_chart = s_section with { Depth = WidgetDepth.Overlay, HaloWidth = 0d, OccludedOpacity = 1d, OccludedDash = None };

    private static readonly ICache<(Standing Standing, Arch Arch, int Bay, Option<Guid> Owner), Widget> s_sections =
        new ConcurrentLruBuilder<(Standing, Arch, int, Option<Guid>), Widget>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    private static readonly ICache<(Standing Standing, double Span, int Bay, bool Row, SolvedTheme Theme), (Seq<Readout> Captions, double Width, int Lines)> s_captions =
        new ConcurrentLruBuilder<(Standing, double, int, bool, SolvedTheme), (Seq<Readout>, double, int)>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    internal static Option<(int Bay, int Bed)> SelectedBed(Option<Key> hovered, Guid owner) => hovered.Bind(key => key switch {
        Key.Path { Segments: [.., var scope, var target, Key.Ordinal { Index: <= int.MaxValue and var bay }, Key.Ordinal { Index: <= int.MaxValue and var bed }] }
            when scope == s_joint && target == Owner(owner) => Some((Bay: (int)bay, Bed: (int)bed)),
        Key.Named or Key.Ordinal or Key.Position or Key.Slot or Key.Path => None,
    });

    private static Key.Named Owner(Guid owner) => new(owner.ToString("N"));

    internal static Key BedKey(Guid owner, int bay, int bed) => new Key.Path([s_joint, Owner(owner), new Key.Ordinal((uint)bay), new Key.Ordinal((uint)bed)]);

    private static WidgetPart Stroke(Primitive path, WidgetStyle style) => new(path) { Role = WidgetRole.Trace, Style = style };

    private static Primitive.Path Path(Arch arch, Seq<Complex> points) => new(points.Map(at => (ScalarPoint)arch.At(at)).Strict());

    internal static string Status(Standing standing) => standing.Limiting switch {
        BedPressure.Central => "Compression in the middle third",
        BedPressure.Eccentric => "Compression outside the middle third",
        BedPressure.Edge => "Resultant near a bed edge",
        BedPressure.Departure when standing.Beds.Exists(static bed => bed.Governing.Normal < 0d) => "Trial needs tension across a bed",
        BedPressure.Departure when standing.Beds.Exists(static bed => bed.Governing.Normal is 0d) => "Trial has no compression across a bed",
        BedPressure.Departure => "Trial crosses outside a bed",
    };

    internal static string Status(Standing standing, Arch arch)
        => Standing.HasOutOfPlaneGravity(arch) && standing.Stands ? "Compression in projection" : Status(standing);

    private static string Push(Standing standing, QuantityFormat format) {
        string criterion = standing.LeastWithin.Map(band => band == ThrustBand.MiddleThird ? "middle third"
            : band == ThrustBand.Ring ? "full bed" : $"central {Percent((double)band, format)}").IfNone("trial");
        return $"Least span thrust {Percent(standing.Push, format)} ({criterion})";
    }

    private static string Percent(double share, QuantityFormat format) => format.Write(Scale.Percent.Notation, share);

    internal static Readout ContactReadout(double normal, double clearance, double eccentricity) {
        Readout distance = Readout.Length(double.Abs(clearance));
        string edge = eccentricity < 0d ? "intrados" : "extrados";
        return (normal, clearance) switch {
            ( < 0d, _) => "Tension required across bed",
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
        Readout contact = ContactReadout(joint.Normal, joint.EdgeClearance * arch.Length, joint.Eccentricity);
        string friction = double.IsFinite(bed.Result.RequiredFriction) ? $" · μ required {bed.Result.RequiredFriction.ToString("0.00", format.Culture)}" : "";
        return Readout.Of($"{address}  {magnitude} of weight\n{contact}{friction}");
    }

    private static Readout Summary(Standing standing, QuantityFormat format, Arch bay, bool row, Option<Standing> previous = default) {
        string factor = standing.SafetyFactor is double.PositiveInfinity ? "∞" : standing.SafetyFactor.ToString("0.00", format.Culture);
        string friction = standing.Line.RequiredFriction.ToString("0.00", format.Culture);
        string scope = $"{(standing.Mortared ? "Weightless mortar" : "Dry beds")} · Fixed bearings";
        bool projected = Standing.HasOutOfPlaneGravity(bay);
        string limitations = projected ? "Sliding and out-of-plane stability unchecked" : "Sliding unchecked";
        string loading = standing.Fill.Match(
            Some: static fill => fill switch {
                WallFill.Uniform => "Uniform wall fill",
                WallFill.Profile => "Sampled wall fill",
            },
            None: static () => "Ring self-weight");
        string status = Status(standing, bay);
        string force = Push(standing, format);
        string chosen = previous.Filter(old => old.Stands && double.IsFinite(old.Push) && !string.Equals(Push(old, format), force, StringComparison.Ordinal))
            .Map(old => $"{force} · Was {Percent(old.Push, format)}").IfNone(force);
        string range = standing.PushRange.Map(bounds => bounds.Greatest.Match(
            Some: high => $"{Percent(bounds.Least, format)}–{Percent(high, format)}",
            None: () => $"{Percent(bounds.Least, format)} and up")).IfNone("");
        string basis = (standing.Fill.IsSome, row) switch {
            (true, true) => "ring and fill weight per bay",
            (true, false) => "ring and fill weight",
            (false, true) => "ring weight per bay",
            (false, false) => "ring weight",
        };
        return standing.Stands
            ? $"{status} · Geometric factor {factor}\n{chosen}\nFull-bed range {range} of {basis}\n{scope} · {loading}\nRequired μ {friction} · {limitations}"
            : $"No compression line fits the ring\nGeometric factor {factor} · {status}\n{scope} · {loading}";
    }

    internal static Widget Unavailable(Arch arch, Error error) => Notice(arch, Standing.Unavailable(arch, error), s_departure);

    internal static Widget Preview(Arch arch) => Monoid.combine(arch.Stood.Map((bay, index) => Request(bay, held =>
        Section(held, bay, index, None, None) + (held.Stands && !Standing.HasOutOfPlaneGravity(bay) ? Widget.Empty
            : Notice(bay, Standing.Sentence(bay, held), held.Stands ? s_eccentric : s_departure)))));

    private static Widget Request(Arch bay, Func<Standing, Widget> draw, Option<Func<Widget>> detail = default, bool readout = true) {
        Widget Show(Func<Widget> status) => (readout ? status() : Widget.Empty) + detail.Map(static show => show()).IfNone(Widget.Empty);
        return Standing.Request(bay, result => result.Match(Succ: draw, Fail: error => Show(() => Unavailable(bay, error))),
            () => Show(() => Notice(bay, "Calculating thrust", s_ink)));
    }

    internal static Widget Draw(ArchState arch, WidgetState<ArchState> state, bool chart, bool comparing, bool inspecting) {
        Seq<Arch> bays = arch.Arch.Stood;
        Seq<Arch> before = comparing && arch.Arch != arch.Placed ? arch.Placed.Stood : [];
        Option<(int Bay, int Bed)> picked = SelectedBed(state.Hovered, arch.Owner);
        bool current = arch.Owner == state.Value.Owner;
        bool primary = chart && current;
        Option<int> edited = current ? ArchParts.HoveredBed(state) : None;
        Option<int> stone = current && !state.Held ? ArchParts.HoveredStone(state.Hovered) : None;
        Option<int> selectedBed = picked.Map(static held => held.Bed) | edited;
        bool stoneReadout = stone.IsSome && !arch.Thrust;
        int middle = bays.Count / 2;
        Key focus = s_bay.Under(Owner(arch.Owner));
        Option<int> prior = state.Inspecting && primary ? state.Destination<BayFocus>(focus).Map(static bay => bay.Index) : None;
        int selectedBay = (picked.Map(static held => held.Bay) | (edited | stone).Map(static _ => 0) | prior)
            .Filter(index => index >= 0 && index < bays.Count).IfNone(middle);
        int pinnedBay = primary ? state.Sampled(focus, new BayFocus(selectedBay), s_instant).Index : selectedBay;
        return Monoid.combine((stoneReadout ? bays.Take(1) : bays).Map((bay, index) => Request(bay, held => DrawBay(bay, index, held),
            inspecting && primary && index == pinnedBay ? Some<Func<Widget>>(() => ArchDetail.Inspect(state)) : None,
            readout: !stoneReadout)));

        Widget DrawBay(Arch bay, int index, Standing standing) => before.At(index).Match(
            Some: old => Standing.SameSection(bay, old)
                ? Drawn(bay, index, standing, standing.Stands ? Some((old, standing)) : None)
                : Standing.Request(old, result => Drawn(bay, index, standing,
                    result.ToOption().Filter(static held => held.Stands).Map(held => (old, held))),
                    () => Drawn(bay, index, standing, None)),
            None: () => Drawn(bay, index, standing, None));

        Widget Drawn(Arch bay, int index, Standing standing, Option<(Arch Bay, Standing Solution)> previous) {
            Widget past = previous.Map(held => (Widget)Stroke(Path(held.Bay, held.Solution.Line.Polygon.Vertices), s_section with {
                Stroke = Some<WidgetPaint>(s_ink),
                Width = Some<Scalar>(1d),
                Dash = (3d, 4d),
                Opacity = Some<Scalar>(0.48d),
                HaloWidth = 0d,
            })).IfNone(Widget.Empty);
            Option<int> contact = index == pinnedBay ? selectedBed | stone.Bind(at =>
                from left in standing.AtBed(at)
                from right in standing.AtBed(at + 1)
                select left.Pressure.CompareTo(right.Pressure) >= 0 ? left.Ordinal : right.Ordinal) : None;
            Widget line = Section(standing, bay, index, contact, arch.Thrust ? Some(arch.Owner) : None);
            Key arrival = new Key.Path([s_sweep, Owner(arch.Owner), new Key.Ordinal((uint)index), new Key.Named(standing.Stands ? "Compression" : "Departure")]);
            Option<Fraction> phase = arch.Thrust && arch.Menu.IsNone && !state.Held ? state.Sampled(arrival, s_arrival) : None;
            Widget swept = phase.Map(at => Arrived(standing, bay, (float)at)).IfNone(Widget.Empty);
            Widget graphics = stoneReadout ? Widget.Empty : index == pinnedBay ? state.Theme.Map(theme => {
                Readout summary = Summary(standing, theme.Host.Format, bay, bays.Count > 1, previous.Map(static held => held.Solution));
                return primary ? Diagram(standing, bay, bays[middle], arch.Owner, index, bays.Count > 1, contact, state, theme, summary, inspecting)
                    : Notice(bay, summary, Ink(standing.Limiting));
            }).IfNone(() => Notice(bay, Status(standing, bay), Ink(standing.Limiting))
                + (primary && inspecting ? ArchDetail.Inspect(state) : Widget.Empty))
                : standing.Stands ? Widget.Empty : Notice(bay, Status(standing), s_departure);
            return past + line + swept + graphics;
        }
    }

    private static Widget Section(Standing standing, Arch arch, int bay, Option<int> current, Option<Guid> owner)
        => s_sections.GetOrAdd((standing, arch, bay, owner), static key => DrawSection(key.Standing, key.Arch, key.Bay, key.Owner))
            + current.Bind(standing.AtBed).Map(bed => Witness(arch, bed, 1d)).IfNone(Widget.Empty);

    private static Widget DrawSection(Standing standing, Arch arch, int bay, Option<Guid> owner) {
        (Seq<Complex> inside, Seq<Complex> outside) = standing.Band;
        WidgetPart ribbon = Stroke(Path(arch, inside + outside.Rev()) with { Closed = true }, s_section with {
            Width = Some<Scalar>(0d),
            HaloWidth = 0d,
            Fill = WidgetStyleSheet.Tint(s_compression, 0.17d),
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
            Stroke = Some<WidgetPaint>(Ink(span.Pressure)),
            Width = Some(weight),
            Dash = Broken(span.Pressure),
        }));
        Seq<WidgetPart> marks = standing.Beds.Choose(bed => {
            bool visible = bed.IsBearing || bed.Pressure is BedPressure.Edge or BedPressure.Departure;
            return visible || owner.IsSome ? Some(new WidgetPart(new Primitive.Path(arch.At(Contact(bed.Governing)))) {
                Role = WidgetRole.Modified,
                HoverInstance = owner.Map(target => BedKey(target, bay, bed.Ordinal)),
                Style = MarkerStyle(bed.Pressure, bed.IsBearing, 0d, s_section) with {
                    Opacity = Some<Scalar>(visible ? 1d : 0.72d),
                    Extent = Some<Scalar>(visible ? 5.4d : 2.6d),
                },
                Tooltip = owner.Map(static _ => "Hold Control for bed detail"),
            }) : None;
        });
        return new Widget((Seq(shell, ribbon, edges, scale) + trace + marks).Strict());
    }

    private static Option<(double On, double Off)> Broken(BedPressure pressure) => pressure is BedPressure.Departure ? Some((4d, 3d)) : None;

    private static Complex Contact(JointThrust joint) => joint.Joint.At(double.IsFinite(joint.Eccentricity) ? double.Clamp(joint.Eccentricity, -1d, 1d) : 0d);

    private static WidgetPart Marker(ScalarPoint at, BedPressure pressure, bool bearing, Scalar strength, WidgetStyle style) => new(new Primitive.Path(at)) {
        Role = WidgetRole.Modified,
        Style = MarkerStyle(pressure, bearing, strength, style),
    };

    private static WidgetStyle MarkerStyle(BedPressure pressure, bool bearing, Scalar strength, WidgetStyle style) => style with {
        Point = (pressure, bearing) switch {
            (BedPressure.Departure, _) => PointStyle.X,
            (_, true) => PointStyle.Diamond,
            (BedPressure.Central, _) => PointStyle.RoundDot,
            (BedPressure.Eccentric or BedPressure.Edge, false) => PointStyle.Circle,
        },
        Stroke = Some<WidgetPaint>(Ink(pressure)),
        Fill = WidgetStyleSheet.Tint(Ink(pressure), pressure is BedPressure.Central ? 1d : 0d),
        Extent = Some((bearing ? 5.8d : 3.8d) + 3d * strength),
        Width = Some(1.25d + 0.45d * strength),
        PickboxRadius = 6d,
    };

    private static Widget Witness(Arch arch, Standing.Bed current, Scalar strength) {
        Joint bed = current.Governing.Joint;
        double third = (double)ThrustBand.MiddleThird;
        return Stroke(new Primitive.Path(arch.At(bed.Intrados), arch.At(bed.Extrados)), s_section with {
            Stroke = Some<WidgetPaint>(GuideDrawing.Active),
            Width = Some<Scalar>(1d),
            Opacity = Some(0.55d + 0.45d * strength),
        }) + Stroke(new Primitive.Path(arch.At(bed.At(-third)), arch.At(bed.At(third))), s_section with {
            Width = Some<Scalar>(2.7d),
            Opacity = Some(0.60d + 0.40d * strength),
            HaloWidth = 0d,
        }) + Marker(arch.At(Contact(current.Governing)), current.Pressure, current.IsBearing, strength, s_section);
    }

    private static Widget Arrived(Standing standing, Arch bay, double phase)
        => standing.Stands ? Swept(standing, bay, phase) : Refused(standing, bay, double.SinPi(phase));

    private static Widget Refused(Standing standing, Arch bay, double strength)
        => standing.Beds.Filter(static bed => bed.Pressure is BedPressure.Departure)
            .OrderBy(static bed => (bed.Governing.Normal > 0d, bed.Governing.Normal <= 0d ? bed.Governing.Normal : bed.Governing.EdgeClearance))
            .Take(1).Select(bed => (Widget)Marker(bay.At(Contact(bed.Governing)), bed.Pressure, bed.IsBearing, 0.64d * strength, s_section with {
                Opacity = Some<Scalar>(0.56d * strength),
                OccludedOpacity = 0.60d,
            })).FirstOrDefault() ?? Widget.Empty;

    private static Widget Swept(Standing standing, Arch bay, double phase) {
        ColorBinding sheen = Ink(standing.Limiting).With(new ColorModifier.Mix(s_ink, 0.5d));
        return new(standing.Sweep(phase, 0.095d).Map(path => Stroke(Path(bay, path), s_section with {
            Stroke = Some<WidgetPaint>(sheen),
            Width = Some<Scalar>(2.7d),
            HaloWidth = 0d,
            Opacity = Some<Scalar>(0.58d * double.SinPi(phase)),
        })));
    }

    private static WidgetPart Notice(Arch arch, Readout words, ColorBinding ink) => new(new Primitive.Label(words, arch.Top) {
        Places = [new(new Vector2d(0d, 46d)) { Vertical = TextVerticalAlignment.Bottom }, .. LabelPlace.Beside], Priority = 35,
    }) {
        Role = WidgetRole.Label,
        Style = new WidgetStyle { Ink = Some<WidgetPaint>(ink), Reveal = WidgetReveal.Always },
    };

    private sealed record ForcePlot(Seq<Complex> Forces, Complex Low, Complex High) {
        internal double Reach => double.Max(High.Real - Low.Real, High.Imaginary - Low.Imaginary);

        internal static ForcePlot Of(Standing solution) {
            Seq<Complex> forces = solution.Beds.Map(bed => bed.Result.Force / solution.Weight).Strict();
            (Complex low, Complex high) = forces.Fold((Complex.Zero, Complex.Zero), static (bounds, at) => (
                new Complex(double.Min(bounds.Item1.Real, at.Real), double.Min(bounds.Item1.Imaginary, at.Imaginary)),
                new Complex(double.Max(bounds.Item2.Real, at.Real), double.Max(bounds.Item2.Imaginary, at.Imaginary))));
            return new(forces, low, high);
        }
    }

    private static readonly System.Runtime.CompilerServices.ConditionalWeakTable<Standing, ForcePlot> s_forcePlots = [];

    private static Widget Diagram(Standing standing, Arch arch, Arch anchor, Guid owner, int bay, bool row, Option<int> inspected,
        WidgetState<ArchState> state, SolvedTheme theme, Readout summary, bool inspecting) {
        ForcePlot forces = s_forcePlots.GetValue(standing, ForcePlot.Of);
        double font = theme.Typed(TypeRole.Note).Size;
        double gap = theme.Points(new Metric.Gaps(Gap.Cell));
        double size = 7.25d * font;
        Widget Details(Seq<SKRect> reservation) => inspecting ? ArchDetail.Inspect(state, reservation, Some((bay, standing))) : Widget.Empty;
        Widget Unplaced() => Notice(arch, summary, Ink(standing.Limiting)) + Details([]);
        return forces.Reach switch {
            > 0d and < double.PositiveInfinity when size / forces.Reach is > 0d and < double.PositiveInfinity => Placed(size / forces.Reach),
            _ => Unplaced(),
        };

        Widget Placed(double scale) {
            double plotWidth = (forces.High.Real - forces.Low.Real) * scale;
            double plotHeight = (forces.High.Imaginary - forces.Low.Imaginary) * scale;
            double lead = font * 1.32d;
            Readout heading = row ? Readout.Of($"Force polygon · Bay {bay + 1}") : "Force polygon";
            static Readout PushAt(Complex force) => Readout.Of(double.Abs(force.Real), Scale.Percent.Notation);
            Readout support = standing.Stands
                ? Readout.Of($"Along-span reactions · Left {PushAt(forces.Forces[0])}  ·  Right {PushAt(forces.Forces[^1])}")
                : "Trial resultants";
            Readout hint = "Hover a marker · Control for detail";
            WidgetStyle text = new() { FontSize = Some<Scalar>(font), Weight = Rhino.DocObjects.Font.FontWeight.Normal, Fill = WidgetStyleSheet.Tint(s_paper, 0d) };
            WidgetStyle title = text with { Weight = Rhino.DocObjects.Font.FontWeight.Semibold };
            ColorBinding datum = s_ink.With(new ColorModifier.Mix(s_paper, 0.32d));
            (Seq<Readout> captions, double captionWidth, int captionLines) = s_captions.GetOrAdd((standing, arch.Length, bay, row, theme), _ => {
                Seq<Readout> words = standing.Beds.Map(bed => Caption(bed, standing, arch, bay, row, theme.Host.Format)).Strict();
                return (words, words.Max(readout => Width(readout, text)), words.Max(readout => Lines(readout).Length));
            });
            double summaryHeight = Lines(summary).Length * lead;
            double height = size + summaryHeight + (captionLines + 2d) * lead + 7d * gap;
            double width = Enumerable.Max(Seq(size + 3d * font, captionWidth, Width(hint, text), Width(summary, text), Width(heading, title), Width(support, text)))
                + 4d * gap;
            return ArchDetail.InViewport<Option<Widget>>(state,
                viewport => GraphAnchor(viewport, anchor, width, height, gap, row).Map(site => Plot(site.Origin).In(viewport) + Details([site.Bounds])),
                None).IfNone(Unplaced) + Bearings(standing, arch, scale, font);

            string[] Lines(Readout words) => words.Written(theme.Host.Format, ScalarScope.Still).Split('\n');
            double Width(Readout words, WidgetStyle style) => Lines(words).Max(line => state.Width(line, font, style));

            Widget Plot(Point3d origin) {
                PartFrame frame = new PartFrame.Facing(origin);
                double top = height / 2d - 1.5d * gap;
                double plotTop = top - lead - 2d * gap;
                double plotBottom = plotTop - size;
                double reactions = plotBottom - gap;
                double facts = reactions - lead - gap;
                double focused = facts - summaryHeight - 0.5d * gap;
                double baseY = (plotTop + plotBottom - plotHeight) / 2d;
                double dataLeft = -plotWidth / 2d;
                ScalarPoint Graph(Complex value) => new(dataLeft + (value.Real - forces.Low.Real) * scale,
                    baseY + (value.Imaginary - forces.Low.Imaginary) * scale, 0d);
                ScalarPoint pole = Graph(Complex.Zero);
                Seq<ScalarPoint> points = forces.Forces.Map(Graph).Strict();
                WidgetStyle axis = s_chart with { Stroke = Some<WidgetPaint>(datum), Width = Some<Scalar>(0.75d), Opacity = Some<Scalar>(0.62d) };
                WidgetStyle ray = axis with { Dash = (2d, 3d) };
                WidgetPart plate = Handles.Plate(origin, Vector2d.Zero, new Vector2d(width, height)) with {
                    Style = s_chart with {
                        Stroke = Some<WidgetPaint>(Fade(s_ink, 0.26d)),
                        Width = Some<Scalar>(0.75d),
                        Fill = GuideDrawing.Wash(s_paper.With(new ColorModifier.Mix(s_ink, 0.045d)), 0.97d, 0.94d),
                        Corners = Corners.Round(6f).ThrowIfFail(),
                        Shadow = new WidgetShadow(new Vector2d(0d, -5d), 13d, 0.17d),
                        Leave = ArchMotion.Leaving,
                    },
                };
                Seq<WidgetPart> axes = [
                    Stroke(new Primitive.Path(
                        Graph(new Complex(forces.Low.Real, 0d)), Graph(new Complex(forces.High.Real, 0d))), ray),
                    Stroke(new Primitive.Path(
                        Graph(new Complex(0d, forces.Low.Imaginary)), Graph(new Complex(0d, forces.High.Imaginary))), ray),
                    Marker(pole, BedPressure.Central, bearing: false, 0d, s_chart) with {
                        Style = axis with { Point = PointStyle.Circle, Extent = Some<Scalar>(4d) },
                    },
                ];
                Seq<WidgetPart> segments = standing.Beds.Zip(standing.Beds.Tail, (start, end) => {
                    BedPressure pressure = Worse(start.Pressure, end.Pressure);
                    return Stroke(new Primitive.Path(points[start.Ordinal], points[end.Ordinal]), s_chart with {
                        Stroke = Some<WidgetPaint>(Ink(pressure)),
                        Width = Some<Scalar>(1.4d),
                        Dash = Broken(pressure),
                    });
                });
                Seq<WidgetPart> marks = standing.Beds.Map(bed => Marker(points[bed.Ordinal], bed.Pressure, bed.IsBearing, 0d, s_chart) with {
                    HoverInstance = Some(BedKey(owner, bay, bed.Ordinal)),
                    Tooltip = "Hold Control for bed detail",
                }).Strict();
                double unit = forces.Reach / 4d;
                double unitWidth = unit * scale;
                double margin = -width / 2d + 2d * gap;
                double ruleY = (plotTop + plotBottom) / 2d;
                WidgetPart rule = new(
                    new Primitive.Path(new ScalarPoint(margin, ruleY + 2d, 0d), new ScalarPoint(margin, ruleY, 0d),
                        new ScalarPoint(margin + unitWidth, ruleY, 0d), new ScalarPoint(margin + unitWidth, ruleY + 2d, 0d)),
                    new Primitive.Path(new ScalarPoint(margin, focused + 0.5d * gap, 0d), new ScalarPoint(-margin, focused + 0.5d * gap, 0d))) {
                    Role = WidgetRole.Trace, Style = axis,
                };
                Readout ruler = Readout.Of($"{Readout.Of(unit, Scale.Percent.Notation)} of weight");
                Seq<WidgetPart> words = [
                    Words(heading, margin, top, title, leading: true),
                    Words(ruler, margin + unitWidth / 2d, ruleY - 0.65d * lead, text with { FontSize = Some<Scalar>(font * 0.86d) }),
                    Words(support, margin, reactions, text with { Weight = Rhino.DocObjects.Font.FontWeight.Semibold }, leading: true),
                    Words(summary, margin, facts, text, leading: true),
                ];
                ViewportPlot focus = new(frame, points.Map((point, index) => new PlotPoint(point, (marks[index], captions[index]))).Strict()) {
                    Picking = new PlotPicking.Targets(),
                    Caption = (inspected.Bind(index => captions.At(index)).IfNone(hint),
                        caption => Words(caption, margin, focused, text with {
                            Ink = Some<WidgetPaint>(inspected.IsSome ? GuideDrawing.Active : s_ink),
                        }, leading: true)),
                };
                return new Widget(Seq(plate) + (axes + rule + segments + words).Map(part => part with { Frame = frame }))
                    + focus.Draw((point, index, near) => {
                        Standing.Bed bed = standing.Beds[index];
                        Scalar lit = inspected == Some(index) ? 1d : near;
                        WidgetPaint ink = new WidgetPaint.Ramp(lit, [new GradientStop(0d, Ink(bed.Pressure)), new GradientStop(1d, GuideDrawing.Active)]);
                        WidgetPart spoke = Stroke(new Primitive.Path(pole, point.At), ray with {
                            Stroke = Some(ink),
                            Width = Some(1d + lit),
                            Opacity = Some<Scalar>(0.65d + 0.35d * lit),
                        }).While(bed.IsBearing ? 1d : lit > 0d);
                        return [spoke, marks[index] with {
                            Style = MarkerStyle(bed.Pressure, bed.IsBearing, lit, s_chart) with { Stroke = Some(ink), PickboxRadius = 11d },
                        }];
                    });
            }
        }
    }

    private static BedPressure Worse(BedPressure first, BedPressure last) => first.CompareTo(last) >= 0 ? first : last;

    private static WidgetPart Words(Readout words, double x, double y, WidgetStyle style, bool leading = false)
        => new(new Primitive.Label(words, new ScalarPoint(x, y, 0d)) {
            Priority = 42,
            Places = leading ? [new LabelPlace(Vector2d.Zero) { Horizontal = TextHorizontalAlignment.Left, Vertical = TextVerticalAlignment.Top }] : LabelPlace.On,
        }) { Role = WidgetRole.Content, Style = style };

    private static Option<(Point3d Origin, SKRect Bounds)> GraphAnchor(RhinoViewport viewport, Arch arch, double width, double height, double breathingRoom,
        bool row) {
        double dpi = viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d;
        SKPoint Screen(Point3d point) {
            Point2d at = viewport.WorldToClient(point);
            return new((float)at.X, (float)at.Y);
        }

        SKPoint crown = Screen(arch.Top);
        SKPoint[] contour = [.. arch.Contour.Map(Screen)];
        return dpi is > 0d and < double.PositiveInfinity && contour.Length > 0
            && contour.All(static point => float.IsFinite(point.X) && float.IsFinite(point.Y))
                ? Fits(SKRect.Create(contour.Min(static point => point.X), contour.Min(static point => point.Y),
                    contour.Max(static point => point.X) - contour.Min(static point => point.X),
                    contour.Max(static point => point.Y) - contour.Min(static point => point.Y)))
                : None;

        Option<(Point3d Origin, SKRect Bounds)> Fits(SKRect face) {
            float w = (float)((width / 2d + breathingRoom) * dpi);
            float h = (float)((height / 2d + breathingRoom) * dpi);
            SKRect Bounds(SKPoint at) => new(at.X - w, at.Y - h, at.X + w, at.Y + h);
            SKRect view = new(0f, (float)(24d * dpi), viewport.Size.Width, viewport.Size.Height);
            SKRect centers = SKRect.Inflate(view, -w, -h);
            return centers.IsEmpty ? None : Placed();

            Option<(Point3d Origin, SKRect Bounds)> Placed() {
                float baseline = float.Clamp(float.Lerp(face.Top, face.Bottom, 0.55f), centers.Top, centers.Bottom);
                float column = float.Clamp(crown.X, centers.Left, centers.Right);
                Seq<SKPoint> ends = [new(face.Right + w, baseline), new(face.Left - w, baseline)];
                Seq<SKPoint> levels = [new(column, face.Top - h - (float)(27d * dpi)), new(column, face.Bottom + h)];
                SKPoint opening = Screen(arch.Span.Frame.Origin + 0.4d * (arch.Top - arch.Span.Frame.Origin));
                bool center = view.Contains(Bounds(opening)) && InOpening(Bounds(opening));
                Seq<SKPoint> sites = row ? levels + ends : ends + levels;
                Rhino.Geometry.Plane depth = new(arch.Top, viewport.CameraDirection);
                return (center ? [opening, .. sites] : sites)
                    .Filter(at => view.Contains(Bounds(at)))
                    .Choose(at => viewport.GetFrustumLine(at.X, at.Y, out Line sight)
                        && Rhino.Geometry.Intersect.Intersection.LinePlane(sight, depth, out double station) && station is >= 0d and <= 1d
                            ? Some((sight.PointAt(station), Bounds(at))) : None).Head;
            }
        }

        bool InOpening(SKRect bounds) {
            using SKPathBuilder path = new();
            path.AddPoly([Screen(arch.Span.Start), .. arch.At(arch.Shape.Profile.Line.Sampled()).Map(Screen), Screen(arch.Span.End)], close: true);
            using SKPath aperture = path.Detach();
            path.AddRect(bounds, SKPathDirection.Clockwise);
            using SKPath plate = path.Detach();
            using SKPath? outside = plate.Op(aperture, SKPathOp.Difference);
            return outside is { IsEmpty: true };
        }
    }

    private static Widget Bearings(Standing standing, Arch arch, double scale, double font) {
        Rhino.Geometry.Plane face = arch.Facing;
        return standing.Stands && scale is > 0d and < double.PositiveInfinity
            ? new Widget(Seq((Bed: standing.Beds[0], Sign: -1d), (Bed: standing.Beds[^1], Sign: 1d)).Bind(bearing => {
                JointThrust joint = bearing.Bed.Governing;
                Complex force = bearing.Sign * joint.Force / standing.Weight;
                return Complex.Abs(force) > 0d ? Marks(joint, force, bearing.Bed.Pressure) : [];
            }))
            : Widget.Empty;

        Seq<WidgetPart> Marks(JointThrust joint, Complex force, BedPressure pressure) {
            Point3d origin = arch.At(joint.At);
            Vector3d axis = force.Real * face.XAxis + force.Imaginary * face.YAxis;
            Rhino.Geometry.Plane bearing = new(origin, axis, Vector3d.CrossProduct(face.ZAxis, axis));
            ScalarPoint tip = new(scale * Complex.Abs(force), 0d, 0d);
            PartFrame frame = new PartFrame.Sized(bearing);
            return [
                Stroke(new Primitive.Path(ScalarPoint.Origin, tip) { End = DimensionStyle.ArrowType.OpenArrow },
                    s_section with { Stroke = Some<WidgetPaint>(Ink(pressure)), Width = Some<Scalar>(1.8d), Extent = Some<Scalar>(6d) })
                    with { Frame = frame },
                new WidgetPart(new Primitive.Label(Readout.Of($"Push {Readout.Of(double.Abs(force.Real), Scale.Percent.Notation)}"), tip) {
                    Places = LabelPlace.Beside, Priority = 37,
                }) {
                    Frame = frame, Role = WidgetRole.Measure,
                    Style = new WidgetStyle { Ink = Some<WidgetPaint>(Ink(pressure)), FontSize = Some<Scalar>(font), Reveal = WidgetReveal.Always },
                },
            ];
        }
    }
}
