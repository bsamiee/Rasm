using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using Arches.Viewport.Controls;
using Arches.Viewport.Drawing;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Geometry.Statics;
using Rasm.Masonry.Stability;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Details;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;
using Wacton.Unicolour;

namespace Arches.Viewport.Inspection;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ThrustDrawing {
    private readonly record struct BayFocus(int Index) : IInterpolated<BayFocus> {
        public Option<BayFocus> Toward(BayFocus to, float progress) => Some(to);
        public float Distance(BayFocus to) => Index == to.Index ? 0f : 1f;
    }

    private sealed record ForcePlot(Seq<Complex> Forces, Complex Low, Complex High) {
        public double Reach => double.Max(High.Real - Low.Real, High.Imaginary - Low.Imaginary);

        public static ForcePlot Of(RingStability solution) {
            Seq<Complex> forces = solution.Beds.Map(bed => bed.Result.Force / solution.Weight).Strict();
            (Complex low, Complex high) = forces.Fold((Low: Complex.Zero, High: Complex.Zero), static (bounds, at) => (
                new Complex(double.Min(bounds.Low.Real, at.Real), double.Min(bounds.Low.Imaginary, at.Imaginary)),
                new Complex(double.Max(bounds.High.Real, at.Real), double.Max(bounds.High.Imaginary, at.Imaginary))));
            return new(forces, low, high);
        }

        public Vector2 Normalized(Complex value) => new((float)(value.Real / Reach), (float)(value.Imaginary / Reach));

        public Fin<PlotPlane.Cartesian> Plane {
            get {
                Vector2 center = 0.5f * (Normalized(Low) + Normalized(High));
                return PlotPlane.Cartesian.FromBounds(SKRect.Create(center.X - 0.5f, center.Y - 0.5f, 1f, 1f));
            }
        }
    }

    private static readonly Key s_joint = new Key.Named(nameof(SelectedBed));
    private static readonly MotionCycle s_arrival = MotionCycle.Validated(NodaTime.Duration.FromSeconds(2.4d), repetitions: 3).ThrowIfFail();
    private static readonly TimingCurve s_instant = new TimingCurve.Instant();

    private static readonly ColorBinding s_witness = Tone(Color.FromArgb(200, 60, 160), Color.FromArgb(254, 170, 232));
    private static readonly ColorBinding s_compression = Tone(Color.FromArgb(23, 83, 144), Color.FromArgb(115, 190, 250));
    private static readonly ColorBinding s_eccentric = Tone(Color.FromArgb(139, 78, 15), Color.FromArgb(245, 183, 83));
    private static readonly ColorBinding s_departure = Tone(Color.FromArgb(151, 44, 33), Color.FromArgb(255, 120, 102));

    private static readonly WidgetStyle s_section = new() {
        Stroke = Some<WidgetPaint>(s_compression), Halo = Some<WidgetPaint>(GuideDrawing.Faded(GuideDrawing.Ground, 0.86d)), HaloWidth = 0.85d,
        Width = Some<Scalar>(2.45d), Depth = WidgetDepth.XRay, OccludedOpacity = 0.67d, OccludedDash = DashPattern.Of(3d, 3d), Reveal = WidgetReveal.Always,
    };

    private static readonly WidgetStyle s_chart = s_section with { Depth = WidgetDepth.Overlay, HaloWidth = 0d, OccludedOpacity = 1d, OccludedDash = DashPattern.Solid };

    private static readonly ICache<(RingStability Standing, Arch Arch, int Bay, Option<Guid> Owner), Widget> s_sections =
        new ConcurrentLruBuilder<(RingStability, Arch, int, Option<Guid>), Widget>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    private static readonly ICache<(RingStability Standing, double Span, int Bay, bool Row, SolvedTheme Theme, Readout Summary),
        (Seq<Readout> Captions, Vector2d Size, SKRect Body, Seq<Vector2d> Labels)> s_diagrams =
        new ConcurrentLruBuilder<(RingStability, double, int, bool, SolvedTheme, Readout), (Seq<Readout>, Vector2d, SKRect, Seq<Vector2d>)>()
            .WithCapacity(64).WithAtomicGetOrAdd().Build();

