using System.Globalization;
using System.Linq.Expressions;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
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

    public static Property<ArchState, double> Rise { get; } = Length(
        Property.Of(static (ArchState state) => state.Rise, static (state, rise) => state.Arch.Risen(rise).Map(state.With)),
        static state => (state.Named ? state.Type.Own : state.Type.Reach).Map(reach => reach.Rescaled(state.Span))
            .IfNone(() => Scale.Length.Above(Limit.Of(0.3 * state.Metre * double.Abs(state.Arch.Shape.Rise), ArchReason.SpanFollows)) with { Signed = true }) switch {
                var scale => scale with {
                    Landmarks = scale.Landmarks + (state.Arch.Plumb && state.Type.Family != ArchFamily.Flat
                        ? Shared(state, "crown", other => other.Plumb ? (other.Top - state.Arch.Facing.Origin) * state.Arch.Up : 0d)
                        : []),
                },
            });

    public static Property<ArchState, ArchType> Type { get; } =
        Property.Of(static (ArchState state) => state.Type, static (state, type) => state.With(state.Arch with { Shape = state.Arch.Shape.Taking(type) }) with { Relatives = None }) with {
            Domain = static state => new Domain<ArchType>.Offered(state.Family.Types),
        };

    private static readonly Property<ArchState, ArchFamily> s_family =
        Property.Of(static (ArchState state) => state.Family, static (state, family) => state with { Relatives = Some(family) });

    public static Property<ArchState, ArchCrown> Crown { get; } =
        Property.Of(static (ArchState state) => state.Crown, static (state, crown) => state.With(state.Arch with { Shape = state.Arch.Shape.Crowned(crown) })) with {
            Domain = static state => new Domain<ArchCrown>.Offered(state.Type.Crowns),
        };

    public static Property<ArchState, int> Lobes { get; } = Ruled(
        Property.Of(static (ArchState state) => state.Lobes, static (state, lobes) => state.With(state.Arch with { Shape = state.Arch.Shape.Lobed(lobes) })),
        static _ => Scale.Count.Above(2d));

    // --- [PLACE]

    private static Property<ArchState, double> Spanned(double still)
        => Beside(Own(Length(
            Property.Of(static (ArchState state) => state.Span, (state, span) => state.Spanned(still, (held, foot) => held.Reaching(span, foot))),
            state => Scale.Length.Within(Limit.Of(0.3 * state.Metre, ArchReason.SpanClosed), still is 0.5 ? 1e6 * state.Metre : double.PositiveInfinity) with { Landmarks = Shared(state, "span", static other => other.Length) })), still);

    private static Property<ArchState, double> Headed(double still)
        => Beside(Own(Ruled(
            Property.Of(static (ArchState state) => state.Heading, (state, heading) => state.Spanned(still, (held, foot) => held.Headed(heading, foot))),
            static _ => Scale.Angle with { Curve = new ScaleCurve.Periodic(double.Tau), Low = -double.Pi })), still);

    public static Property<ArchState, double> Span { get; } = Spanned(0d);

    public static Property<ArchState, double> BothFeet { get; } = Spanned(0.5);

    private static readonly Seq<(double Still, Property<ArchState, double> Span, Property<ArchState, double> Heading)> s_feet = [(0d, Span, Headed(0d)), (0.5, BothFeet, Headed(0.5)), (1d, Spanned(1d), Headed(1d))];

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

    public static Property<ArchState, double> Ring { get; } = Length(
        Property.Of(static (ArchState state) => state.Ring, static (state, ring) => state.With(state.Arch with { Ring = ring > 0d ? Some(state.Stone with { Crown = ring }) : None })),
        static state => Scale.Length.Within(Limit.Of(0d, ArchReason.NoStones), Thickest(state)) with { Landmarks = new Landmark(0d, "A line").Cons(Standing.Places(state)) });

    public static Property<ArchState, double> Foot { get; } = Length(
        Stone(static ring => ring.Foot),
        static state => Scale.Length.Within(Limit.Of(state.Ring / 4d, ArchReason.FootBreaks), Thickest(state)) with {
            Landmarks = [new(state.Ring, "As at the crown"), new(1.5 * state.Ring, "Half as thick again")],
        });

    public static Property<ArchState, double> Depth { get; } = Length(
        Property.Of(static (ArchState state) => state.Arch.Ring, static (ArchRing ring) => ring.Depth) with { Write = Some<Func<ArchState, double, Fin<ArchState>>>(static (state, depth) => state.Arch.Deepened(depth).Map(state.With)) },
        static state => Scale.Length.Above(Limit.Of(0.05 * state.Metre, ArchReason.DepthClosed)) with {
            Signed = true, Landmarks = Shared(state, "depth", static other => other.Ring.Map(static ring => ring.Depth).IfNone(0d)) + state.Arch.Wall.Map(static wall => new Landmark(wall.Depth, "Wall thickness")).ToSeq(),
        });

    public static Property<ArchState, int> Count { get; } = Ruled(
        Property.Of(static (ArchState state) => state.Arch.Ring, static (ArchRing ring) => ring.Count),
        static state => (Least: state.Stone.Keystone ? 3d : 1d, Most: double.Min(99d, double.Floor(Around(state) / double.Max(0.05 * state.Metre, 2.5 * state.Stone.Joint)))) switch {
            var (least, most) => Scale.Count.Within(Limit.Of(least, state.Stone.Keystone ? ArchReason.KeystoneAlone : ArchReason.NoStone), Limit.Of(double.Max(least, most), ArchReason.StonesThin)) with { Step = state.Stone.Keystone ? 2d : 1d, Origin = 1d },
        });

    public static Property<ArchState, double> Joint { get; } = Length(
        Stone(static ring => ring.Joint),
        static state => Scale.Length.Within(0d, Limit.Of(Around(state) / (2.5 * state.Stone.Count), ArchReason.JointsWide)));

    public static Property<ArchState, double> Slope { get; } = Ruled(
        Stone(static ring => ring.Slope),
        static _ => Scale.Angle.Within(Limit.Of(double.Pi / 4d, ArchReason.AbutmentFlat), Limit.Of(17d * double.Pi / 36d, ArchReason.AbutmentSteep)) with { Landmarks = [new(double.Pi / 3d, "Equilateral")] });

    public static Property<ArchState, bool> Keystone { get; } = Property.Of(static (ArchState state) => state.Arch.Ring, static (ArchRing ring) => ring.Keystone);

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
        => Ruled(Stone(member), state => (Depth: state.Stone.Depth, Across: other(state.Stone)) switch {
            var (depth, across) => Scale.Angle.Within(
                Limit.Of(double.Max(-double.Pi / 3d, double.Atan2(0.1 * state.Metre - state.Span - depth * double.Tan(across), depth)), ArchReason.JambsCross), Limit.Of(double.Pi / 3d, ArchReason.JambLevel)) with {
                Landmarks = new Landmark(0d, "Square").Cons(double.Abs(across) > 0d ? Seq(new Landmark(-across, "Skew, jambs parallel"), new Landmark(across, "Splay, jambs alike")) : []),
            },
        });

    private static readonly Property<ArchState, double> s_leftJamb = Jamb(static ring => ring.LeftJamb, static ring => ring.RightJamb);

    private static readonly Property<ArchState, double> s_rightJamb = Jamb(static ring => ring.RightJamb, static ring => ring.LeftJamb);

    private static readonly Property<ArchState, double> s_bothJambs = Beside(Jamb(static ring => ring.LeftJamb, static ring => ring.LeftJamb), 0.5) with {
        Write = Some<Func<ArchState, double, Fin<ArchState>>>(static (state, jamb) => state.With(state.Arch with { Ring = state.Arch.Ring.Map(ring => ring with { LeftJamb = jamb, RightJamb = jamb }) })),
    };

    public static Property<ArchState, bool> Thrust { get; } = Property.Of(static (ArchState state) => state.Thrust);

    // --- [GRIPS]

    private static readonly Seq<(double Side, double Still)> s_sides = [(1d, 0d), (-1d, 1d)];

    private static readonly WidgetStyle s_face = new() {
        Width = Some<Scalar>(0d),
        States = HashMap((WidgetStyleState.Hover, new WidgetStyle { Fill = Some<WidgetPaint>(WidgetStyleSheet.Ink.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0.10d))) })),
    };

    private static Handle Squared(Handle handle, double near)
        => handle with { Grip = handle.Grip with { Style = new WidgetStyle { Point = PointStyle.ControlPoint, Extent = Some<Scalar>(6.6d), Reveal = WidgetReveal.Near(near) } } };

    private static Handle Ranked(Handle handle, int rank, Option<Axes> axis = default) => handle with { Axis = axis, Grip = handle.Grip with { Rank = rank } };

    private static Handle Shown(Handle handle, Scalar when) => handle with { Grip = handle.Grip with { Shown = Some(when) } };

    private static Scalar Room(Arch arch, double length, double points) => length >= points * new Scalar.PointAt(WidgetPart.Anchored(arch.Top));

    private static Widget Matching(Point3d from, Point3d to, double width = 1.4d)
        => new WidgetPart(new Primitive.Path(from, to)) { Role = WidgetRole.Caught, Style = new WidgetStyle { Width = Some<Scalar>(width), Dash = width > 2d ? None : MarkDash.Drawn.Pattern, Reveal = WidgetReveal.Always } };

    private static Func<ArchState, Landmark, Widget> Matches(Func<Arch, Arch, Widget> drawn) => (state, mark) => state.Other(mark).Map(other => drawn(state.Arch, other)).IfNone(Widget.Empty);

    private static Widget Pushed(ArchState state) => Standing.Of(state.Arch).Map(standing => standing.Drawn(state.Arch)).IfNone(Widget.Empty);

    private static Option<Bound> Stepped(WidgetState<ArchState> state) => state.Value.Arch.Ring.Map(_ => (Bound)state.Of(Count));

    private static bool Level(ArchState state) => state.Type.Family == ArchFamily.Flat;

    // --- [HANDLES]

    private static readonly Handle<ArchState> s_crown = new Handle<ArchState, double>(Rise, static (rise, state) => [
        Ranked(Handles.Along(rise, new Ray3d(state.Value.Arch.Facing.Origin, state.Value.Arch.Span.Frame.YAxis)), 0, Axes.Z) switch {
            var handle => handle with {
                Grip = handle.Grip with {
                    Click = Some(state.Press(static held => held with { Relatives = held.Relatives.IsSome ? None : Some(held.Type.Family) })),
                    Scroll = state.Value.Type.Lobes.IsSome ? Some<Bound>(state.Of(Lobes)) : Some<Bound>(state.Of(Type)),
                },
            },
        }]) {
        Explanation = static state => SettingOut.Of(state.Arch),
        Matched = Matches(static (arch, other) => Matching(other.Top, arch.Top)),
        Follows = static state => state.Type.Reach.IsSome
            ? string.Create(CultureInfo.CurrentCulture, $"{state.Type.Title}  {double.Abs(state.Arch.Shape.Rise):0.00} of the span{(state.Rise < 0d ? ", turned over" : "")}")
            : Readout.Of($"{state.Type.Title}  span {Readout.Length(state.Span)} follows"),
    };

    private static readonly Handle<ArchState> s_springings = new Handle<ArchState, double>(Span, static (_, state) => s_sides.Bind(side => Seq(
        (Pivot: side.Still, Shown: state.Value.Centered ? (Scalar)0d : 1d - Scalar.Held(KeyModifiers.Primary)),
        (Pivot: 0.5, Shown: state.Value.Centered ? (Scalar)1d : Scalar.Held(KeyModifiers.Primary))).Choose(foot =>
            from held in s_feet.Find(row => row.Still.Equals(state.Value.Turned ? 1d - foot.Pivot : foot.Pivot))
            select Shown(Ranked(Footed(state, held.Span, held.Heading, foot.Pivot, side.Side), 0, Axes.X), foot.Shown))).Strict()) {
        Matched = Matches(static (_, other) => Matching(other.Span.Start, other.Span.End, 2.6d)),
        Follows = static state => Level(state) ? new Readout() : Readout.Of($"rise {Readout.Length(double.Abs(state.Rise))}"),
    };

    private static Handle Footed(WidgetState<ArchState> state, Property<ArchState, double> span, Property<ArchState, double> heading, double pivot, double side) {
        (Arch arch, double share) = (state.Value.Arch, pivot is 0.5 ? 0.5 : 1d);
        Plane plan = arch.Span.Plan(pivot);
        Handle handle = arch.Wall.IsSome
            ? Handles.Along(state.Of(span), new Ray3d(plan.Origin, side * arch.Span.Frame.XAxis), share)
            : Handles.Reach(state.Of(span), state.Of(heading), new Plane(plan.Origin, side * plan.XAxis, side * plan.YAxis), share);
        return handle with { Grip = handle.Grip with { Scroll = state.Value.Dress.IsSome && state.Value.Type.Lobes.IsSome ? Some<Bound>(state.Of(Lobes)) : None } };
    }

    private static readonly Handle<ArchState> s_springingLine = new Handle<ArchState, double>(s_stilt, static (stilt, state) => state.Value.Arch switch {
        var arch => [Shown(Ranked(Handles.Along(stilt, new Ray3d(arch.Span.Frame.Origin, arch.Up)).Drawn(arch.Drawn([new(-0.44, 0d), new(0.44, 0d)])), 5, Axes.Z), Room(arch, 0.88 * arch.Length, 44d))],
    }) {
        Matched = Matches(static (arch, other) => Matching(other.Facing.PointAt(other.Length / 2d, 0d), arch.Facing.PointAt(-arch.Length / 2d, 0d))),
        Follows = static state => Readout.Of($"crown at {Readout.Length(state.Arch.Stilt + double.Abs(state.Rise))}"),
    };

    private static readonly Handle<ArchState> s_ring = new Handle<ArchState, double>(Ring, static (ring, state) => state.Value.Arch switch {
        var arch => [Shown(Ranked(Handles.Outward(ring, arch.Drawn(ArchProfile.Whole(arch.Shape.Profile.Bedding)), arch.Facing)
            .Drawn(arch.Drawn(arch.Section.Map(static section => section.Extrados(0d, 2d)).IfNone(arch.Shape.Profile.Soffit))), 6), Room(arch, arch.Length, 30d)) switch {
                var handle => handle with { Grip = handle.Grip with { Scroll = Stepped(state) } },
            }],
    }) {
        Explanation = Pushed,
        Follows = static state => state.Arch.Ring.IsSome ? Standing.Sentence(state.Arch, Standing.Of(state.Arch)) : "a line, no stones",
    };

    private static readonly Handle<ArchState> s_foot = new Handle<ArchState, double>(Foot, static (foot, state) => state.Value.Arch switch {
        var arch => arch.Section.Map(section => section.Bed(2d) switch {
            var (at, outward) => Ranked(Squared(Handles.Along(foot, new Ray3d(arch.At(at), arch.At(at + outward) - arch.At(at))), 120d), 1),
        }).ToSeq(),
    }) { Offered = static state => state.Arch.Ring.IsSome && !Level(state), Explanation = Pushed, Follows = static state => Standing.Sentence(state.Arch, Standing.Of(state.Arch)) };

    private static readonly Handle<ArchState> s_slope = new Handle<ArchState, double>(Slope, static (slope, state) => state.Value.Arch switch {
        var arch => arch.Section.Map(section => Ranked(Squared(
            Handles.Of(new Motion.Rotate(slope, new Plane(arch.At(-Strokes.Foot), arch.Span.Frame.XAxis, arch.Up))).Drawn(new Rhino.Geometry.Point(arch.At(section.Outer(2d)))), 120d), 1, Axes.X)).ToSeq(),
    }) {
        Offered = static state => state.Arch.Ring.IsSome && Level(state), Explanation = static state => SettingOut.Of(state.Arch),
        Follows = static state => Readout.Of($"joints meet {Readout.Length(state.Span / 2d * double.Tan(state.Stone.Slope))} below"),
    };

    private static readonly Handle<ArchState> s_joints = new Handle<ArchState, int>(Count, static (count, state) => (
        from section in state.Value.Arch.Section
        let ends = count.Domain is Domain<int>.Measured { Scale: var scale } ? scale : Scale.Count
        let middle = section.Ring.Keystone ? section.Middle : None
        select toSeq(Range(1, int.Max(0, section.Ring.Count - 1)))
            .Filter(joint => middle.ForAll(stone => joint != stone && joint != stone + 1))
            .Map(joint => Jointed(state.Value.Arch, section, count, (ends.Low, ends.High), joint)).Strict()).IfNone([])) {
        Offered = static state => state.Arch.Ring.IsSome, Explanation = static state => SettingOut.Joints(state.Arch),
        Follows = static state => Readout.Of($"{Readout.Length(Around(state) / state.Stone.Count)} each"),
    };

    private static Handle Jointed(Arch arch, RingSection section, Bound<int> count, (double Least, double Most) ends, int joint) {
        bool left = 2 * joint <= section.Ring.Count;
        int stones = left ? joint : section.Ring.Count - joint;
        (double near, double far) = (2d * stones / ends.Most, double.Min(2d, 2d * stones / ends.Least));
        Seq<System.Numerics.Complex> through = toSeq(MathNet.Numerics.Generate.LinearSpaced(73, near, far)).Map(along => left ? along : 2d - along).Map(along => (section.Inner(along) + section.Outer(along)) / 2d).Strict();
        return Shown(
            Ranked(Handles.Of(new Motion.Along(count, new Rail(arch.Drawn(through), 2d * stones / near, 2d * stones / far) { Scaling = new ScaleCurve.Power(-1d) }))
                .Drawn(arch.Drawn([section.Inner(section.Beds[joint]), section.Outer(section.Beds[joint])])), 7),
            Room(arch, section.Ring.Crown * arch.Length, 9d) * Room(arch, section.Length * arch.Length / section.Ring.Count, 10d));
    }

    private static readonly Handle<ArchState> s_crownStone = new Handle<ArchState, double>(s_keyProjection, static (projection, state) => (
        from arch in Some(state.Value.Arch)
        from section in arch.Section
        from middle in section.Middle
        select Seq(Shown(Ranked(Handles.Along(projection, new Ray3d(arch.At(section.Outer(1d)), arch.Up)).Drawn(arch.Drawn(section.Stone(middle))), 8, Axes.Z), Room(arch, section.Ring.Crown * arch.Length, 6d)) switch {
            var handle => handle with { Grip = handle.Grip with { Style = s_face, Scroll = Stepped(state), Click = Some(state.Press(Keystone, static set => !set)) } },
        })).IfNone([])) {
        Offered = static state => state.Arch.Ring.Exists(static ring => int.IsOddInteger(ring.Count)), Follows = static state => state.Stone.Keystone ? "click takes it out" : "click sets a keystone",
    };

    private static readonly Handle<ArchState> s_keySides = new Handle<ArchState, double>(s_keyWidth, static (width, state) => (
        from arch in Some(state.Value.Arch)
        from section in arch.Section
        from middle in section.Middle
        let reach = fun((double share) => share * section.Length / (2d * (section.Ring.Count - 1d + share)) * arch.Length)
        select Seq((Joint: middle, Side: -1d), (Joint: middle + 1, Side: 1d)).Map(key => Shown(Ranked(
            Handles.Of(new Motion.Translate(width, new Plane(arch.At(section.Inner(1d)), key.Side * arch.Span.Frame.XAxis, arch.Up), Axes.X) { Spans = [(reach(0.5), reach(2d))] })
                .Drawn(arch.Drawn([section.Inner(section.Beds[key.Joint]), section.Outer(section.Beds[key.Joint])])), 6, Axes.X), Room(arch, section.Ring.Crown * arch.Length, 9d))).Strict()).IfNone([])) {
        Offered = static state => state.Arch.Ring.Exists(static ring => ring.Keystone), Follows = static _ => "of a stone",
    };

    private static readonly Handle<ArchState> s_depth = new Handle<ArchState, double>(Depth, static (depth, state) => state.Value.Arch switch {
        var arch => arch.Section.Map(section => arch.At(section.Outer(0d)) - arch.Up * (arch.Stilt + section.Outer(0d).Imaginary * arch.Length)).Map(corner =>
            Ranked(Handles.Along(depth, new Ray3d(corner, arch.Inward)).Arrowed(new Plane(corner, arch.Inward)), 2, Axes.Y) switch {
                var handle => handle with { Grip = handle.Grip with { Style = handle.Grip.Style with { Reveal = WidgetReveal.Near(130d) } } },
            }).ToSeq(),
    }) {
        Offered = static state => state.Arch.Ring.IsSome,
        Matched = Matches(static (_, other) => Matching(other.Span.Start, other.Span.Start + other.Inward * other.Ring.Map(static ring => ring.Depth).IfNone(0d), 3d)),
        Follows = static state => state.Depth < 0d ? "on the other side" : new Readout(),
    };

    private static Handle<ArchState> Jambed(Property<ArchState, double> jamb, double side)
        => new Handle<ArchState, double>(jamb, (_, state) => Seq(
            (Value: jamb, Shown: 1d - Scalar.Held(KeyModifiers.Primary)), (Value: s_bothJambs, Shown: Scalar.Held(KeyModifiers.Primary))).Map(row => state.Value switch {
                { Arch: var arch, Stone: var ring } => (Front: side < 0d ? arch.Span.Start : arch.Span.End, Away: side * arch.Span.Frame.XAxis, Angle: side < 0d ? ring.LeftJamb : ring.RightJamb) switch {
                    var (front, away, angle) => Shown(Ranked(Squared(
                        Handles.Of(new Motion.Rotate(state.Of(row.Value), new Plane(front, arch.Inward, away))).Drawn(new Rhino.Geometry.Point(front + arch.Inward * ring.Depth + away * (ring.Depth * double.Tan(angle)))), 100d), 4, Axes.X), row.Shown),
                },
            }).Strict()) {
            Offered = static state => state.Arch.Ring.IsSome, Explanation = static state => SettingOut.Plan(state.Arch),
            Follows = static state => Readout.Of($"{Readout.Length(state.Span + state.Stone.Splay(state.Stone.Depth))} at the back"),
        };

    private static readonly Handle<ArchState> s_turning = new Handle<ArchState, double>(s_tilt, static (tilt, state) => state.Value.Arch.Span.Turning.Map(turning => {
        double radius = double.Max(state.Value.Arch.Stilt + double.Abs(state.Value.Rise), state.Value.Span / 4d);
        Scalar point = new Scalar.PointAt(WidgetPart.Anchored(state.Value.Arch.Top)) / radius;
        Handle handle = Ranked(Handles.Of(new Motion.Rotate(tilt, turning)), 3, Axes.X);
        return handle with {
            Graduations = Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees),
            Grip = handle.Grip with {
                Primitives = [new Primitive.Sector(turning, radius, 18d * point, 42d * point) { Start = DimensionStyle.ArrowType.SolidTriangle, End = DimensionStyle.ArrowType.SolidTriangle }],
                Frame = new PartFrame.Model(Plane.WorldXY), Role = WidgetRole.Axis, Style = new WidgetStyle { Reveal = WidgetReveal.Near(90d) },
            },
        };
    }).ToSeq()) { Offered = static state => state.Arch.Span.Tilt.IsSome };

    private static readonly Handle<ArchState> s_row = new Handle<ArchState, int>(s_bays, static (bays, state) => state.Value switch {
        { Arch: var arch, Stone: var ring } => (Foot: arch.Span.End + arch.Span.Frame.XAxis * ring.Foot, Step: arch.Length + double.Max(arch.Pier, 2d * ring.Foot)) switch {
            var (foot, step) => [Ranked(Handles.Of(new Motion.Along(bays, new Rail(new LineCurve(foot, foot + arch.Span.Frame.XAxis * (99d * step)), 1d, 100d)))
                .Arrowed(new Plane(Point3d.Origin, arch.Span.Frame.XAxis), 20d), 3, Axes.X) switch {
                    var handle => handle with { Grip = handle.Grip with { Style = handle.Grip.Style with { Reveal = WidgetReveal.Near(95d) } } },
                }],
        },
    }) { Offered = static state => state.Arch.Ring.IsSome, Follows = static state => state.Bays > 1 ? Readout.Of($"pier {Readout.Length(state.Pier)}") : new Readout() };

    private static readonly Handle<ArchState> s_between = new Handle<ArchState, double>(s_pier, static (pier, state) => [
        Ranked(Handles.Along(pier, new Ray3d(state.Value.Arch.Span.End, state.Value.Arch.Span.Frame.XAxis)), 2, Axes.X) switch {
            var handle => handle with { Grip = handle.Grip with { Style = new WidgetStyle { Reveal = WidgetReveal.Near(90d) } } },
        }]) { Offered = static state => state.Arch.Ring.IsSome && state.Bays > 1, Follows = static state => $"{state.Bays} bays" };

    private static readonly Handle<ArchState> s_stones = new Handle<ArchState, bool>(Thrust, static (_, state) => state.Value.Arch switch {
        var arch => arch.Section.Map(section => toSeq(Range(0, section.Ring.Count)).Filter(stone => section.Middle != Some(stone)).Map(stone => new Handle(new WidgetPart(new Primitive.Geometry(arch.Drawn(section.Stone(stone)))) {
            Role = WidgetRole.Edge, Style = s_face, Rank = 9, Scroll = Stepped(state), Shown = Some(Room(arch, section.Ring.Crown * arch.Length, 6d)),
            Input = new PartInput.Press(state.Press(Thrust, static shown => !shown)),
            Readout = Some<Readout>($"Stone {stone + 1} of {section.Ring.Count}\n{(state.Value.Thrust ? "click hides the thrust line" : "click shows the thrust line")}"),
        })).Strict()).IfNone([]),
    }) { Offered = static state => state.Arch.Ring.IsSome };

    private static readonly Handle<ArchState> s_types = new Handle<ArchState, ArchType>(Type, static (type, state) => Offering(state, type, static type => type, new Vector2d(34d, 3d), new Vector2d(46d, 40d))
        + Offering(state, state.Of(s_family), static family => family.Types[0], new Vector2d(34d, -27d), new Vector2d(31d, 27d)));

    private static Seq<Handle> Offering<T>(WidgetState<ArchState> state, Bound<T> choice, Func<T, ArchType> shown, Vector2d offset, Vector2d size) where T : notnull
        => state.Value switch {
            { Relatives.IsSome: true, Arch: var arch } when !state.Held => Handles.Strip(choice, (ScalarPoint)arch.Top, arch.Facing, item => arch.Drawn(arch.Shape.Taking(shown(item)).Profile.Soffit), offset, size),
            _ => [],
        };

    private static Handle<ArchState, T> Typed<T>(Property<ArchState, T> value) where T : notnull => new(value, static (_, _) => []);

    public static Seq<Handle<ArchState>> All { get; } = [
        s_crown, s_springings, s_springingLine, s_ring, s_foot, s_slope, s_joints, s_crownStone, s_keySides, s_depth, Jambed(s_leftJamb, -1d), Jambed(s_rightJamb, 1d), s_turning, s_row, s_between, s_stones, s_types,
        Typed(Crown) with { Offered = static state => state.Type.Crowns.Count > 1 },
        Typed(Lobes) with { Offered = static state => state.Type.Lobes.IsSome },
        Typed(Keystone) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(Joint) with { Offered = static state => state.Arch.Ring.IsSome },
    ];

    // --- [WIDGET]

    private static readonly WidgetStyle s_old = new() { Width = Some<Scalar>(1d), Dash = (3d, 3d), Opacity = Some<Scalar>(0.42d), HaloWidth = 0d, Reveal = WidgetReveal.Always };

    private static WidgetStyle Inked(double width) => new() { Width = Some<Scalar>(width), Opacity = Some<Scalar>(0.9d), Reveal = WidgetReveal.Always };

    private static Widget Contour(Arch arch, WidgetStyle style)
        => arch.Row.Frames(arch).Map(frames => frames.Fold(Widget.Empty, (widget, frame) => widget
            + new WidgetPart(new Primitive.Path(arch.Section.Map(static section => section.Outline).IfNone(arch.Shape.Profile.Soffit)
                .Map(at => (ScalarPoint)(Transform.PlaneToPlane(arch.Span.Frame, frame) * arch.At(at))).Strict()) { Closed = arch.Ring.IsSome }) { Role = WidgetRole.Line, Style = style })).IfFail(Widget.Empty);

    private static WidgetDefinition<ArchState> Over(Seq<Handle<ArchState>> handles)
        => new WidgetDefinition<ArchState>(handles) switch {
            var parts => parts with {
                Of = state => (state.Held && state.Value.Dress.IsNone ? Contour(state.Value.Placed, s_old) : Widget.Empty)
                    + (state.Held || state.Value.Dress.IsSome ? state.Targets.Fold(Widget.Empty, (widget, held) => widget + Contour(held.Arch, Inked(held.Dress.IsSome ? 1.8d : 1.3d))) : Widget.Empty)
                    + (state.Value.Thrust ? Standing.Of(state.Value.Arch).Map(standing => standing.Drawn(state.Value.Arch) + standing.Pushing(state.Value.Arch)).IfNone(Widget.Empty) : Widget.Empty)
                    + parts.Of(state),
            },
        };

    public static WidgetDefinition<ArchState> Definition { get; } = Over(All);

    public static WidgetDefinition<ArchState> Placing { get; } = Over([s_crown, s_springings]);
}
