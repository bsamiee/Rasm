using System.Globalization;
using System.Linq.Expressions;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rasm.UI.Styling;
using Rhino.Display;
using Rhino.DocObjects;

namespace Arches.Widgets;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchParts {

    // --- [VALUES]

    private static Property<ArchState, double> Length(Property<ArchState, double> value, Func<ArchState, Scale> scale)
        => Ruled(value, state => scale(state) with { Whole = Some(state.Span) }).Rescaled(static state => state.Metres);

    private static Property<ArchState, T> Ruled<T>(Property<ArchState, T> value, Func<ArchState, Scale> scale) where T : notnull
        => value with { Domain = state => new Domain<T>.Measured(scale(state)) };

    private static Property<ArchState, double> Stone(Expression<Func<ArchRing, double>> member) => Property.Of(static (ArchState state) => state.Arch.Ring, member);

    private static Property<ArchState, T> Own<T>(Property<ArchState, T> value) where T : notnull
        => value.Under<ArchState>(static state => state.Touched ? Some(state) : None, static (_, next) => next) with {
            Write = value.Write.Map<Func<ArchState, T, Fin<ArchState>>>(static write => (state, next) => state.Touched ? write(state, next) : state),
        };

    private static Property<ArchState, T> Beside<T>(Property<ArchState, T> value, double still) where T : notnull
        => value with { Key = still is 0d ? value.Key : new Key.Ordinal((uint)(2d * still)).Under(value.Key) };

    private static Seq<Landmark> Shared(ArchState state, string word, Func<Arch, double> at)
        => state.Beside.Map((other, index) => new Landmark(at(other), $"{other.Shape.Type.Title} {word}") { Of = new Key.Ordinal((uint)index) }).Filter(static mark => mark.At > 0d).Strict();

    // --- [SHAPE]

    private const double Narrowest = 0.3;

    private static Scale Rises(ArchState state) {
        Scale rises = state.Reach.Map(reach => reach.Rescaled(state.Span))
            .IfNone(() => Scale.Length.Above(Limit.Of(Narrowest * state.Metre * double.Abs(state.Arch.Shape.Rise), ArchReason.SpanFollows)) with { Signed = true });
        return rises with { Landmarks = rises.Landmarks + Crowns(state) };
    }

    private static Seq<Landmark> Crowns(ArchState state)
        => state.Arch.Plumb && !Level(state) ? Shared(state, "crown", other => other.Plumb ? (other.Top - state.Arch.Facing.Origin) * state.Arch.Up : 0d) : [];

    public static Property<ArchState, double> Rise { get; } = Length(
        Property.Of(static (ArchState state) => state.Rise, static (state, rise) => state.Arch.Risen(rise).Map(state.With)),
        Rises);

    public static Property<ArchState, ArchType> Type { get; } =
        Property.Of(static (ArchState state) => state.Type, static (state, type) => state.Shaped(state.Arch.Shape.Taking(type)) with { Relatives = state.Relatives.Map(_ => type.Family) }) with {
            Domain = static state => new Domain<ArchType>.Offered(state.Family.Types),
        };

    private static readonly Property<ArchState, ArchFamily> s_family =
        Property.Of(static (ArchState state) => state.Family, static (state, family) => state with { Relatives = Some(family) });

    public static Property<ArchState, ArchCrown> Crown { get; } =
        Property.Of(static (ArchState state) => state.Crown, static (state, crown) => state.Shaped(state.Arch.Shape.Crowned(crown))) with {
            Domain = static state => new Domain<ArchCrown>.Offered(state.Type.Crowns),
        };

    public static Property<ArchState, int> Lobes { get; } = Ruled(
        Property.Of(static (ArchState state) => state.Lobes, static (state, lobes) => state.Shaped(state.Arch.Shape.Lobed(lobes))),
        static _ => Scale.Count.Above(2d));

    // --- [PLACE]

    private static Property<ArchState, double> Spanned(double still)
        => Beside(Own(Length(
            Property.Of(static (ArchState state) => state.Span, (state, span) => state.Spanned(still, (held, foot) => held.Reaching(span, foot))),
            state => Scale.Length.Within(Limit.Of(Narrowest * state.Metre, ArchReason.SpanClosed), still is 0.5 ? 1e6 * state.Metre : double.PositiveInfinity) with { Landmarks = Shared(state, "span", static other => other.Length) })), still);

    private static Property<ArchState, double> Headed(double still)
        => Beside(Own(Ruled(
            Property.Of(static (ArchState state) => state.Heading, (state, heading) => state.Spanned(still, (held, foot) => held.Headed(heading, foot))),
            static _ => Scale.Angle with { Curve = new ScaleCurve.Periodic(double.Tau), Low = -double.Pi })), still);

    public static Property<ArchState, double> Span { get; } = Spanned(0d);

    public static Property<ArchState, double> BothFeet { get; } = Spanned(0.5);