    private static readonly ConditionalWeakTable<RingStability, ForcePlot> s_forcePlots = [];

    private static ColorBinding Tone(Color light, Color dark) {
        static ColorBinding Set(Color rgb) => new ColorBinding.Set(new Unicolour(ColourSpace.Rgb255, rgb.R, rgb.G, rgb.B));
        return GuideDrawing.Visible(new ColorBinding.Pair(Set(light), Set(dark)), 4.5d);
    }

    internal static ColorBinding Ink(BedPressure pressure) => pressure switch {
        BedPressure.Central => s_compression,
        BedPressure.Eccentric or BedPressure.Edge => s_eccentric,
        BedPressure.Departure => s_departure,
    };

    private static Primitive.Path Path(Arch arch, Seq<Complex> points) => new(points.Map(at => (ScalarPoint)arch.At(at)).Strict());

    private static WidgetPart Notice(Arch arch, Readout words, ColorBinding ink) => new(new Primitive.Label(words, arch.Top) {
        Places = [new(new Vector2d(0d, 46d)) { Vertical = TextVerticalAlignment.Bottom }, .. LabelPlace.Beside], Priority = 35,
    }) {
        Role = WidgetRole.Label,
        Style = new WidgetStyle { Ink = Some<WidgetPaint>(ink), Reveal = WidgetReveal.Always },
    };

    // --- [SELECTION]

    internal static Option<(int Bay, int Bed)> SelectedBed(Option<Key> hovered, Guid owner) => hovered.Bind(key => key switch {
        Key.Path { Segments: [.., var scope, var target, Key.Ordinal { Index: <= int.MaxValue and var bay }, Key.Ordinal { Index: <= int.MaxValue and var bed }] }
            when scope == s_joint && target == Owner(owner) => Some((Bay: (int)bay, Bed: (int)bed)),
        Key.Named or Key.Ordinal or Key.Position or Key.Slot or Key.Path => None,
    });

    private static Key.Named Owner(Guid owner) => new(owner.ToString("N"));

    internal static Key BedKey(Guid owner, int bay, int bed) => new Key.Path([s_joint, Owner(owner), new Key.Ordinal((uint)bay), new Key.Ordinal((uint)bed)]);

    // --- [THRUST_LINES]

    internal static Widget Unavailable(Arch arch, Error error) => Notice(arch, ThrustSolutions.Unavailable(arch, error), s_departure);

    internal static Widget Preview(Arch arch) => Monoid.combine(arch.Stood.Map((bay, index) => ThrustSolutions.Request(bay, result => result.Match(
        Succ: held => Section(held, bay, index, None, None) + (held.Stands && !ThrustSolutions.HasOutOfPlaneGravity(bay) ? Widget.Empty
            : Notice(bay, ThrustSolutions.Sentence(bay, held), held.Stands ? s_eccentric : s_departure)),
        Fail: error => Unavailable(bay, error)), () => Notice(bay, "Calculating thrust", GuideDrawing.Ink))));

