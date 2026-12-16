using System.Globalization;
using System.Linq.Expressions;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rasm.UI.Styling;
using Rhino.Display;
using Rhino.DocObjects;

namespace Arches.Widgets;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchParts {

    // --- [GRIPS]

    private static Handle<ArchState, T> Part<T>(Property<ArchState, T> value, Func<Bound<T>, Arch, WidgetState<ArchState>, Seq<Handle>> placed) where T : notnull
        => new(value, (bound, state) => placed(bound, state.Value.Arch, state));

    private static Handle<ArchState, T> RingPart<T>(Property<ArchState, T> value, Func<Bound<T>, Arch, RingSection, WidgetState<ArchState>, Seq<Handle>> placed) where T : notnull
        => Part(value, (bound, arch, state) => arch.Section.Map(section => placed(bound, arch, section, state)).IfNone([]))
            with { Offered = static state => state.Arch.Ring.IsSome };

    private static Handle<ArchState, T> Typed<T>(Property<ArchState, T> value) where T : notnull => new(value, static (_, _) => []);

    private static readonly WidgetStyle s_face = new() {
        Width = Some<Scalar>(0d),
        States = HashMap((WidgetStyleState.Hover, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.10d) })),
    };

    private static WidgetStyle Square(double near, double reach)
        => new() {
            Point = PointStyle.ControlPoint,
            Extent = Some<Scalar>(6.6d), PickboxRadius = reach, Reveal = WidgetReveal.Near(near),
        };

    private static Scalar Fits(WidgetPart grip, Arch arch, double share, double points) => share * arch.Length >= points * new Scalar.PointAt(grip);

    private static Option<Bound> Counted(WidgetState<ArchState> state) => state.Value.Arch.Ring.Map(_ => (Bound)state.Of(ArchGuides.Count));

    // --- [MATCHES]

    private static Func<ArchState, Landmark, Widget> Matches(Func<Arch, Arch, Widget> drawn)
        => (state, mark) => state.Other(mark).Map(other => drawn(state.Arch, other)).IfNone(Widget.Empty);

    private static WidgetPart Caught(Point3d from, Point3d to, double width, Option<(double On, double Off)> dash = default)
        => new(new Primitive.Path(from, to)) { Role = WidgetRole.Caught, Style = new WidgetStyle { Width = Some<Scalar>(width), Dash = dash, Reveal = WidgetReveal.Always } };

    // --- [OUTLINE]

    private static readonly Handle<ArchState> s_crown = Part(ArchGuides.Rise, static (rise, arch, state) => {
        (Ray3d ray, double factor) = ArchGuides.CrownRay(arch);
        return [
            (Handles.Along(rise, ray, factor) with { Appearance = new HandlePaint.Directed(Axes.Z) }).Gripped(grip => grip with {
                Rank = 0, Style = grip.Style with { PickboxRadius = 12d },
                Click = Some(state.Press("Family", static held => held with { Relatives = held.Relatives.IsSome ? None : Some(held.Type.Family) })),
                Scroll = state.Value.Type.Lobes.IsSome ? Some<Bound>(state.Of(ArchGuides.Lobes)) : Some<Bound>(state.Of(ArchGuides.Type)),
            }),
        ];
    }) with {
        Explanation = static state => GuideDrawing.SettingOutOf(state.Arch),
        Alongside = static state => GuideDrawing.SettingOutBeside(state.Arch),
        Matched = Matches(static (arch, other) => Caught(other.Top, arch.Top, 1.4d, Mark.Drawn)),
        Follows = static state => state.Type.Reach.IsSome
            ? $"{state.Type.Title}  {double.Abs(state.Arch.Shape.Rise).ToString(
                state.Type.Focus.IsSome ? "0.000" : "0.00", CultureInfo.CurrentCulture)} of the span{(state.Rise < 0d ? ", turned over" : "")}"
            : Readout.Of($"{state.Type.Title}  span {Readout.Length(state.Span)} follows"),
    };

    private static readonly Handle<ArchState> s_types = new Handle<ArchState, ArchType>(ArchGuides.Type, static (type, state) =>
        state.Value.Relatives.IsSome && !state.Held ? Related(type, state.Of(ArchGuides.Family), state.Value.Arch) : []);

    private static readonly WidgetStyle s_kin = new() {
        Width = Some<Scalar>(1.1d), Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0d),
        States = HashMap((WidgetStyleState.Hover, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.24d) }),
            (WidgetStyleState.Selected, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.16d), Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink) })),
    };

    private static Seq<Handle> Related(Bound<ArchType> type, Bound<ArchFamily> family, Arch arch)
        => Handles.Strip(arch.Section.Map(section => arch.At(section.Outer(1d))).IfNone(arch.Top), arch.Shape.Type.Title,
            Handles.Row(type, arch.Facing, item => Pictured(arch, item), new Vector2d(46d, 40d)),
            Handles.Row(family, arch.Facing, item => Pictured(arch, item.Types[0]), new Vector2d(31d, 27d), s_kin));

    private static Seq<Curve> Pictured(Arch arch, ArchType type) {
        Seq<System.Numerics.Complex> soffit = arch.Shape.Taking(type).Profile.Line.Sampled();
        Seq<Seq<System.Numerics.Complex>> strokes = type.Focus.IsSome ? [soffit, [new(-0.55, 0.2), new(0.55, 0.2)]] : [soffit];
        return strokes.Map<Curve>(arch.Drawn).Strict();
    }

    private static readonly Handle<ArchState> s_springings = Part(ArchGuides.Span, static (_, arch, state) => state.Value.Draft.Exists(static draft => draft.Centered)
        ? [Footed(arch, state, 0.5, 1d), Footed(arch, state, 0.5, -1d)]
        : Handles.Paired(KeyModifiers.Primary, [Footed(arch, state, 0d, 1d), Footed(arch, state, 1d, -1d)], [Footed(arch, state, 0.5, 1d), Footed(arch, state, 0.5, -1d)])) with {
        Matched = Matches(static (_, other) => Caught(other.Span.Start, other.Span.End, 2.6d)),
        Follows = static state => state.Type.Focus.IsSome ? new Readout() : Readout.Of($"rise {Readout.Length(double.Abs(state.Rise))}"),
    };

    private static Handle Footed(Arch arch, WidgetState<ArchState> state, double still, double side) {
        (Property<ArchState, double> span, Property<ArchState, double> heading, Plane plan, Ray3d wallRay, double share) = ArchGuides.FootPlace(state.Value, still, side);
        Handle placed = arch.Wall.IsSome
            ? Handles.Along(state.Of(span), wallRay, share)
            : Handles.Reach(state.Of(span), state.Of(heading), plan, share);
        return (placed with { Appearance = new HandlePaint.Directed(Axes.X) }).Gripped(grip => grip with {
            Rank = 0,
            Style = grip.Style with { PickboxRadius = 14d },
            Scroll = state.Value.Draft.IsSome && state.Value.Type.Lobes.IsSome ? Some<Bound>(state.Of(ArchGuides.Lobes)) : None,
        });
    }

    private static readonly Handle<ArchState> s_springingLine = Part(ArchGuides.Stilt, static (stilt, arch, _) => {
        (Ray3d ray, Line bar) = ArchGuides.StiltGuide(arch);
        using LineCurve gripLine = new(bar);
        return [
            (Handles.Along(stilt, ray).Drawn(gripLine) with { Appearance = new HandlePaint.Directed(Axes.Z) })
                .Gripped(grip => grip with { Rank = 5, Style = grip.Style with { PickboxRadius = 7d }, Shown = Some(Fits(grip, arch, 0.88, 44d)) }),
        ];
    }) with {
        Matched = Matches(static (arch, other) => Caught(other.Facing.PointAt(other.Length / 2d, 0d), arch.Facing.PointAt(-arch.Length / 2d, 0d), 1.4d, Mark.Drawn)),
        Follows = static state => Readout.Of($"crown at {Readout.Length(state.Arch.Stilt + state.Arch.Shape.Profile.Rise * state.Span)}"),
    };

    private static readonly Handle<ArchState> s_turning = Part(ArchGuides.Tilt, static (tilt, arch, _) => ArchGuides.TurnGuide(arch).ToSeq()
        .Bind(guide => Handles.InSight(Seq(1d, -1d).Map(side => Turned(tilt, arch, guide.Turning, guide.Radius, side))))) with {
        Offered = static state => state.Arch.Span.Tilt.IsSome,
    };

    private static Handle Turned(Bound<double> tilt, Arch arch, Plane turning, double radius, double side) {
        Handle handle = (Handles.Of(new Motion.Rotate(tilt, turning)) with {
            Appearance = new HandlePaint.Directed(Axes.X),
            Graduations = Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees),
        }).Gripped(grip => grip with {
            Frame = new PartFrame.Model(turning with { Origin = turning.PointAt(radius, 0d) }),
            Primitives = [new Primitive.Sector(Plane.WorldXY with { Origin = new Point3d(-radius, 0d, 0d) }, radius,
                double.Min(side * 18d, side * 42d) / radius * new Scalar.PointAt(grip), double.Max(side * 18d, side * 42d) / radius * new Scalar.PointAt(grip)) {
                Start = DimensionStyle.ArrowType.SolidTriangle, End = DimensionStyle.ArrowType.SolidTriangle,
            }],
            Role = WidgetRole.Axis,
            Rank = 3,
            Style = new WidgetStyle { PickboxRadius = 13d, Reveal = WidgetReveal.Near(90d) },
            Shown = Some(Fits(grip, arch, radius / arch.Length, 90d)),
        });
        return handle with { Middle = ScalarPoint.Polar(turning, radius, (Scalar)tilt + side * 30d / radius * new Scalar.PointAt(handle.Grip)) };
    }

    // --- [RING]

    private static Widget Pushed(ArchState state)
        => state.Thrust
            ? Widget.Empty
            : Standing.Of(state.Arch).Map(standing => Monoid.combine(state.Arch.Stood.Map(bay => GuideDrawing.ThrustOf(standing, bay)))).IfNone(Widget.Empty);

    private static readonly Handle<ArchState> s_ring = Part(ArchGuides.Ring, static (ring, arch, state) => {
        (Option<Arc> radial, Seq<Point3d> bedding, Seq<Point3d> outline, Plane outward) = ArchGuides.RingGuide(arch);
        Curve rail = radial.Match<Curve>(Some: static arc => new ArcCurve(arc), None: () => new PolylineCurve(bedding));
        Curve silhouette = new PolylineCurve(outline);
        Option<RingSection> section = arch.Section;
        Motion.Outward pull = new(ring, new Rail(rail, 0d, rail.GetLength()), outward);
        Handle handle = section.Filter(static held => held.Aim.IsNone && held.Ring.Taper is not 1d).Map(held => {
            WidgetPart Station(Curve edge) => new() { Motions = [pull with { Rail = new Rail(edge, 0d, edge.GetLength()), Spans = [(0d, 0d)], FollowsTangent = true }] };
            (WidgetPart inside, WidgetPart outside) = (Station(rail), Station(silhouette));
            Scalar thickness = ScalarPoint.Of(inside).Distance(ScalarPoint.Of(outside)) / (held.Ring.Crown * arch.Length);
            Scalar taper = thickness.Max(double.Min(held.Ring.Taper, 1d)).Min(double.Max(held.Ring.Taper, 1d));
            return Handles.Of(pull.Times(taper)) with { Beside = [inside, outside] };
        }).IfNone(() => Handles.Of(pull));
        return [
            handle.Drawn(silhouette).Gripped(grip => grip with {
                Rank = 6, Style = grip.Style with { PickboxRadius = section.IsSome ? 7d : 8d },
                Scroll = Counted(state), Shown = Some(section.Map(held => Fits(grip, arch, held.Ring.Crown, 6d)).IfNone(() => Fits(grip, arch, 1d, 30d))),
            }),
        ];
    }) with {
        Explanation = Pushed,
        Alongside = Pushed,
        Follows = static state => state.Arch.Ring.IsSome ? Standing.Sentence(state.Arch, Standing.Of(state.Arch)) : "a line, no stones",
    };

    private static readonly Handle<ArchState> s_foot = RingPart(ArchGuides.Foot, static (foot, arch, section, _) => [
        Handles.Along(foot, ArchGuides.FootRay(arch, section)).Gripped(static grip => grip with { Rank = 1, Style = Square(120d, 12d) }),
    ]) with {
        Offered = static state => state.Arch.Ring.IsSome && state.Type.Focus.IsNone,
        Explanation = Pushed,
        Alongside = Pushed,
        Follows = static state => Standing.Sentence(state.Arch, Standing.Of(state.Arch)),
    };

    private static readonly Handle<ArchState> s_slope = RingPart(ArchGuides.Slope, static (slope, arch, section, _) => {
        (Plane plane, Point3d end) = ArchGuides.SlopeGuide(arch, section);
        using Point point = new(end);
        return [
            (Handles.Of(new Motion.Rotate(slope, plane)).Drawn(point) with { Appearance = new HandlePaint.Directed(Axes.X) })
                .Gripped(static grip => grip with { Rank = 1, Style = Square(120d, 12d) }),
        ];
    }) with {
        Offered = static state => state.Arch.Ring.IsSome && state.Type.Focus.IsSome,
        Explanation = static state => GuideDrawing.SettingOutOf(state.Arch),
        Alongside = static state => GuideDrawing.SettingOutBeside(state.Arch),
        Follows = static state => Readout.Of($"joints meet {Readout.Length(state.Span / 2d * double.Tan(state.Stone.Slope))} below"),
    };

    private static readonly Handle<ArchState> s_depth = RingPart(ArchGuides.Depth, static (depth, arch, section, _) =>
        Handles.InSight(ArchGuides.DepthGuides(arch, section).Map(guide =>
            (Handles.Along(depth, guide.Ray, guide.Scale).Arrowed(new Plane(guide.Corner, arch.Inward)) with { Appearance = new HandlePaint.Directed(Axes.Y) })
                .Gripped(static grip => grip with { Rank = 2, Style = grip.Style with { PickboxRadius = 13d, Reveal = WidgetReveal.Near(130d) } })))) with {
        Matched = Matches(static (_, other) => Caught(other.Span.Start, other.Deep(other.Ring.Map(static ring => ring.Depth).IfNone(0d)) * other.Span.Start, 3d)),
        Follows = static state => state.Depth < 0d ? "on the other side" : new Readout(),
    };

    private static Handle<ArchState> Jambed(Expression<Func<ArchRing, double>> member, Func<ArchRing, double> opposite, Func<ArchSpan, Point3d> foot, double side) {
        (Property<ArchState, double> jamb, Property<ArchState, double> paired) = ArchGuides.Jamb(member, opposite);
        return RingPart(jamb, (value, arch, _, state) => {
            (Plane plane, Point3d back) = ArchGuides.JambGuide(arch, foot(arch.Span), side, state.Value.Depth, jamb.Read(state.Value).IfNone(0d));
            using Point point = new(back);
            Handle Grip(Bound<double> target)
                => (Handles.Of(new Motion.Rotate(target, plane)).Drawn(point) with { Appearance = new HandlePaint.Directed(Axes.X) })
                    .Gripped(static grip => grip with { Rank = 4, Style = Square(100d, 11d) });
            return Handles.Paired(KeyModifiers.Primary, [Grip(value)], [Grip(state.Of(paired))]);
        }) with {
            Explanation = static state => GuideDrawing.Plan(state.Arch),
            Follows = static state => Readout.Of($"{Readout.Length(state.Span + state.Stone.Splay(state.Stone.Depth))} at the back"),
        };
    }

    // --- [JOINTS]

    private static readonly Handle<ArchState> s_joints = RingPart(ArchGuides.Count, static (count, arch, section, _) => Joints(count, arch, section)) with {
        Explanation = static state => GuideDrawing.Joints(state.Arch),
        Follows = static state => Readout.Of($"{Readout.Length(ArchGuides.Around(state) / state.Stone.Count)} each"),
    };

    private static readonly WidgetStyle s_lit = new() { Opacity = Some<Scalar>(0.45) };

    private static Seq<Handle> Joints(Bound<int> count, Arch arch, RingSection section) {
        if (count.Domain is not Domain<int>.Measured { Scale: var scale } || !(scale.Low.At < scale.High.At))
            return [];

        (Seq<Point3d> centerline, Seq<(Interval Reach, double From, double To, bool Reverse, Line Bed)> stations) = ArchGuides.JointGuides(arch, section, scale);
        using NurbsCurve? curve = NurbsCurve.Create(periodic: false, 1, centerline);
        return Optional(curve).Filter(static path => path.Knots.CreateUniformKnots(1d))
            .Map(path => Handles.Together(stations.Choose(row => Optional(path.Trim(path.Domain.ParameterAt(row.Reach.T0), path.Domain.ParameterAt(row.Reach.T1)))
                    .Filter(rail => !row.Reverse || rail.Reverse())
                    .Map(rail => BedGrip(count, new Rail(rail, row.From, row.To) {
                        Scaling = new ScaleCurve.Power(-1d), ByLength = false,
                    }, row.Bed, 7, section.Ring.Crown * arch.Length)
                        .Gripped(grip => grip with { Shown = Some(grip.Shown.IfNone(1d) * Fits(grip, arch, section.Length / section.Ring.Count, 10d)) }))).Strict(),
                GuideDrawing.Beds(arch, section).Styled(s_lit)))
            .IfNone([]);
    }

    // --- [STONES]

    private static readonly Handle<ArchState> s_crownStone = RingPart(ArchGuides.KeyProjection, static (projection, arch, section, state) => section.Middle.Map(middle => {
        (Ray3d ray, Seq<Point3d> face) = ArchGuides.KeystoneGuide(arch, section, middle);
        using PolylineCurve outline = new(face);
        return (Handles.Along(projection, ray).Drawn(outline) with { Appearance = new HandlePaint.Directed(Axes.Z) }).Gripped(grip => grip with {
            Rank = 8,
            Style = s_face with { PickboxRadius = 8d },
            Scroll = Counted(state),
            Click = Some(state.Press(ArchGuides.Keystone, static set => !set)),
            Shown = Some(Fits(grip, arch, section.Ring.Crown, 6d)),
        });
    }).ToSeq()) with {
        Offered = static state => state.Arch.Ring.Exists(static ring => int.IsOddInteger(ring.Count)),
        Follows = static state => state.Stone.Keystone ? "click takes it out" : "click sets a keystone",
    };

    private static readonly Handle<ArchState> s_keySides = RingPart(ArchGuides.KeyWidth, static (width, arch, section, _) => section.Middle.ToSeq()
        .Bind(middle => ArchGuides.KeySideGuides(arch, section, middle).Choose(guide => {
            NurbsCurve curve = new(3, rational: true, order: 2, pointCount: 2);
            return curve.Knots.CreateUniformKnots(1d)
                && curve.Points.SetPoint(0, guide.Start, guide.StartWeight)
                && curve.Points.SetPoint(1, guide.End, guide.EndWeight)
                ? Some(BedGrip(width, new Rail(curve, guide.Low, guide.High) { ByLength = false }, guide.Bed, 6, section.Ring.Crown * arch.Length) with {
                    Appearance = new HandlePaint.Directed(Axes.X),
                })
                : None;
        }))) with {
        Offered = static state => state.Arch.Ring.Exists(static ring => ring.Keystone),
        Follows = static _ => "of a stone",
    };

    private static Handle BedGrip(Bound value, Rail rail, Line bed, int rank, double thickness) {
        using LineCurve edge = new(bed);
        return Handles.Of(new Motion.Along(value, rail)).Drawn(edge).Gripped(grip => grip with {
            Rank = rank,
            Style = grip.Style with { PickboxRadius = 6d },
            Shown = Some(thickness >= 9d * new Scalar.PointAt(grip)),
        });
    }

    private static readonly Handle<ArchState> s_stones = RingPart(ArchGuides.Thrust, static (_, arch, section, state) => {
        WidgetPart face = new() {
            Rank = 9, Style = s_face with { PickboxRadius = 8d }, Scroll = Counted(state),
            Step = Some<Bound>(state.Of(ArchGuides.Ring)), Input = new PartInput.Press(state.Press(ArchGuides.Thrust, static shown => !shown)),
        };
        string click = state.Value.Thrust ? "click hides the thrust line" : "click shows the thrust line";
        return toSeq(Range(0, section.Ring.Count)).Filter(stone => section.Middle != Some(stone))
            .Map(stone => {
                using PolylineCurve outline = arch.Drawn(section.Face(stone));
                string caption = string.Create(CultureInfo.CurrentCulture, $"Stone {stone + 1} of {section.Ring.Count}\n{click}");
                return new Handle(face with { Readout = Some<Readout>(caption) }).Drawn(outline)
                    .Gripped(grip => grip with { Shown = Some(Fits(grip, arch, section.Ring.Crown, 6d)) });
            }).Strict();
    });

    // --- [ROW]

    private static readonly Handle<ArchState> s_row = RingPart(ArchGuides.Bays, static (bays, arch, _, state) => {
        (Ray3d ray, double pitch) = ArchGuides.RowGuide(arch, state.Value.Stone);
        return [
            (Handles.Along(bays, ray, pitch).Arrowed(new Plane(ray.Position, ray.Direction), 20d) with { Appearance = new HandlePaint.Directed(Axes.X) })
                .Gripped(static grip => grip with { Rank = 3, Style = grip.Style with { PickboxRadius = 15d, Reveal = WidgetReveal.Near(95d) } }),
        ];
    }) with { Follows = static state => state.Bays > 1 ? Readout.Of($"pier {Readout.Length(state.Pier)}") : new Readout() };

    private static readonly Handle<ArchState> s_between = Part(ArchGuides.Pier, static (pier, arch, _) => [
        (Handles.Along(pier, ArchGuides.PierRay(arch)) with { Appearance = new HandlePaint.Directed(Axes.X) })
            .Gripped(static grip => grip with { Rank = 2, Style = grip.Style with { PickboxRadius = 12d, Reveal = WidgetReveal.Near(90d) } }),
    ]) with { Offered = static state => state.Arch.Ring.IsSome && state.Bays > 1, Follows = static state => string.Create(CultureInfo.CurrentCulture, $"{state.Bays} bays") };

    // --- [WIDGET]

    public static Seq<Handle<ArchState>> All { get; } = [
        s_crown, s_springings, s_springingLine, s_ring, s_foot, s_slope, s_joints, s_crownStone, s_keySides, s_depth,
        Jambed(static ring => ring.LeftJamb, static ring => ring.RightJamb, static span => span.Start, -1d),
        Jambed(static ring => ring.RightJamb, static ring => ring.LeftJamb, static span => span.End, 1d),
        s_turning, s_row, s_between, s_stones, s_types,
        Typed(ArchGuides.Crown) with { Offered = static state => state.Type.Crowns.Count > 1 },
        Typed(ArchGuides.Lobes) with { Offered = static state => state.Type.Lobes.IsSome },
        Typed(ArchGuides.Keystone) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(ArchGuides.Joint) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(ArchGuides.Corner) with { Offered = static state => state.Arch.Ring.IsSome && state.Arch.Shape.Profile.Pointed && state.Type.Focus.IsNone },
    ];

    private static readonly WidgetStyle s_old = new() {
        Width = Some<Scalar>(1d), Dash = (3d, 3d), Opacity = Some<Scalar>(0.42d), HaloWidth = 0d, Reveal = WidgetReveal.Always,
        Leave = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(220d), Easing.EaseOut),
    };

    private static WidgetStyle Inked(double width) => new() { Width = Some<Scalar>(width), Opacity = Some<Scalar>(0.9d), Reveal = WidgetReveal.Always };

    private static Widget Contour(Arch arch, WidgetStyle style)
        => new(arch.Stood.Map(bay => new WidgetPart(new Primitive.Path(bay.Contour.Map(static at => (ScalarPoint)at)
            .Strict()) { Closed = arch.Ring.IsSome }) { Role = WidgetRole.Line, Style = style }).Strict());

    private static Widget Drafted(Arch arch, ArchDraft draft)
        => Contour(arch, Inked(1.8d))
            + new WidgetPart(new Primitive.Path(arch.Span.Start, arch.Span.End)) {
                Role = WidgetRole.Line,
                Style = new WidgetStyle { Width = Some<Scalar>(1d), Dash = (4d, 4d), Opacity = Some<Scalar>(0.75), Reveal = WidgetReveal.Always },
            }
            + new Widget(draft.Picks.Map(static at => new WidgetPart(new Primitive.Path(at)) {
                Role = WidgetRole.Handle,
                Style = Square(0d, 0d) with { Extent = Some<Scalar>(6.4), Width = Some<Scalar>(1.4), Reveal = WidgetReveal.Always },
            }).Strict());

    private static Widget Pinned(WidgetState<ArchState> state)
        => state.Value.Thrust
            ? Monoid.combine(state.Targets.Choose(target =>
                from standing in Standing.Of(target.Arch)
                let bays = target.Arch.Stood
                select Monoid.combine(bays.Map(bay => GuideDrawing.ThrustOf(standing, bay)))
                    + (state.Held || target.Relatives.IsSome ? Widget.Empty : bays.Last.Map(bay => GuideDrawing.ThrustPush(standing, bay)).IfNone(Widget.Empty))))
            : Widget.Empty;

    private static WidgetDefinition<ArchState> Over(params Seq<Handle<ArchState>> handles) {
        WidgetDefinition<ArchState> parts = new(handles);
        return new WidgetDefinition<ArchState>(state => {
            Widget outline = state.Value.Draft.Map(held => Drafted(state.Value.Arch, held)).IfNone(() => state.Held
                ? Contour(state.Value.Placed, s_old) + Monoid.combine(state.Targets.Map(static held => Contour(held.Arch, Inked(1.3d))))
                : Widget.Empty);
            return outline + Pinned(state) + parts.Of(state);
        });
    }

    public static WidgetDefinition<ArchState> Definition { get; } = Over(All);

    public static WidgetDefinition<ArchState> Prompted { get; } = Over(s_crown, s_springings);
}