    private static readonly Seq<(Property<ArchState, double> Span, Property<ArchState, double> Heading)> s_feet = [(Span, Headed(0d)), (BothFeet, Headed(0.5)), (Spanned(1d), Headed(1d))];

    private static readonly Property<ArchState, double> s_stilt = Length(
        Property.Of(static (ArchState state) => state.Arch.Stilt),
        static state => Scale.Length.Above(Limit.Of(0d, ArchReason.SpringingSunk)) with {
            Landmarks = new Landmark(0d, "On the floor").Cons(Shared(state, "springing", other => other.Stilt > 0d ? (other.Facing.Origin - state.Arch.Span.Frame.Origin) * state.Arch.Up : 0d)),
        });

    private static readonly Property<ArchState, double> s_tilt = Own(Ruled(
        Property.Of(static (ArchState state) => state.Tilt, static (state, tilt) => state.Arch.Span.Tilted(tilt).Map(span => state.With(state.Arch with { Span = span }))),
        static _ => Scale.Angle.Within(Limit.Of(0d, ArchReason.FlatOnFloor), Limit.Of(double.Pi, ArchReason.FlatOnFloor)) with {
            Landmarks = toSeq(Range(0, 13)).Map(static step => new Landmark(step * double.Pi / 12d, step switch { 6 => "Plumb", 0 or 12 => "Flat", _ => "" })).Strict(),
        }));

    private static readonly Property<ArchState, int> s_bays = Ruled(
        Property.Of(static (ArchState state) => state.Bays, static (state, bays) => state.Arch.Rowed(state.Arch.Row with { Bays = bays }).Map(state.With)),
        static _ => Scale.Count.Above(Limit.Of(1d, ArchReason.NoArch)));

    private static readonly Property<ArchState, double> s_pier = Length(
        Property.Of(static (ArchState state) => state.Pier, static (state, pier) => state.Arch.Rowed(state.Arch.Row with { Pier = Some(pier) }).Map(state.With)),
        static state => Scale.Length.Above(Limit.Of(2d * state.Stone.Foot, ArchReason.RingsOverlap)) with {
            Landmarks = [new(2d * state.Stone.Foot, "Rings meet"), new(state.Span / 4d, "Quarter of the span"), new(state.Span / 2d, "Half the span")],
        });

    // --- [STONES]

    private static Limit Thickest(ArchState state) => Limit.Of(state.Arch.Shape.Profile.Thickest * state.Span, ArchReason.HollowPassed);

    private static double Around(ArchState state) => new RingSection(state.Arch.Shape, state.Stone).Length * state.Span;

    private static Limit Widest(ArchState state, double taper)
        => state.Arch.Row.Pier.Filter(pier => state.Bays > 1 && pier / (2d * taper) < Thickest(state).At)
            .Match(Some: pier => Limit.Of(pier / (2d * taper), ArchReason.RingsOverlap), None: () => Thickest(state));

    public static Property<ArchState, double> Ring { get; } = Length(
        Property.Of(static (ArchState state) => state.Ring, static (state, ring) => state.With(state.Arch with {
            Ring = ring > (Level(state) ? double.Abs(state.Rise) : 0d) ? Some(state.Stone with { Crown = ring }) : None,
        })),
        static state => Scale.Length.Within(Limit.Of(0d, ArchReason.NoStones), Widest(state, state.Stone.Taper)) with { Landmarks = new Landmark(0d, "A line").Cons(Standing.Places(state)) });

    public static Property<ArchState, double> Foot { get; } = Length(
        Stone(static ring => ring.Foot),
        static state => Scale.Length.Within(Limit.Of(state.Ring / 4d, ArchReason.FootBreaks), Widest(state, 1d)) with {
            Landmarks = [new(state.Ring, "As at the crown"), new(1.5 * state.Ring, "Half as thick again")],
        });

    public static Property<ArchState, double> Depth { get; } = Length(
        Property.Of(static (ArchState state) => state.Arch.Ring, static (ArchRing ring) => ring.Depth) with { Write = Some<Func<ArchState, double, Fin<ArchState>>>(static (state, depth) => state.Arch.Deepened(depth).Map(state.With)) },
        static state => Scale.Length.Above(Limit.Of(0.05 * state.Metre, ArchReason.DepthClosed)) with {
            Signed = true, Landmarks = Shared(state, "depth", static other => other.Ring.Map(static ring => ring.Depth).IfNone(0d)) + state.Arch.Wall.Map(static wall => new Landmark(wall.Depth, "Wall thickness")).ToSeq(),
        });

    public static Property<ArchState, int> Count { get; } = Ruled(
        Property.Of(static (ArchState state) => state.Arch.Ring, static (ArchRing ring) => ring.Count),
        static state => Stones(state, state.Stone));