    internal static Widget Draw(ArchState arch, WidgetState<ArchState> state, ArchDetail view, bool chart, bool comparing, bool inspecting, bool modal) {
        Seq<Arch> bays = arch.Arch.Stood;
        Seq<Arch> before = comparing && arch.Arch != arch.Placed ? arch.Placed.Stood : [];
        bool local = !modal && state.PointerViewport == Some(view.Screen.Id);
        Option<(int Bay, int Bed)> picked = local && !state.Held ? SelectedBed(state.Hovered, arch.Owner) : None;
        bool current = arch.Owner == state.Value.Owner;
        bool primary = chart && current;
        Option<int> edited = current && (local || state.Held || state.Field.IsSome) ? ArchParts.HoveredBed(state) : None;
        Option<int> stone = current && local && !state.Held ? ArchParts.HoveredStone(state.Hovered) : None;
        Option<int> selectedBed = picked.Map(static held => held.Bed) | edited;
        bool stoneReadout = stone.IsSome && !arch.Thrust;
        int middle = bays.Count / 2;
        Key focus = new Key.Named(nameof(BayFocus)).Under(Owner(arch.Owner));
        Option<int> prior = state.Inspecting && primary ? state.Destination<BayFocus>(focus).Map(static bay => bay.Index) : None;
        int selectedBay = (picked.Map(static held => held.Bay) | (edited | stone).Map(static _ => 0) | prior)
            .Filter(index => index >= 0 && index < bays.Count).IfNone(middle);
        int pinnedBay = primary ? state.Sampled(focus, new BayFocus(selectedBay), s_instant).Index : selectedBay;
        Widget drawing = Monoid.combine((stoneReadout ? bays.Take(1) : bays).Map((bay, index) => ThrustSolutions.Known(bay).Match(
            Some: result => result.Match(Succ: standing => DrawBay(bay, index, standing), Fail: error => Status(Unavailable(bay, error))),
            None: () => ThrustSolutions.Prepare(bay) + Status(Notice(bay, "Calculating thrust", GuideDrawing.Ink)))));
        return modal ? drawing.Passive() : drawing;

        Widget Status(Widget notice) => stoneReadout || modal ? Widget.Empty : notice;

        Widget DrawBay(Arch bay, int index, RingStability standing) {
            Option<Arch> oldBay = before.At(index);
            Option<Fin<RingStability>> previous = oldBay.Bind(old => ThrustSolutions.SameSection(bay, old) ? Some(Fin.Succ(standing)) : ThrustSolutions.Known(old));
            return Drawn(bay, index, standing, oldBay.Bind(old => previous.Bind(static result => result.ToOption()).Filter(static held => held.Stands).Map(held => (old, held))))
                + (previous.IsNone ? oldBay.Map(ThrustSolutions.Prepare).IfNone(Widget.Empty) : Widget.Empty);
        }

        Widget Drawn(Arch bay, int index, RingStability standing, Option<(Arch Bay, RingStability Solution)> previous) {
            Widget past = previous.Map(held => (Widget)GuideDrawing.Trace(Path(held.Bay, held.Solution.Line.Polygon.Vertices), s_section with {
                Stroke = Some<WidgetPaint>(GuideDrawing.Ink),
                Width = Some<Scalar>(1d),
                Dash = DashPattern.Of(3d, 4d),
                Opacity = Some<Scalar>(0.48d),
                HaloWidth = 0d,
            })).IfNone(Widget.Empty);
            Option<int> contact = index == pinnedBay ? selectedBed | stone.Bind(at =>
                from left in standing.Beds.At(at)
                from right in standing.Beds.At(at + 1)
                select left.Pressure.CompareTo(right.Pressure) >= 0 ? left.Ordinal : right.Ordinal) : None;
            Widget line = Section(standing, bay, index, contact, arch.Thrust ? Some(arch.Owner) : None);
            Key arrival = new Key.Path([new Key.Named(standing.Stands ? nameof(Swept) : nameof(Refused)), Owner(arch.Owner), new Key.Ordinal((uint)index)]);
            Option<Fraction> phase = arch.Thrust && !modal && !state.Held ? state.Sampled(arrival, s_arrival) : None;
            Widget swept = phase.Map(at => Arrived(standing, bay, (float)at)).IfNone(Widget.Empty);
            Widget graphics = stoneReadout || modal ? Widget.Empty : index == pinnedBay ? state.Theme.Map(theme => {
                Readout summary = ThrustReadout.Summary(standing, theme.Host.Format, bay, bays.Count > 1, previous.Map(static held => held.Solution));
                return primary ? Diagram(standing, bay, bays[middle], arch.Owner, index, bays.Count > 1, contact, state, view, theme, summary, inspecting)
                    : Notice(bay, summary, Ink(standing.Limiting));
            }).IfNone(() => Notice(bay, ThrustReadout.Status(standing, bay), Ink(standing.Limiting)))
                : standing.Stands ? Widget.Empty : Notice(bay, ThrustReadout.Status(standing, bay), s_departure);
            return past + line + swept + graphics;
        }
    }

    private static Widget Section(RingStability standing, Arch arch, int bay, Option<int> current, Option<Guid> owner)
        => s_sections.GetOrAdd((standing, arch, bay, owner), static key => DrawSection(key.Standing, key.Arch, key.Bay, key.Owner))
            + current.Bind(bed => standing.Beds.At(bed)).Map(bed => Witness(arch, bed, 1d)).IfNone(Widget.Empty);

    private static Widget DrawSection(RingStability standing, Arch arch, int bay, Option<Guid> owner) {
        Seq<WidgetPart> masonry = standing.Thirds.Map(band => {
            ColorBinding ink = Ink(band.Pressure);
            return GuideDrawing.Trace(Path(arch, band.Inside + band.Outside.Rev()) with { Closed = true }, s_section with {
                Stroke = WidgetStyleSheet.Tint(ink, 0.38d),
                Width = Some<Scalar>(0.8d),
                HaloWidth = 0d,
                Fill = GuideDrawing.Wash(ink, 0.19d, 0.24d),
                OccludedDash = DashPattern.Solid,
            });
        });
        WidgetPart scale = WidgetPart.Anchored(arch.Top);
        Scalar depth = new Scalar.PointAt(scale);
        Scalar weight = (arch.Section.Map(section => Complex.Abs(section.Across(1d).Span) * arch.Length).IfNone(0d) / (10d * depth))
            .Min(3.4d).Max(1.75d);
        Seq<WidgetPart> trace = standing.Traces.Map(span => GuideDrawing.Trace(Path(arch, span.Points), s_section with {
            Stroke = Some<WidgetPaint>(Ink(span.Pressure)),
            Width = Some(weight),
            Dash = Dash(span.Pressure),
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
        return new Widget((scale.Cons(masonry) + trace + marks).Strict());
    }

    internal static Option<DashPattern> Dash(BedPressure pressure) => pressure is BedPressure.Departure ? Some(DashPattern.Of(4d, 3d)) : None;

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

    private static Widget Witness(Arch arch, BedThrust current, Scalar strength) {
        Joint bed = current.Governing.Joint;
        double third = (double)ThrustBand.MiddleThird;
        Widget center = current.Result.Faces.IsEmpty ? Widget.Empty
            : GuideDrawing.Trace(new Primitive.Path(arch.At(current.Result.Joint.Intrados), arch.At(current.Result.Joint.Extrados)),
                s_section with { Stroke = Some<WidgetPaint>(GuideDrawing.Ink), Dash = DashPattern.Of(2d, 3d), Width = Some<Scalar>(1d) });
        return center + GuideDrawing.Trace(new Primitive.Path(arch.At(bed.Intrados), arch.At(bed.Extrados)), s_section with {
            Stroke = Some<WidgetPaint>(s_witness),
            Width = Some<Scalar>(1d),
            Opacity = Some(0.55d + 0.45d * strength),
        }) + GuideDrawing.Trace(new Primitive.Path(arch.At(bed.At(-third)), arch.At(bed.At(third))), s_section with {
            Stroke = Some<WidgetPaint>(s_witness),
            Width = Some<Scalar>(2.7d),
            Opacity = Some(0.60d + 0.40d * strength),
            HaloWidth = 0d,
        }) + Marker(arch.At(Contact(current.Governing)), current.Pressure, current.IsBearing, strength, s_section);
    }

    private static Widget Arrived(RingStability standing, Arch bay, double phase)
        => standing.Stands ? Swept(standing, bay, phase) : Refused(standing, bay, double.SinPi(phase));

    private static Widget Refused(RingStability standing, Arch bay, double strength)
        => standing.Beds.Filter(static bed => bed.Pressure is BedPressure.Departure)
            .OrderBy(static bed => (bed.Governing.Normal > 0d, bed.Governing.Normal <= 0d ? bed.Governing.Normal : bed.Governing.EdgeClearance))
            .Take(1).Select(bed => (Widget)Marker(bay.At(Contact(bed.Governing)), bed.Pressure, bed.IsBearing, 0.64d * strength, s_section with {
                Opacity = Some<Scalar>(0.56d * strength),
                OccludedOpacity = 0.60d,
            })).FirstOrDefault() ?? Widget.Empty;

    private static Widget Swept(RingStability standing, Arch bay, double phase)
        => new(standing.Thirds.Choose(band => {
            double local = (phase - 0.46d * band.Station) / 0.54d;
            return local is > 0d and < 1d ? Some(Lit(band, local)) : None;

            WidgetPart Lit(StoneThird section, Scalar turn) {
                Scalar rise = turn.Oscillate(0d, 1d);
                Scalar edge = 0.12d + 0.52d * rise;
                Seq<ScalarPoint> At(Scalar share) => section.Inside.Zip(section.Outside,
                    (first, last) => ((ScalarPoint)bay.At(first)).Toward(bay.At(last), share));
                return GuideDrawing.Trace(new Primitive.Path((At(edge) + At(edge + 0.24d).Rev()).Strict()) { Closed = true }, s_section with {
                    Width = Some<Scalar>(0d),
                    HaloWidth = 0d,
                    Fill = Some<WidgetPaint>(Ink(section.Pressure)),
                    Opacity = Some(0.55d * rise * (1d - turn)),
                    OccludedDash = DashPattern.Solid,
                });
            }
        }).Strict());

    // --- [FORCE_DIAGRAM]

    private static Widget Diagram(RingStability standing, Arch arch, Arch anchor, Guid owner, int bay, bool row, Option<int> inspected,
        WidgetState<ArchState> state, ArchDetail view, SolvedTheme theme, Readout summary, bool inspecting) {
        ForcePlot forces = s_forcePlots.GetValue(standing, ForcePlot.Of);
        double font = theme.Typed(TypeRole.Note).Size;
        double gap = theme.Points(new Metric.Gaps(Gap.Cell));
        double size = 10d * font;
        Widget Details(ArchDetail site) => inspecting ? site.Inspect(state).Map(static pose => pose.Widget).IfNone(Widget.Empty) : Widget.Empty;
        Widget Unplaced() => Notice(arch, summary, Ink(standing.Limiting)) + Details(view);
        return forces.Reach is > 0d and < double.PositiveInfinity
            ? forces.Plane.Match(Succ: Placed, Fail: _ => Unplaced())
            : Unplaced();

        Widget Placed(PlotPlane.Cartesian plane) {
            double scale = size / forces.Reach;
            Readout heading = row ? Readout.Of($"Force polygon · Bay {bay + 1}") : "Force polygon";
            static Readout PushAt(Complex force) => Readout.Of(double.Abs(force.Real), Scale.Percent.Notation);
            Readout support = standing.Stands
                ? Readout.Of($"Along-span reactions · Left {PushAt(forces.Forces[0])}  ·  Right {PushAt(forces.Forces[^1])}")
                : "Trial resultants";
            Readout hint = "Hover a marker · Control for detail";
            WidgetStyle text = new() { FontSize = Some<Scalar>(font), Weight = Rhino.DocObjects.Font.FontWeight.Normal, Fill = WidgetStyleSheet.Tint(GuideDrawing.Ground, 0d) };
            WidgetStyle title = text with { Weight = Rhino.DocObjects.Font.FontWeight.Semibold };
            (Seq<Readout> captions, Vector2d extent, SKRect body, Seq<Vector2d> labels) = s_diagrams.GetOrAdd((standing, arch.Length, bay, row, theme, summary), _ => {
                Seq<Readout> words = standing.Beds.Map(bed => ThrustReadout.Caption(bed, standing, arch, bay, row, theme.Host.Format)).Strict();
                (Vector2d plate, SKRect plot, Seq<Vector2d> origins) = ViewportPlot.Layout(theme,
                    new Vector2d(size + 3d * font, size), new Vector2d(2d * gap, 1.25d * gap), after: 1, plotGap: 2d * gap,
                    ([heading], title, 0.25d * gap), ([support], title, gap), ([summary], text, gap), (hint.Cons(words), text, 0.25d * gap));
                return (words, plate, plot, origins);
            });
            Point3d foot = anchor.Span.Frame.Origin;
            Point3d source = foot + 0.4d * (anchor.Top - foot);
            WidgetShadow shadow = new(new Vector2d(0d, -5d), 13d, 0.17d);
            float w = (float)(extent.X / 2d + gap);
            float h = (float)(extent.Y / 2d + gap);
            SKRect plateInk = new(-w, -h, w, h);
            SKRect ink = SKRect.Union(plateInk, new SKRect((float)(shadow.Offset.X - extent.X / 2d - shadow.Blur),
                (float)(-shadow.Offset.Y - extent.Y / 2d - shadow.Blur), (float)(shadow.Offset.X + extent.X / 2d + shadow.Blur),
                (float)(-shadow.Offset.Y + extent.Y / 2d + shadow.Blur)));
            Key slot = new Key.Named(nameof(ForcePlot)).Under(Owner(owner));
            double dpi = view.Screen.Dpi * state.Presence.EffectiveScale;
            bool inside = view.Screen.Project(source).Exists(center => Fits(new SKRect((float)(center.X + ink.Left * dpi),
                (float)(center.Y + ink.Top * dpi), (float)(center.X + ink.Right * dpi), (float)(center.Y + ink.Bottom * dpi))));
            DetailSiting siting = view.Siting with {
                Toward = inside ? None : Some(row ? new Vector2d(0d, 1d) : new Vector2d(1d, 0d)),
                KeepClear = view.Screen.Project(anchor.Top).ToSeq()
                    + (state.Hovered.IsSome && SelectedBed(state.Hovered, owner).IsNone ? state.PointerIn(view.Screen.Id).ToSeq() : []),
                Glide = s_instant,
            };
            return siting.Place(state, view.Viewport, view.Screen, slot, source, ink, view.Occupied).ToOption().Flatten()
                .Map(pose => Plot(pose.Anchor) + Details(view.Avoiding(pose))).IfNone(Unplaced) + Bearings(standing, arch, scale, font);

            bool Fits(SKRect bounds) {
                Seq<Point3d> aperture = anchor.Span.Start.Cons(anchor.At(anchor.Shape.Profile.Line.Sampled())).Add(anchor.Span.End);
                return aperture.Traverse(point => view.Screen.Project(point)).As().Exists(points => {
                    using SKPathBuilder path = new();
                    path.AddPoly([.. points.Map(static point => new SKPoint((float)point.X, (float)point.Y))], close: true);
                    using SKPath hole = path.Detach();
                    path.AddRect(bounds, SKPathDirection.Clockwise);
                    using SKPath plate = path.Detach();
                    using SKPath? outside = plate.Op(hole, SKPathOp.Difference);
                    return outside is { IsEmpty: true };
                });
            }

            WidgetPart Label(int index, Readout caption, WidgetStyle style) => Words(caption, labels[index].X, labels[index].Y, style, leading: true);

            Widget Plot(Point3d origin) {
                PartFrame frame = new PartFrame.Facing(origin);
                PlotFrame field = (plane with { FrameAspect = Some(Factor.Unit) }).In(body);
                ScalarPoint Graph(Complex value) {
                    SKPoint point = field.Point(forces.Normalized(value));
                    return new ScalarPoint(point.X, -point.Y, 0d);
                }

                ScalarPoint pole = Graph(Complex.Zero);
                Seq<ScalarPoint> points = forces.Forces.Map(Graph).Strict();
                WidgetStyle axis = s_chart with { Stroke = Some<WidgetPaint>(GuideDrawing.Ink.With(new ColorModifier.Mix(GuideDrawing.Ground, 0.32d))), Width = Some<Scalar>(0.75d), Opacity = Some<Scalar>(0.62d) };
                WidgetStyle ray = axis with { Dash = DashPattern.Of(2d, 3d) };
                WidgetPart plate = WidgetPart.Plate(origin, Vector2d.Zero, extent) with {
                    Style = s_chart with {
                        Stroke = Some<WidgetPaint>(GuideDrawing.Faded(GuideDrawing.Ink, 0.26d)),
                        Width = Some<Scalar>(0.75d),
                        Fill = GuideDrawing.Wash(GuideDrawing.Ground.With(new ColorModifier.Mix(GuideDrawing.Ink, 0.045d)), 0.97d, 0.94d),
                        Corners = Corners.Round(6f).ThrowIfFail(),
                        Shadow = shadow,
                        Leave = ArchMotion.Leaving,
                    },
                };
                Seq<WidgetPart> axes = [
                    GuideDrawing.Trace(new Primitive.Path(
                        Graph(new Complex(forces.Low.Real, 0d)), Graph(new Complex(forces.High.Real, 0d))), ray),
                    GuideDrawing.Trace(new Primitive.Path(
                        Graph(new Complex(0d, forces.Low.Imaginary)), Graph(new Complex(0d, forces.High.Imaginary))), ray),
                    Marker(pole, BedPressure.Central, bearing: false, 0d, s_chart) with {
                        Style = axis with { Point = PointStyle.Circle, Extent = Some<Scalar>(4d) },
                    },
                ];
                Seq<WidgetPart> segments = standing.Beds.Zip(standing.Beds.Tail, (start, end) => {
                    BedPressure pressure = Worse(start.Pressure, end.Pressure);
                    return GuideDrawing.Trace(new Primitive.Path(points[start.Ordinal], points[end.Ordinal]), s_chart with {
                        Stroke = Some<WidgetPaint>(Ink(pressure)),
                        Width = Some<Scalar>(1.4d),
                        Dash = Dash(pressure),
                    });
                });
                Seq<WidgetPart> marks = standing.Beds.Map(bed => Marker(points[bed.Ordinal], bed.Pressure, bed.IsBearing, 0d, s_chart) with {
                    HoverInstance = Some(BedKey(owner, bay, bed.Ordinal)),
                    Tooltip = "Hold Control for bed detail",
                }).Strict();
                double unit = forces.Reach / 4d;
                double unitWidth = unit * scale;
                double margin = labels[0].X;
                double ruleY = -body.MidY;
                double divider = labels[3].Y + 0.25d * gap;
                WidgetPart rule = new(
                    new Primitive.Path(new ScalarPoint(margin, ruleY + 2d, 0d), new ScalarPoint(margin, ruleY, 0d),
                        new ScalarPoint(margin + unitWidth, ruleY, 0d), new ScalarPoint(margin + unitWidth, ruleY + 2d, 0d)),
                    new Primitive.Path(new ScalarPoint(margin, divider, 0d), new ScalarPoint(-margin, divider, 0d))) {
                    Role = WidgetRole.Trace, Style = axis,
                };
                Readout ruler = Readout.Of($"{Readout.Of(unit, Scale.Percent.Notation)} of weight");
                Seq<WidgetPart> words = [
                    Label(0, heading, title), Label(1, support, title), Label(2, summary, text),
                    Words(ruler, margin + unitWidth / 2d, ruleY - 0.858d * font, text with { FontSize = Some<Scalar>(font * 0.86d) }),
                ];
                ViewportPlot focus = new(frame, points.Map((point, index) => new PlotPoint(point, (marks[index], captions[index]))).Strict()) {
                    Picking = new PlotPicking.Targets(),
                    Caption = (inspected.Bind(index => captions.At(index)).IfNone(hint),
                        caption => Label(3, caption, text with {
                            Ink = Some<WidgetPaint>(inspected.IsSome ? s_witness : GuideDrawing.Ink),
                        })),
                };
                return new Widget(Seq(plate) + (axes + rule + segments + words).Map(part => part with { Frame = frame }))
                    + focus.Draw((point, index, near) => {
                        BedThrust bed = standing.Beds[index];
                        Scalar lit = inspected == Some(index) ? 1d : near;
                        WidgetPaint spokeInk = new WidgetPaint.Ramp(lit, [new GradientStop(0d, Ink(bed.Pressure)), new GradientStop(1d, s_witness)]);
                        WidgetPart spoke = GuideDrawing.Trace(new Primitive.Path(pole, point.At), ray with {
                            Stroke = Some(spokeInk),
                            Width = Some(1d + lit),
                            Opacity = Some(0.65d + 0.35d * lit),
                        }).While(bed.IsBearing ? 1d : lit > 0d);
                        return [spoke, marks[index] with {
                            Style = MarkerStyle(bed.Pressure, bed.IsBearing, lit, s_chart) with { Stroke = Some(spokeInk), PickboxRadius = 11d },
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

    private static Widget Bearings(RingStability standing, Arch arch, double scale, double font) {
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
                GuideDrawing.Trace(new Primitive.Path(ScalarPoint.Origin, tip) { End = DimensionStyle.ArrowType.OpenArrow },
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