    private static Scale Stones(ArchState state, ArchRing ring) {
        double fits = double.Floor(Around(state) / double.Max(0.05 * state.Metre, 2.5 * ring.Joint));
        return (ring.Keystone
            ? Scale.Count.Within(Limit.Of(3d, ArchReason.KeystoneAlone), Limit.Of(double.Clamp(2d * double.Floor((fits - 1d) / 2d) + 1d, 3d, 99d), ArchReason.StonesThin)) with { Step = 2d }
            : Scale.Count.Within(Limit.Of(1d, ArchReason.NoStone), Limit.Of(double.Clamp(fits, 1d, 99d), ArchReason.StonesThin))) with { Origin = 1d };
    }

    public static Property<ArchState, double> Joint { get; } = Length(
        Stone(static ring => ring.Joint),
        static state => Scale.Length.Within(0d, Limit.Of(Around(state) / (2.5 * state.Stone.Count), ArchReason.JointsWide)));

    public static Property<ArchState, double> Slope { get; } = Ruled(
        Stone(static ring => ring.Slope),
        static _ => Scale.Angle.Within(Limit.Of(double.Pi / 4d, ArchReason.AbutmentFlat), Limit.Of(17d * double.Pi / 36d, ArchReason.AbutmentSteep)) with { Landmarks = [new(double.Pi / 3d, "Equilateral")] });

    public static Property<ArchState, bool> Keystone { get; } = Property.Of(static (ArchState state) => state.Arch.Ring, static (ArchRing ring) => ring.Keystone) with {
        Write = Some<Func<ArchState, bool, Fin<ArchState>>>(static (state, keyed) => state.With(state.Arch with {
            Ring = state.Arch.Ring.Map(ring => ring with { Keystone = keyed, Count = keyed ? (int)Stones(state, ring with { Keystone = true }).Nearest(ring.Count | 1).At : ring.Count }),
        })),
    };

    private static readonly Property<ArchState, double> s_keyProjection = Length(
        Stone(static ring => ring.KeyProjection),
        static state => Scale.Length.Above(Limit.Of(0d, ArchReason.KeystoneSunk)) with {
            Landmarks = [new(0d, "Level with the ring"), new(state.Ring / 4d, "Quarter of the ring"), new(state.Ring / 2d, "Half the ring")],
        });

    private static readonly Property<ArchState, double> s_keyWidth = Ruled(
        Stone(static ring => ring.KeyWidth),
        static _ => new Scale(new Rasm.UI.Editing.Quantities.Dimension.Number { Suffix = " ×" }) {
            Low = Limit.Of(0.5, ArchReason.KeystoneNarrow), High = Limit.Of(2d, ArchReason.KeystoneWide), Step = 0.05, Landmarks = [new(1d, "As the others"), new(1.5, "Half as wide again")],
        });

    private static Property<ArchState, double> Jamb(Expression<Func<ArchRing, double>> member, Func<ArchRing, double> other)
        => Ruled(Stone(member), state => Scale.Angle.Within(Crossed(state, other(state.Stone)), Limit.Of(double.Pi / 3d, ArchReason.JambLevel)) with {
            Landmarks = new Landmark(0d, "Square").Cons(double.Abs(other(state.Stone)) > 0d
                ? Seq(new Landmark(-other(state.Stone), "Skew, jambs parallel"), new Landmark(other(state.Stone), "Splay, jambs alike"))
                : []),
        });

    private static Limit Crossed(ArchState state, double across)
        => Limit.Of(double.Max(-double.Pi / 3d, double.Atan2(0.1 * state.Metre - state.Span - state.Stone.Depth * double.Tan(across), state.Stone.Depth)), ArchReason.JambsCross);

    private static readonly Property<ArchState, double> s_leftJamb = Jamb(static ring => ring.LeftJamb, static ring => ring.RightJamb);

    private static readonly Property<ArchState, double> s_rightJamb = Jamb(static ring => ring.RightJamb, static ring => ring.LeftJamb);

    private static readonly Property<ArchState, double> s_bothJambs = Beside(Jamb(static ring => ring.LeftJamb, static ring => ring.LeftJamb), 0.5) with {
        Write = Some<Func<ArchState, double, Fin<ArchState>>>(static (state, jamb) => state.With(state.Arch with { Ring = state.Arch.Ring.Map(ring => ring with { LeftJamb = jamb, RightJamb = jamb }) })),
    };

    public static Property<ArchState, bool> Thrust { get; } = Property.Of(static (ArchState state) => state.Thrust);

    // --- [GRIPS]

    private static Handle<ArchState, T> Part<T>(Property<ArchState, T> value, Func<Bound<T>, Arch, WidgetState<ArchState>, Seq<Handle>> placed) where T : notnull
        => new(value, (bound, state) => placed(bound, state.Value.Arch, state));

    private static Handle<ArchState, T> RingPart<T>(Property<ArchState, T> value, Func<Bound<T>, Arch, RingSection, WidgetState<ArchState>, Seq<Handle>> placed) where T : notnull
        => Part(value, (bound, arch, state) => arch.Section.Map(section => placed(bound, arch, section, state)).IfNone([])) with { Offered = static state => state.Arch.Ring.IsSome };

    private static Handle<ArchState, T> Typed<T>(Property<ArchState, T> value) where T : notnull => new(value, static (_, _) => []);

    private static bool Level(ArchState state) => state.Type.Family == ArchFamily.Flat;

    private static readonly WidgetStyle s_face = new() { Width = Some<Scalar>(0d), States = HashMap((WidgetStyleState.Hover, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.10d) })) };

    private static WidgetStyle Square(double near) => new() { Point = PointStyle.ControlPoint, Extent = Some<Scalar>(6.6d), Reveal = WidgetReveal.Near(near) };

    private static Scalar Fits(WidgetPart grip, Arch arch, double share, double points) => share * arch.Length >= points * new Scalar.PointAt(grip);

    private static Option<Bound> Counted(WidgetState<ArchState> state) => state.Value.Arch.Ring.Map(_ => (Bound)state.Of(Count));

    // --- [MATCHES]

    private static Func<ArchState, Landmark, Widget> Matches(Func<Arch, Arch, Widget> drawn)
        => (state, mark) => state.Other(mark).Map(other => drawn(state.Arch, other)).IfNone(Widget.Empty);

    private static Widget Line(Point3d from, Point3d to) => Caught(from, to, new WidgetStyle { Width = Some<Scalar>(1.4d), Dash = MarkDash.Drawn.Pattern });

    private static Widget Edge(Point3d from, Point3d to, double width) => Caught(from, to, new WidgetStyle { Width = Some<Scalar>(width) });

    private static WidgetPart Caught(Point3d from, Point3d to, WidgetStyle style)
        => new(new Primitive.Path(from, to)) { Role = WidgetRole.Caught, Style = style with { Reveal = WidgetReveal.Always } };

    // --- [OUTLINE]

    private static readonly Handle<ArchState> s_crown = Part(Rise, static (rise, arch, state) => [
        (Handles.Along(rise, new Ray3d(arch.Facing.Origin, arch.Span.Frame.YAxis), arch.Shape.Profile.Foiled ? arch.Shape.Profile.Rise / double.Abs(arch.Shape.Rise) : 1d) with { Appearance = new HandlePaint.Directed(Axes.Z) }).Gripped(grip => grip with {
            Rank = 0,
            Click = Some(state.Press("Family", static held => held with { Relatives = held.Relatives.IsSome ? None : Some(held.Type.Family) })),
            Scroll = state.Value.Type.Lobes.IsSome ? Some<Bound>(state.Of(Lobes)) : Some<Bound>(state.Of(Type)),
        }),
    ]) with {
        Explanation = static state => SettingOut.Of(state.Arch), Alongside = static state => SettingOut.Beside(state.Arch),
        Matched = Matches(static (arch, other) => Line(other.Top, arch.Top)),
        Follows = static state => state.Type.Reach.IsSome
            ? $"{state.Type.Title}  {double.Abs(state.Arch.Shape.Rise).ToString(Level(state) ? "0.000" : "0.00", CultureInfo.CurrentCulture)} of the span{(state.Rise < 0d ? ", turned over" : "")}"
            : Readout.Of($"{state.Type.Title}  span {Readout.Length(state.Span)} follows"),
    };

    private static readonly Handle<ArchState> s_types = new Handle<ArchState, ArchType>(Type, static (type, state) =>
        state.Value.Relatives.IsSome && !state.Held ? Related(type, state.Of(s_family), state.Value.Arch) : []);

    private static readonly WidgetStyle s_kin = new() {
        Width = Some<Scalar>(1.1d), Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0d),
        States = HashMap((WidgetStyleState.Hover, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.24d) }), (WidgetStyleState.Selected, new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.16d), Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink) })),
    };

    private static Seq<Handle> Related(Bound<ArchType> type, Bound<ArchFamily> family, Arch arch)
        => Handles.Strip(arch.Section.Map(section => arch.At(section.Outer(1d))).IfNone(arch.Top), arch.Shape.Type.Title,
            Handles.Row(type, arch.Facing, item => Pictured(arch, item), new Vector2d(46d, 40d)),
            Handles.Row(family, arch.Facing, item => Pictured(arch, item.Types[0]), new Vector2d(31d, 27d), s_kin));

    private static Seq<Curve> Pictured(Arch arch, ArchType type)
        => arch.Drawn(arch.Shape.Taking(type).Profile.Line.Sampled()).Cons(type.Family == ArchFamily.Flat ? Seq<Curve>(arch.Drawn([new(-0.55, 0.2), new(0.55, 0.2)])) : []);

    private static readonly Handle<ArchState> s_springings = Part(Span, static (_, arch, state) => state.Value.Draft.Exists(static draft => draft.Centered)
        ? [Footed(arch, state, 0.5, 1d), Footed(arch, state, 0.5, -1d)]
        : Handles.Paired(KeyModifiers.Primary, [Footed(arch, state, 0d, 1d), Footed(arch, state, 1d, -1d)], [Footed(arch, state, 0.5, 1d), Footed(arch, state, 0.5, -1d)])) with {
            Matched = Matches(static (_, other) => Edge(other.Span.Start, other.Span.End, 2.6d)),
            Follows = static state => Level(state) ? new Readout() : Readout.Of($"rise {Readout.Length(double.Abs(state.Rise))}"),
        };

    private static Handle Footed(Arch arch, WidgetState<ArchState> state, double still, double side) {
        (Property<ArchState, double> span, Property<ArchState, double> heading) = s_feet[(int)(2d * (state.Value.Turned ? 1d - still : still))];
        (Plane plan, double share) = (arch.Span.Plan(still), still is 0.5 ? 0.5 : 1d);
        Handle placed = arch.Wall.IsSome
            ? Handles.Along(state.Of(span), new Ray3d(plan.Origin, side * arch.Span.Frame.XAxis), share)
            : Handles.Reach(state.Of(span), state.Of(heading), new Plane(plan.Origin, side * plan.XAxis, side * plan.YAxis), share);
        return (placed with { Appearance = new HandlePaint.Directed(Axes.X) }).Gripped(grip => grip with { Rank = 0, Scroll = state.Value.Draft.IsSome && state.Value.Type.Lobes.IsSome ? Some<Bound>(state.Of(Lobes)) : None });
    }

    private static readonly Handle<ArchState> s_springingLine = Part(s_stilt, static (stilt, arch, _) => [
        (Handles.Along(stilt, new Ray3d(arch.Span.Frame.Origin, arch.Up)).Drawn(arch.Drawn([new(-0.44, 0d), new(0.44, 0d)])) with { Appearance = new HandlePaint.Directed(Axes.Z) }).Gripped(grip => grip with { Shown = Some(Fits(grip, arch, 0.88, 44d)) }),
    ]) with {
        Matched = Matches(static (arch, other) => Line(other.Facing.PointAt(other.Length / 2d, 0d), arch.Facing.PointAt(-arch.Length / 2d, 0d))),
        Follows = static state => Readout.Of($"crown at {Readout.Length(state.Arch.Stilt + state.Arch.Shape.Profile.Rise * state.Span)}"),
    };

    private static readonly Handle<ArchState> s_turning = Part(s_tilt, static (tilt, arch, _) => arch.Span.Turning.ToSeq()
        .Bind(turning => Handles.InSight(Seq(1d, -1d).Map(side => Turned(tilt, arch, turning, double.Max(arch.Stilt + double.Abs(arch.Rise), arch.Length / 4d), side))))) with {
        Offered = static state => state.Arch.Span.Tilt.IsSome,
    };

    private static Handle Turned(Bound<double> tilt, Arch arch, Plane turning, double radius, double side) {
        Handle handle = (Handles.Of(new Motion.Rotate(tilt, turning)) with { Appearance = new HandlePaint.Directed(Axes.X), Graduations = Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees) }).Gripped(grip => grip with {
            Frame = new PartFrame.Model(turning with { Origin = turning.PointAt(radius, 0d) }),
            Primitives = [new Primitive.Sector(Plane.WorldXY with { Origin = new Point3d(-radius, 0d, 0d) }, radius,
                double.Min(side * 18d, side * 42d) / radius * new Scalar.PointAt(grip), double.Max(side * 18d, side * 42d) / radius * new Scalar.PointAt(grip)) {
                Start = DimensionStyle.ArrowType.SolidTriangle, End = DimensionStyle.ArrowType.SolidTriangle,
            }],
            Role = WidgetRole.Axis, Rank = 3, Style = new WidgetStyle { Reveal = WidgetReveal.Near(90d) }, Shown = Some(Fits(grip, arch, radius / arch.Length, 90d)),
        });
        return handle with { Middle = ScalarPoint.Polar(turning, radius, (Scalar)tilt + side * 30d / radius * new Scalar.PointAt(handle.Grip)) };
    }

    // --- [RING]

    private static Widget Borne(Arch arch) => Standing.Of(arch).Map(standing => Monoid.combine(arch.Stood.Map(standing.Drawn))).IfNone(Widget.Empty);

    private static Widget Pushed(ArchState state) => state.Thrust ? Widget.Empty : Borne(state.Arch);

    private static readonly Handle<ArchState> s_ring = Part(Ring, static (ring, arch, state) => [
        Handles.Outward(ring, arch.Drawn(arch.Shape.Profile.Bedding.Sampled()), arch.Facing)
            .Drawn(arch.Drawn(arch.Section.Map(static section => section.Extrados(0d, 2d)).IfNone(arch.Shape.Profile.Line.Sampled())))
            .Gripped(grip => grip with { Scroll = Counted(state), Shown = Some(arch.Section.Map(section => Fits(grip, arch, section.Ring.Crown, 6d)).IfNone(() => Fits(grip, arch, 1d, 30d))) }),
    ]) with {
        Explanation = Pushed, Alongside = Pushed,
        Follows = static state => state.Arch.Ring.IsSome ? Standing.Sentence(state.Arch, Standing.Of(state.Arch)) : "a line, no stones",
    };

    private static readonly Handle<ArchState> s_foot = RingPart(Foot, static (foot, arch, section, _) => [
        Handles.Along(foot, new Ray3d(arch.At(section.Bed(2d).At), arch.At(section.Outer(2d)) - arch.At(section.Bed(2d).At))).Gripped(static grip => grip with { Rank = 1, Style = Square(120d) }),
    ]) with {
        Offered = static state => state.Arch.Ring.IsSome && !Level(state), Explanation = Pushed, Alongside = Pushed, Follows = static state => Standing.Sentence(state.Arch, Standing.Of(state.Arch)),
    };

    private static readonly Handle<ArchState> s_slope = RingPart(Slope, static (slope, arch, section, _) => [
        (Handles.Of(new Motion.Rotate(slope, new Plane(arch.At(-Strokes.Foot), arch.Span.Frame.XAxis, arch.Up))).Drawn(new Point(arch.At(section.Outer(2d)))) with { Appearance = new HandlePaint.Directed(Axes.X) })
            .Gripped(static grip => grip with { Rank = 1, Style = Square(120d) }),
    ]) with {
        Offered = static state => state.Arch.Ring.IsSome && Level(state), Explanation = static state => SettingOut.Of(state.Arch), Alongside = static state => SettingOut.Beside(state.Arch),
        Follows = static state => Readout.Of($"joints meet {Readout.Length(state.Span / 2d * double.Tan(state.Stone.Slope))} below"),
    };

    private static readonly Handle<ArchState> s_depth = RingPart(Depth, static (depth, arch, section, _) => Handles.InSight(Corners(arch, section).Map(corner => Sunk(depth, arch, corner)))) with {
        Matched = Matches(static (_, other) => Edge(other.Span.Start, other.Span.Start + other.Inward * other.Ring.Map(static ring => ring.Depth).IfNone(0d), 3d)),
        Follows = static state => state.Depth < 0d ? "on the other side" : new Readout(),
    };

    private static Seq<Point3d> Corners(Arch arch, RingSection section)
        => [
            arch.At(new System.Numerics.Complex(section.Outer(0d).Real, -arch.Stilt / arch.Length)),
            arch.At(new System.Numerics.Complex(section.Outer(2d).Real, -arch.Stilt / arch.Length)),
            arch.At(section.Outer(1d)),
            arch.At(new System.Numerics.Complex(section.Inner(2d).Real, -arch.Stilt / arch.Length)),
            arch.At(new System.Numerics.Complex(section.Inner(0d).Real, -arch.Stilt / arch.Length)),
        ];

    private static Handle Sunk(Bound<double> depth, Arch arch, Point3d corner)
        => (Handles.Along(depth, new Ray3d(corner, arch.Inward)).Arrowed(new Plane(corner, arch.Inward)) with { Appearance = new HandlePaint.Directed(Axes.Y) }).Gripped(static grip => grip with { Rank = 2, Style = grip.Style with { Reveal = WidgetReveal.Near(130d) } });

    private static Handle<ArchState> Jambed(Property<ArchState, double> jamb, Func<ArchSpan, Point3d> foot, Func<ArchRing, double> angle, double side)
        => RingPart(jamb, (value, arch, _, state) => Handles.Paired(KeyModifiers.Primary, [
            Opened(value, arch, foot(arch.Span), side * arch.Span.Frame.XAxis, state.Value.Stone.Depth, angle(state.Value.Stone)),
        ], [
            Opened(state.Of(s_bothJambs), arch, foot(arch.Span), side * arch.Span.Frame.XAxis, state.Value.Stone.Depth, angle(state.Value.Stone)),
        ])) with {
            Explanation = static state => SettingOut.Plan(state.Arch), Follows = static state => Readout.Of($"{Readout.Length(state.Span + state.Stone.Splay(state.Stone.Depth))} at the back"),
        };

    private static Handle Opened(Bound<double> jamb, Arch arch, Point3d front, Vector3d away, double depth, double angle)
        => (Handles.Of(new Motion.Rotate(jamb, new Plane(front, arch.Inward, away))).Drawn(new Point(front + arch.Inward * depth + away * (depth * double.Tan(angle)))) with { Appearance = new HandlePaint.Directed(Axes.X) })
            .Gripped(static grip => grip with { Rank = 4, Style = Square(100d) });

    // --- [JOINTS]

    private static readonly Handle<ArchState> s_joints = RingPart(Count, static (count, arch, section, _) => Handles.Together(section.Beds
        .Map(static (along, joint) => (Along: along, Joint: joint))
        .Filter(row => row.Joint > 0 && row.Joint < section.Ring.Count && !(section.Ring.Keystone && section.Middle.Exists(stone => row.Joint == stone || row.Joint == stone + 1)))
        .Map(row => Jointed(count, arch, section, row.Along, row.Joint)).Strict(), SettingOut.Beds(arch, section).Styled(s_lit))) with {
            Explanation = static state => SettingOut.Joints(state.Arch), Follows = static state => Readout.Of($"{Readout.Length(Around(state) / state.Stone.Count)} each"),
        };

    private static readonly WidgetStyle s_lit = new() { Opacity = Some<Scalar>(0.45) };

    private static Handle Jointed(Bound<int> count, Arch arch, RingSection section, double along, int joint) {
        Scale scale = count.Domain is Domain<int>.Measured { Scale: var measured } ? measured : Scale.Count;
        (bool left, int stones) = (2 * joint <= section.Ring.Count, int.Min(joint, section.Ring.Count - joint));
        (double near, double far) = (2d * stones / scale.High, double.Min(2d, 2d * stones / scale.Low));
        Seq<System.Numerics.Complex> through = toSeq(MathNet.Numerics.Generate.LinearSpaced(73, near, far)).Map(reached => left ? reached : 2d - reached).Map(reached => (section.Inner(reached) + section.Outer(reached)) / 2d).Strict();
        return Handles.Of(new Motion.Along(count, new Rail(arch.Drawn(through), 2d * stones / near, 2d * stones / far) { Scaling = new ScaleCurve.Power(-1d) }))
            .Drawn(arch.Drawn([section.Inner(along), section.Outer(along)]))
            .Gripped(grip => grip with { Shown = Some(Fits(grip, arch, section.Ring.Crown, 9d) * Fits(grip, arch, section.Length / section.Ring.Count, 10d)) });
    }

    // --- [STONES]

    private static readonly Handle<ArchState> s_crownStone = RingPart(s_keyProjection, static (projection, arch, section, state) => section.Middle.Map(middle =>
        (Handles.Along(projection, new Ray3d(arch.At(section.Outer(1d)), arch.Up)).Drawn(arch.Drawn(section.Face(middle))) with { Appearance = new HandlePaint.Directed(Axes.Z) }).Gripped(grip => grip with {
            Style = s_face, Scroll = Counted(state), Click = Some(state.Press(Keystone, static set => !set)), Shown = Some(Fits(grip, arch, section.Ring.Crown, 6d)),
        })).ToSeq()) with {
            Offered = static state => state.Arch.Ring.Exists(static ring => int.IsOddInteger(ring.Count)), Follows = static state => state.Stone.Keystone ? "click takes it out" : "click sets a keystone",
        };

    private static readonly Handle<ArchState> s_keySides = RingPart(s_keyWidth, static (width, arch, section, _) => section.Middle.Map(middle => Seq(
        Sided(width, arch, section, section.Beds[middle], -1d), Sided(width, arch, section, section.Beds[middle + 1], 1d))).IfNone([])) with {
            Offered = static state => state.Arch.Ring.Exists(static ring => ring.Keystone), Follows = static _ => "of a stone",
        };

    private static Handle Sided(Bound<double> width, Arch arch, RingSection section, double along, double side)
        => (Handles.Of(new Motion.Translate(width, new Plane(arch.At(section.Inner(1d)), side * arch.Span.Frame.XAxis, arch.Up), Axes.X) { Spans = [(Half(arch, section, 0.5), Half(arch, section, 2d))] })
            .Drawn(arch.Drawn([section.Inner(along), section.Outer(along)])) with { Appearance = new HandlePaint.Directed(Axes.X) }).Gripped(grip => grip with { Shown = Some(Fits(grip, arch, section.Ring.Crown, 9d)) });

    private static double Half(Arch arch, RingSection section, double width) => width * section.Length / (2d * (section.Ring.Count - 1d + width)) * arch.Length;

    private static readonly Handle<ArchState> s_stones = RingPart(Thrust, static (_, arch, section, state) => {
        WidgetPart face = new() { Style = s_face, Scroll = Counted(state), Step = Some<Bound>(state.Of(Ring)), Input = new PartInput.Press(state.Press(Thrust, static shown => !shown)) };
        string click = state.Value.Thrust ? "click hides the thrust line" : "click shows the thrust line";
        return toSeq(Range(0, section.Ring.Count)).Filter(stone => section.Middle != Some(stone))
            .Map(stone => new Handle(face with { Readout = Some<Readout>($"Stone {stone + 1} of {section.Ring.Count}\n{click}") })
                .Drawn(arch.Drawn(section.Face(stone))).Gripped(grip => grip with { Shown = Some(Fits(grip, arch, section.Ring.Crown, 6d)) }))
            .Strict();
    });

    // --- [ROW]

    private static readonly Handle<ArchState> s_row = RingPart(s_bays, static (bays, arch, _, state) => [
        Repeated(bays, arch, arch.Span.End + arch.Span.Frame.XAxis * state.Value.Stone.Foot, arch.Span.Frame.XAxis * (arch.Length + double.Max(arch.Pier, 2d * state.Value.Stone.Foot))),
    ]) with { Follows = static state => state.Bays > 1 ? Readout.Of($"pier {Readout.Length(state.Pier)}") : new Readout() };

    private static Handle Repeated(Bound<int> bays, Arch arch, Point3d foot, Vector3d step)
        => (Handles.Of(new Motion.Along(bays, new Rail(new LineCurve(foot, foot + step * 99d), 1d, 100d))).Arrowed(new Plane(Point3d.Origin, arch.Span.Frame.XAxis), 20d) with { Appearance = new HandlePaint.Directed(Axes.X) })
            .Gripped(static grip => grip with { Rank = 3, Style = grip.Style with { Reveal = WidgetReveal.Near(95d) } });

    private static readonly Handle<ArchState> s_between = Part(s_pier, static (pier, arch, _) => [
        (Handles.Along(pier, new Ray3d(arch.Span.End, arch.Span.Frame.XAxis)) with { Appearance = new HandlePaint.Directed(Axes.X) }).Gripped(static grip => grip with { Rank = 2, Style = new WidgetStyle { Reveal = WidgetReveal.Near(90d) } }),
    ]) with { Offered = static state => state.Arch.Ring.IsSome && state.Bays > 1, Follows = static state => $"{state.Bays} bays" };

    // --- [WIDGET]

    public static Seq<Handle<ArchState>> All { get; } = [
        s_crown, s_springings, s_springingLine, s_ring, s_foot, s_slope, s_joints, s_crownStone, s_keySides, s_depth,
        Jambed(s_leftJamb, static span => span.Start, static ring => ring.LeftJamb, -1d), Jambed(s_rightJamb, static span => span.End, static ring => ring.RightJamb, 1d),
        s_turning, s_row, s_between, s_stones, s_types,
        Typed(Crown) with { Offered = static state => state.Type.Crowns.Count > 1 },
        Typed(Lobes) with { Offered = static state => state.Type.Lobes.IsSome },
        Typed(Keystone) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(Joint) with { Offered = static state => state.Arch.Ring.IsSome },
    ];

    private static readonly WidgetStyle s_old = new() {
        Width = Some<Scalar>(1d), Dash = (3d, 3d), Opacity = Some<Scalar>(0.42d), HaloWidth = 0d, Reveal = WidgetReveal.Always,
        Leave = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(220d), Easing.EaseOut),
    };

    private static WidgetStyle Inked(double width) => new() { Width = Some<Scalar>(width), Opacity = Some<Scalar>(0.9d), Reveal = WidgetReveal.Always };

    private static Widget Contour(Arch arch, WidgetStyle style)
        => new(arch.Stood.Map(bay => new WidgetPart(new Primitive.Path(bay.Contour.Map(static at => (ScalarPoint)at).Strict()) { Closed = arch.Ring.IsSome }) { Role = WidgetRole.Line, Style = style }).Strict());

    private static Widget Drafted(Arch arch, ArchDraft draft)
        => Contour(arch, Inked(1.8d))
            + new WidgetPart(new Primitive.Path(arch.Span.Start, arch.Span.End)) { Role = WidgetRole.Line, Style = new WidgetStyle { Width = Some<Scalar>(1d), Dash = (4d, 4d), Opacity = Some<Scalar>(0.75), Reveal = WidgetReveal.Always } }
            + new Widget(draft.Picks.Map(static at => new WidgetPart(new Primitive.Path(at)) { Role = WidgetRole.Handle, Style = Square(0d) with { Extent = Some<Scalar>(6.4), Width = Some<Scalar>(1.4), Reveal = WidgetReveal.Always } }).Strict());

    private static Widget Held(WidgetState<ArchState> state)
        => (state.Value.Draft, state.Held) switch {
            ({ IsSome: true } draft, _) => draft.Map(held => Drafted(state.Value.Arch, held)).IfNone(Widget.Empty),
            (_, true) => Contour(state.Value.Placed, s_old) + Monoid.combine(state.Targets.Map(static held => Contour(held.Arch, Inked(1.3d)))),
            (_, false) => Widget.Empty,
        };

    private static Widget Pinned(WidgetState<ArchState> state)
        => state.Value.Thrust
            ? Monoid.combine(state.Targets.Choose(target =>
                from standing in Standing.Of(target.Arch)
                let bays = target.Arch.Stood
                select Monoid.combine(bays.Map(standing.Drawn)) + (state.Held || target.Relatives.IsSome ? Widget.Empty : bays.Last.Map(standing.Pushing).IfNone(Widget.Empty))))
            : Widget.Empty;

    private static WidgetDefinition<ArchState> Over(params Seq<Handle<ArchState>> handles) {
        WidgetDefinition<ArchState> parts = new(handles);
        return new WidgetDefinition<ArchState>(state => Held(state) + Pinned(state) + parts.Of(state));
    }

    public static WidgetDefinition<ArchState> Definition { get; } = Over(All);

    public static WidgetDefinition<ArchState> Prompted { get; } = Over(s_crown, s_springings);
}
