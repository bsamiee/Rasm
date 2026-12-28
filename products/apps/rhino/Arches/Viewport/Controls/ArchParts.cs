using System.ComponentModel;
using System.Globalization;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using Arches.Placement;
using Arches.Viewport.Drawing;
using Arches.Viewport.Inspection;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Input;
using Rhino.Display;
using Rhino.DocObjects;

namespace Arches.Viewport.Controls;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchParts {
    private static readonly ICache<(Arch Arch, RingSection Section, double From, double To), Seq<(int Index, Track Track, Line Bed)>> s_jointTracks =
        new ConcurrentLruBuilder<(Arch, RingSection, double, double), Seq<(int, Track, Line)>>().WithCapacity(32).WithAtomicGetOrAdd().Build();

    private static readonly ConditionalWeakTable<Arch, Lazy<(Option<Track> Bays, Option<Track> Pier)>> s_rowTracks = [];

    // --- [GRIPS]

    private static readonly WidgetStyle s_engaged = new() { States = GuideDrawing.Hot(new WidgetStyle { Stroke = Some<WidgetPaint>(GuideDrawing.Active) }) };

    private static PropertyHandle<ArchState, T> Part<T>(Property<ArchState, T> value, Func<Bound<T>, Arch, WidgetState<ArchState>, Seq<Handle>> placed) where T : notnull
        => new(value, (bound, state) => placed(bound, state.Value.Arch, state).Map(static handle => handle.Gripped(static grip => grip with {
            Style = s_engaged.Combine(grip.Style),
            Readout = grip.Readout.Map(readout => readout.Numbers(number =>
                number.Sized(grip.In(WidgetStyleState.Pressed).Max(grip.In(WidgetStyleState.Faulted)).Choose(20d, 17.5d)))),
        }) with {
            Paint = handle.Paint | Some<WidgetPaint>(GuideDrawing.Active),
            Feedback = (GuideDrawing.Caught, GuideDrawing.Fault),
        })
            .Map(handle => ArchParameters.Incremented(state, handle)));

    private static PropertyHandle<ArchState, T> RingPart<T>(Property<ArchState, T> value, Func<Bound<T>, Arch, RingSection, WidgetState<ArchState>, Seq<Handle>> placed) where T : notnull
        => Part(value, (bound, arch, state) => (from bay in arch.Standard
                                                from section in bay.Section
                                                select placed(bound, bay, section, state)).IfNone([]))
            with { Offered = static state => state.Arch.Ring.IsSome };

    private static PropertyHandle<ArchState, T> Typed<T>(Property<ArchState, T> value) where T : notnull => new(value, static (_, _) => []);

    private static readonly Key.Named s_stone = new(nameof(ArchParameters.Thrust));
    private static readonly WidgetStyle s_face = new() {
        Width = Some<Scalar>(0d), HaloWidth = 0d, PickboxRadius = 8d, Fill = WidgetStyleSheet.Tint(GuideDrawing.Active, 0d),
        States = GuideDrawing.Hot(WidgetStyle.Empty.Stroked(GuideDrawing.Active, 1.5d) with { WidthFactor = 1d, Fill = WidgetStyleSheet.Tint(GuideDrawing.Active, 0.13d) }),
    };

    internal static Option<int> HoveredStone(Option<Key> hovered)
        => hovered.Bind(static key => key is Key.Path { Segments: [.., Key.Named group, Key.Ordinal { Index: <= int.MaxValue and var index }] }
            && group == s_stone ? Some((int)index) : None);

    internal static Option<Key> Field(WidgetState<ArchState> widget)
        => widget.Field.Map(static held => held.Target).Filter(key => key.Within(widget.Of(ArchParameters.Joint).Key)
            || key.Within(widget.Of(ArchParameters.StoneCount).Key));

    internal static Option<Key> Target(WidgetState<ArchState> widget)
        => Field(widget) || (widget.Held ? widget.Captured : widget.Hovered || widget.Focus.Map(static held => held.Target));

    internal static Option<int> HoveredBed(WidgetState<ArchState> widget) {
        Option<Key> target = Target(widget);
        return HoveredStone(target).IsNone ? target.Bind(key => key is Key.Path { Segments: [.., Key.Ordinal { Index: <= int.MaxValue and var index }] }
            ? widget.Value.Arch.Ring.Bind(ring => Bed(key, (int)index, ring.Count)) : None) : None;

        Option<int> Bed(Key key, int selected, int count) => key switch {
            _ when key.Within(widget.Of(ArchParameters.Foot).Key) => Some(selected is 0 ? 0 : count),
            _ when key.Within(widget.Of(ArchParameters.KeyWidth).Key) || key.Within(widget.Of(ArchParameters.Joint).Key) => selected > 0 && selected < count ? Some(selected) : None,
            _ when count > 1 && key.Within(widget.Of(ArchParameters.StoneCount).Key) => Moved(selected, count),
            _ => None,
        };

        Option<int> Moved(int selected, int count) {
            int prior = widget.Holds(ArchParameters.StoneCount) ? widget.Value.Placed.Ring.Map(static ring => ring.Count).IfNone(count) : count;
            bool left = selected <= prior / 2;
            int carried = left ? selected : count - (prior - selected);
            return (left ? carried > 0 && carried <= count / 2 : carried > count / 2 && carried < count) ? Some(carried) : None;
        }
    }

    private static WidgetPart Near(WidgetPart grip, int rank, double pickbox, double near)
        => grip with { Rank = rank, Style = grip.Style with { PickboxRadius = pickbox, Reveal = WidgetReveal.Near(near) } };

    private static WidgetPart Square(WidgetPart grip, int rank, double pickbox, double near)
        => Near(grip with { Style = new WidgetStyle { Point = PointStyle.ControlPoint, Extent = Some<Scalar>(6.6d) } }, rank, pickbox, near);

    private static Handle Barred(Handle handle, Point3d middle, Vector3d half, int rank, double pickbox, double near, Func<WidgetPart, Scalar> shown)
        => handle.Drawn(new PartFrame.Model(Plane.WorldXY with { Origin = middle }), new Primitive.Path(Point3d.Origin - half, Point3d.Origin + half))
            .Gripped(grip => Near(grip, rank, pickbox, near) with { Role = WidgetRole.Edge, Shown = Some(shown(grip)) });

    private static Handle Quiet(Handle handle, int rank, double pickbox, double near)
        => (handle with { Paint = Some<WidgetPaint>(GuideDrawing.Ink) }).Gripped(grip => Near(grip, rank, pickbox, near));

    private static Scalar Fits(WidgetPart grip, Arch arch, double share, double points) => share * arch.Length >= points * grip.PointLength();

    private static Readout StoneCount(Bound<int> count)
        => Readout.Field(count, new Notation.Number(0) { Suffix = $" {LocalText.Of("stones").Local}" }, 'N').Weighted(Font.FontWeight.Normal);


    private static Func<ArchState, Detent, Widget> Matches(Func<Arch, Arch, Widget> drawn) => (state, mark) => state.Other(mark).Map(other => drawn(state.Arch, other)).IfNone(Widget.Empty);

    private static WidgetPart Caught(Point3d from, Point3d to, double width, Option<DashPattern> dash = default)
        => new(new Primitive.Path(from, to)) { Role = WidgetRole.Caught, Style = new WidgetStyle { Width = Some<Scalar>(width), Dash = dash, Reveal = WidgetReveal.Always } };

    // --- [OUTLINE]

    private static readonly WidgetStyle s_primary = new() {
        Extent = Some<Scalar>(7.3d), Width = Some<Scalar>(1.45d), Opacity = Some<Scalar>(0.68d),
        States = toHashMap(Seq(WidgetStyleState.Hover, WidgetStyleState.Focused, WidgetStyleState.Pressed, WidgetStyleState.Faulted)
            .Map(static state => (state, WidgetStyle.Empty.Faded(1d)))),
    };

    internal static double Climb(Arch arch) => arch.Shape.Profile.Foiled ? arch.Shape.Profile.Rise / double.Abs(arch.Shape.Rise) : 1d;

    internal static PropertyHandle<ArchState> Crown(Option<DraftingAids> aids) => Part(ArchParameters.Rise, (rise, arch, state) => {
        ArchState held = state.Value;
        Handle crown = Handles.Along(rise, new Ray3d(arch.Facing.Origin, arch.Span.Frame.YAxis), Climb(arch)).Gripped(grip => grip with {
            Rank = 0,
            Style = s_primary.Combine(grip.Style) with { PickboxRadius = 12d },
            Click = held.Draft.IsNone && held.Leads ? Some(ArchMenu.Toggle(state)) : None,
            Scroll = held.Type.Lobes.IsSome ? Some<Bound>(state.Of(ArchParameters.Lobes)) : Some<Bound>(state.Of(ArchParameters.Type)),
            Tooltip = held.Draft.IsSome ? None : Some((held.Leads, held.Type.Lobes.IsSome) switch {
                (true, true) => "Click for shapes · Scroll for lobes",
                (true, false) => "Click for shapes · Scroll to change type",
                (false, true) => "Scroll for lobes",
                (false, false) => "Scroll to change type",
            }),
        });
        return Construction.Across(state, rise, crown, aids);
    }) with {
        Alongside = static state => GuideDrawing.SettingOutBeside(state.Arch),
    };

    private static readonly PropertyHandle<ArchState> s_springings = Part(ArchParameters.Span, static (_, arch, state) => state.Value.Draft.Exists(static draft => draft.Centered)
        ? [Footed(arch, state, 0.5, 1d), Footed(arch, state, 0.5, -1d)]
        : Handles.Paired(KeyModifiers.Primary, [Footed(arch, state, 0d, 1d), Footed(arch, state, 1d, -1d)], [Footed(arch, state, 0.5, 1d), Footed(arch, state, 0.5, -1d)])) with {
        Matched = Matches(static (_, other) => Caught(other.Span.Start, other.Span.End, 2.6d)),
        Follows = static state => state.Arch.Row.Rail.IsSome ? ArchReason.CurveSetsSpan.Message
            : state.Type.HasSkewback ? new Readout() : Readout.Of($"rise {Readout.Length(double.Abs(state.Rise))}"),
    };

    private static Handle Footed(Arch arch, WidgetState<ArchState> state, double still, double side) {
        ArchState held = state.Value;
        (Property<ArchState, double> span, Property<ArchState, double> heading) = ArchParameters.Feet[(int)(2d * (held.Turned ? 1d - still : still))];
        Plane plan = held.Springings.Plan(still);
        Ray3d along = new(plan.Origin, side * held.Springings.Frame.XAxis);
        double share = side > 0d ? 1d - still : still;
        Plane Sided(Plane frame) => new(plan.Origin, side * frame.XAxis, side * frame.YAxis);
        Option<ArchDraft> draft = held.Draft.Filter(static prior => !prior.SpanPicked);
        Handle placed = draft.Bind(static prior => prior.Construction).Match(
            Some: construction => Handles.Reach(state.Of(span), state.Of(ConstructionHeading(heading, construction, still)), Sided(construction), share),
            None: () => draft.Exists(static prior => prior.AlongFace) ? Handles.Along(state.Of(AcrossFace(span, still)), along, share)
                : arch.Wall.IsSome || arch.Row.Rail.IsSome || double.Abs(along.Direction.Z) > Rhino.RhinoMath.SqrtEpsilon ? Handles.Along(state.Of(span), along, share)
                    : Handles.Reach(state.Of(span), state.Of(heading), Sided(plan), share));
        return placed.Gripped(grip => grip with {
            Rank = 0,
            HoverInstance = new Key.Position(side < 0d ? 0u : 1u),
            Style = s_primary.Combine(grip.Style) with { PickboxRadius = 14d },
            Scroll = held.Draft.IsSome && held.Type.Lobes.IsSome ? Some<Bound>(state.Of(ArchParameters.Lobes)) : None,
        });
    }

    private static Property<ArchState, double> ConstructionHeading(Property<ArchState, double> heading, Plane plane, double still)
        => new(heading.Key, heading.Name, state => Some(state.Springings.HeadingIn(plane))) {
            Domain = heading.Domain,
            Write = Some<Func<ArchState, double, Fin<ArchState>>>((state, angle) =>
                state.Spanned(still, (span, anchor) => span.Headed(angle, anchor, plane))),
        };

    private static Property<ArchState, double> AcrossFace(Property<ArchState, double> span, double still)
        => span with {
            Domain = state => span.Domain(state) switch {
                Domain<double>.Measured measured => measured with { Scale = measured.Scale with { Signed = true } },
                var domain => domain,
            },
            Write = Some<Func<ArchState, double, Fin<ArchState>>>((state, distance) =>
                state.Spanned(still, (held, anchor) => held.Across(distance / state.Metres, anchor))),
        };

    private static readonly PropertyHandle<ArchState> s_ramp = Part(ArchParameters.Ramp, Ramped) with {
        Explanation = static state => GuideDrawing.SettingOutOf(state.Arch) + Construction.Courses(state),
    };

    private static Seq<Handle> Ramped(Bound<double> _, Arch arch, WidgetState<ArchState> state)
        => Seq((Left: true, Ground: arch.Span.Start), (Left: false, Ground: arch.Span.End)).Map(end => {
            (bool left, Point3d ground) = end;
            Plane plane = new(arch.Foot(left), arch.Up, arch.Span.Frame.XAxis);
            return Handles.Along(state.Of(ArchParameters.Springing(left)), new Ray3d(ground, arch.Up))
                .Drawn(new PartFrame.Sized(plane), Arrow(10d, 30d), Bar(10d, 5d))
                .Gripped(grip => Near(grip, 1, 9d, 90d) with {
                    Role = WidgetRole.Axis,
                    HoverInstance = new Key.Position(left ? 0u : 1u),
                    Tooltip = "Pull this foot up or down. The other stays in place",
                });
        });

    private static Seq<Handle> SpringingLine(Bound<double> stilt, Arch arch, WidgetState<ArchState> _)
        => [Barred(Handles.Along(stilt, new Ray3d(arch.Span.Frame.Origin + arch.Up * (arch.Springing - arch.Stilt), arch.Up)), arch.Facing.Origin, 0.44d * (arch.Foot(left: false) - arch.Foot(left: true)), 5, 7d, 18d, grip => Fits(grip, arch, 0.88d, 44d))];

    private static Seq<Handle> Turning(Bound<double> tilt, Arch arch, WidgetState<ArchState> _)
        => arch.Span.Turning.ToSeq().Bind(turning => Handles.InSight(Seq(1d, -1d).Map(side =>
            Turned(tilt, arch, turning, double.Max(arch.Springing + arch.Shape.Profile.Rise * arch.Length, arch.Length / 4d), side))));

    private static Handle Turned(Bound<double> tilt, Arch arch, Plane turning, double radius, double side) {
        Handle handle = Handles.Of(new PartMotion.Rotate(tilt, turning)).Gripped(grip => grip with {
            Frame = new PartFrame.Model(turning with { Origin = turning.PointAt(radius, 0d) }),
            Primitives = [new Primitive.Sector(Plane.WorldXY with { Origin = new Point3d(-radius, 0d, 0d) }, radius,
                double.Min(side * 18d, side * 42d) / radius * grip.PointLength(), double.Max(side * 18d, side * 42d) / radius * grip.PointLength()) {
                Start = DimensionStyle.ArrowType.SolidTriangle, End = DimensionStyle.ArrowType.SolidTriangle,
            }],
            Role = WidgetRole.Axis,
            Rank = 3,
            Style = new WidgetStyle { PickboxRadius = 13d, Reveal = WidgetReveal.Near(90d) },
            Shown = Some(Fits(grip, arch, radius / arch.Length, 90d)),
        });
        return handle with { Middle = ScalarPoint.Polar(turning, radius, (Scalar)tilt + side * 30d / radius * handle.Grip.PointLength()) };
    }

    private static Seq<Handle> Row(Bound<int> bays, Arch arch, WidgetState<ArchState> _) {
        Vector3d along = arch.Span.Frame.XAxis;
        double pitch = arch.Length + arch.Pier;
        Point3d end = arch.Stood.Last.Map(static bay => bay.Span.End).IfNone(arch.Span.End);
        Ray3d ray = new(end + along * (arch.Ring.Map(static ring => ring.Foot).IfNone(0d) - pitch * arch.Row.Bays), along);
        return (arch.Row.Rail.IsNone ? Some(Handles.Along(bays, ray, pitch).Arrowed(new Plane(ray.Position, ray.Direction), 20d))
            : RowTracks(arch).Bays.Map(curve => Handles.Of(new PartMotion.Along(bays, curve) { FollowsTangent = true }).Arrowed(new Plane(Point3d.Origin, Vector3d.XAxis), 20d)))
            .ToSeq().Map(static handle => Quiet(handle, 3, 15d, 95d));
    }

    private static Seq<Handle> Piers(Bound<double> pier, Arch arch, WidgetState<ArchState> state)
        => (arch.Row.Rail.IsNone ? Some(Handles.Along(pier, new Ray3d(PierStart(arch), arch.Span.Frame.XAxis)))
            : RowTracks(arch).Pier.Map(curve => Handles.Of(new PartMotion.Along(pier, curve)))).ToSeq().Map(static handle => Quiet(handle, 2, 12d, 90d))
            + (state.Value.Touched ? arch.Stood.Zip(arch.Stood.Tail).Map((bays, index) => PierPlace(state, bays.First, bays.Second, index)) : []);

    private static Handle PierPlace(WidgetState<ArchState> state, Arch before, Arch after, int index) {
        Vector3d along = before.Span.Frame.XAxis;
        double middle = (after.Span.Start - before.Span.End) * along / 2d;
        return Quiet(Handles.Along(state.Of(ArchParameters.PierPlace(index)), new Ray3d(before.Foot(left: false) + (middle - before.Length) * along, along))
            .Drawn(new PartFrame.Sized(new Plane(before.Foot(left: false) + middle * along, along, before.Up)),
                new Primitive.Path(new Point3d(-13d, 0d, 0d), new Point3d(13d, 0d, 0d)) { Start = DimensionStyle.ArrowType.SolidTriangle, End = DimensionStyle.ArrowType.SolidTriangle })
            .Gripped(static grip => grip with { Role = WidgetRole.Axis, Tooltip = "Drag to move the pier. The openings on both sides give and take" }), 1, 13d, 95d) with {
            Follows = Readout.Of($"{Readout.Length(after.Length)} beyond the pier"),
        };
    }

    private static Point3d PierStart(Arch arch) => arch.Stood.At(arch.PierBay).Map(static bay => bay.Span.End).IfNone(arch.Span.End);

    private static (Option<Track> Bays, Option<Track> Pier) RowTracks(Arch arch)
        => s_rowTracks.GetValue(arch, static held => new(() => held.Row.Rail
            .Bind(rail => rail.Read(curve => CurvedTracks(held, curve)).ToOption()).IfNone(default((Option<Track>, Option<Track>))))).Value;

    private static Fin<(Option<Track> Bays, Option<Track> Pier)> CurvedTracks(Arch arch, Curve curve) {
        double length = curve.GetLength();
        int count = arch.Row.Bays;
        double Foot(Point3d point) => curve.ClosestPoint(point, out double parameter)
            ? parameter <= curve.Domain.T0 ? 0d : curve.GetLength(new Interval(curve.Domain.T0, parameter)) : 0d;
        double first = Foot(PierStart(arch));
        double second = arch.Stood.At(arch.PierBay + 1).Map(bay => Foot(bay.Span.Start)).IfNone(first);
        double gap = count > 1 ? double.Max(second - first, 0d) : arch.Pier;
        double minimum = double.Min(arch.PierLimit, arch.Pier);
        double maxPier = count > 1 ? (length - count * Rhino.RhinoMath.ZeroTolerance) / (count - 1d) : 0d;
        int maxBays = gap > 0d ? int.Min(arch.RowCapacity, int.CreateSaturating(1d + length / gap)) : arch.RowCapacity;
        int divisions = int.Log2(arch.RowCapacity) + 2;
        Option<Track> Spaced(double low, double current, double high, Func<double, double> even, Func<double, double> location)
            => high > low && current >= low && current <= high
                ? Track.Through(toSeq(Generate.LinearSpacedMap(divisions + 1, even(low), even(high), even)
                .Append(low).Append(current).Append(high).Where(at => at >= low && at <= high).Distinct().Order().Select(at => {
                    double along = double.Clamp(location(at), 0d, length);
                    return (At: at, Point: along <= 0d ? curve.PointAtStart : along >= length ? curve.PointAtEnd : curve.PointAtLength(along));
                }).DistinctBy(static point => point.Point)).Strict()) : None;

        static double Inverse(double value) => 1d / value;
        return (Spaced(1d, count, int.Max(count, maxBays), Inverse, at => first + (length + gap) * (1d / at - 1d / count)),
            count > 1 ? Spaced(minimum, arch.Pier, maxPier, identity, at => second + (at - arch.Pier) / count) : None);
    }

    // --- [RING]

    private static Seq<Handle> Ring(Bound<double> ring, Arch arch, WidgetState<ArchState> state) {
        Option<RingSection> section = arch.Section;
        Plane outward = new(arch.Facing.Origin, -arch.Facing.ZAxis);
        Track bedding = section.Filter(_ => arch.Ramp is 0d).Bind(static held => held.Aim).Map(Swung).Filter(static arc => arc.IsValid)
            .Match(Track.Along, () => new Track(GuideDrawing.Path(arch.At(arch.Shape.Profile.Bedding.Sampled())), 0d, 1d));
        Seq<Point3d> outline = arch.At(section.Map(static held => held.Extrados(0d, 2d)).IfNone(() => arch.Shape.Profile.Line.Sampled()));
        Primitive.Path silhouette = GuideDrawing.Path(outline);
        Point3d gripOrigin = outline[outline.Count / 3];
        PartMotion.Outward pull = new(ring, bedding, outward) { Origin = Some<ScalarPoint>(gripOrigin) };
        Handle handle = section.Filter(static held => held.Aim.IsNone && held.Ring.Taper is not 1d).Map(held => {
            WidgetPart Station(Track track) => new() { Motions = [pull with { Track = track, Spans = [(0d, 0d)], FollowsTangent = true }] };
            (WidgetPart inside, WidgetPart outside) = (Station(pull.Track), Station(new Track(silhouette, 0d, 1d)));
            Scalar thickness = ScalarPoint.Of(inside).Distance(ScalarPoint.Of(outside)) / (held.Ring.Crown * arch.Length);
            Scalar taper = thickness.Max(double.Min(held.Ring.Taper, 1d)).Min(double.Max(held.Ring.Taper, 1d));
            return Handles.Of(pull.Times(taper)) with { Beside = [inside, outside] };
        }).IfNone(() => Handles.Of(pull));
        return [
            handle.Drawn(new PartFrame.Model(Plane.WorldXY with { Origin = gripOrigin }), GuideDrawing.Path(outline.Map(at => Point3d.Origin + (at - gripOrigin))))
                .Gripped(grip => Near(grip, 6, section.IsSome ? 7d : 8d, 18d) with {
                    Role = WidgetRole.Edge,
                    Scroll = state.Value.Arch.Ring.Map<Bound>(_ => state.Of(ArchParameters.StoneCount)),
                    Tooltip = section.IsSome ? "Drag to size the ring · Scroll for stones · N types count" : "Pull outward to add stones",
                    Readout = grip.Readout.Map(readout => section.IsSome
                        ? readout + "   " + StoneCount(state.Of(ArchParameters.StoneCount)) : readout),
                    Shown = Some(section.Map(held => Fits(grip, arch, held.Ring.Crown, 6d)).IfNone(() => Fits(grip, arch, 1d, 30d))),
                }),
        ];

        Arc Swung(System.Numerics.Complex focus) {
            Point3d center = arch.At(focus);
            Vector3d radius = arch.At(ArchProfile.Foot) - center;
            return new Arc(new Plane(center, radius, Vector3d.CrossProduct(outward.ZAxis, radius)), radius.Length, 2d * double.Atan2(-ArchProfile.Foot.Real, -focus.Imaginary));
        }
    }

    private static Handle Cornered(PartMotion motion, Point3d at, int rank, double pickbox, double near)
        => Handles.Of(motion).Drawn(new PartFrame.Model(Plane.WorldXY with { Origin = at }), new Primitive.Path(ScalarPoint.Origin)).Gripped(grip => Square(grip, rank, pickbox, near));

    private static PropertyHandle<ArchState, double> Jambed(Expression<Func<ArchRing, double>> member, Func<ArchRing, double> opposite, double side) {
        (Property<ArchState, double> jamb, Property<ArchState, double> paired) = ArchParameters.Jamb(member, opposite);
        return RingPart(jamb, (value, arch, _, state) => {
            Point3d front = arch.Span.At((side + 1d) / 2d);
            Plane plane = new(front, arch.Inward, side * arch.Span.Frame.XAxis);
            Point3d back = arch.Back(front);
            Handle Grip(Bound<double> target) => Cornered(new PartMotion.Rotate(target, plane), back, 4, 11d, 100d);
            return Handles.Paired(KeyModifiers.Primary, [Grip(value)], [Grip(state.Of(paired))]);
        }) with {
            Explanation = static state => GuideDrawing.Plan(state.Arch),
            Follows = static state => Readout.Of($"{Readout.Length(state.Span + state.Stone.Splay(state.Stone.Depth))} at the back"),
        };
    }

    // --- [ORDERS]

    private static Primitive.Path Arrow(double from, double to) => new(new Point3d(from, 0d, 0d), new Point3d(to, 0d, 0d)) { End = DimensionStyle.ArrowType.SolidTriangle };

    private static Primitive.Path Bar(double at, double half) => new(new Point3d(at, -half, 0d), new Point3d(at, half, 0d));

    [Description("A grip on a ring, shown once it stands clear of those beside it")]
    private static Handle Spare(Handle handle, Arch arch, RingSection section, string tooltip)
        => Quiet(handle.Gripped(grip => grip with { Role = WidgetRole.Axis, Tooltip = tooltip, Shown = Some(Fits(grip, arch, section.Length / 8d, 28d)) }), 3, 12d, 95d);

    [Description("A grip that draws orders out of a ring where they stand. It rests where none of them would stand and moves a pace for each, both in the measure of the ring")]
    private static Handle Pulled(Bound value, Arch arch, RingSection section, double station, (double Offset, double Pace) reach, string tooltip, params Seq<Primitive> drawn) {
        Point3d inside = arch.At(section.Inner(station));
        Vector3d thickness = (arch.At(section.Outer(station)) - inside) / section.Ring.Crown;
        Ray3d ray = new(inside + reach.Offset * thickness, thickness / thickness.Length);
        Plane plane = new(ray.Position, ray.Direction, Vector3d.CrossProduct(arch.Facing.ZAxis, ray.Direction));
        return Spare(Handles.Along(value, ray, reach.Pace * thickness.Length).Gripped(grip => grip with { Primitives = drawn, Frame = new PartFrame.Sized(plane) }), arch, section, tooltip);
    }

    private static Seq<Handle> Strip(Bound<bool> _, Arch arch, RingSection section, WidgetState<ArchState> state) {
        Bound<bool> strip = state.Of(ArchParameters.StripOut);
        Scalar laid = strip.Number();
        double width = RingOrders.Thickness(section.Ring, (RingOrders.Of(section.Ring) with { EdgeStrip = true }).Strip.ToSeq());
        return [
            Pulled(strip, arch, section, 1.75d, (0d, width), "Pull outward for a strip along the opening", Bar(0d, 8d), Arrow(-20d, -5d)).Gripped(grip => grip with {
                Readout = Some((((Readout)"Strip along the opening").Shown(laid) + ((Readout)"No strip").Shown(1d - laid)).Weighted(Font.FontWeight.Semibold)),
            }),
        ];
    }

    private static Seq<Handle> Level(Bound<double> _, Arch arch, RingSection section, WidgetState<ArchState> state) {
        Bound<int> courses = state.Of(ArchParameters.CoursesUp);
        Seq<double> stations = 0d.Cons(section.LevelCourses.Map(static level => level.Station)).Strict();
        Plane plane = new(arch.At(section.Outer(stations.At(courses.Value.IfNone(0)).IfNone(0d))), arch.Span.Frame.XAxis, arch.Up);
        return Track.Through(stations.Map((station, course) => ((double)course, arch.At(section.Bed(station).At))).Strict()).ToSeq().Map(track => Spare(
            Handles.Along(courses, track).Drawn(new PartFrame.Sized(plane), Arrow(-38d, -20d), new Primitive.Path(new Point3d(-29d, -12d, 0d), new Point3d(-29d, 12d, 0d)) {
                Start = DimensionStyle.ArrowType.SolidTriangle, End = DimensionStyle.ArrowType.SolidTriangle,
            }), arch, section, "Pull up to lay courses level from the foot"));
    }

    // --- [STONES]

    private static readonly WidgetStyle s_lit = new() { Opacity = Some<Scalar>(0.45) };

    private static Seq<(int Index, Handle Handle)> Joints(Bound<int> count, Bound<double> joint, Arch arch, RingSection section,
        Option<int> inspected)
        => count.Domain is Domain<int>.Measured { Scale: var scale } && scale.Low.At < scale.High.At
            ? JointGuides(arch, section, scale).Map(row => {
                Handle handle = BedGrip(count, row.Track, row.Bed, 7, section.Ring.Crown * arch.Length).Gripped(grip => grip with {
                    HoverInstance = new Key.Ordinal((uint)row.Index),
                    Shown = Some(grip.Shown.IfNone(1d) * Fits(grip, arch, section.Length / section.Ring.Count, 10d)),
                    Readout = Some(Readout.Of($"{StoneCount(count)}   {Readout.Field(joint, Scale.Length.Notation, 'J').Weighted(Font.FontWeight.Normal)} joint")),
                    Tooltip = "Drag or scroll for stones · J types joint width",
                });
                return (row.Index, inspected == Some(row.Index) ? handle with { Follows = Edges(section.Stones[row.Index <= section.Ring.Count / 2 ? row.Index - 1 : row.Index], arch) } : handle);
            }).Strict()
            : [];

    internal static Seq<(int Index, Track Track, Line Bed)> JointGuides(Arch arch, RingSection section, Scale scale)
        => s_jointTracks.GetOrAdd((arch, section, scale.High.At, scale.Low.At), static key => {
            ArchRing ring = key.Section.Ring;
            double extra = ring.Widths - ring.Count;
            return toSeq(Range(1, int.Max(0, ring.Count - 1))).Filter(bed => !ring.Keystone || !key.Section.Middle.Exists(stone => bed == stone || bed == stone + 1))
                .Choose(bed => BedTrack(key.Arch, key.Section, bed, extra, key.From, double.Max(key.To, int.Min(bed, ring.Count - bed) - extra))).Strict();
        });

    private static Option<(int Index, Track Track, Line Bed)> BedTrack(Arch arch, RingSection section, int bed, double others, double from, double to) {
        (Func<double, double> station, Func<double, double> widths) = section.Bedding(bed);
        (double start, double end) = (station(from + others), station(to + others));
        (double low, double high) = (double.Min(start, end), double.Max(start, end));
        Seq<(double Value, Point3d At)> interior = section.Sections
            .Filter(row => row.At > low + ArchProfile.Tolerance && row.At < high - ArchProfile.Tolerance)
            .Map(row => (widths(row.At) - others, arch.At(row.Joint.Middle))).Strict();
        return Track.Through([(At: from, Point: arch.At(section.Across(start).Middle)),
            .. start < end ? interior : interior.Rev(), (At: to, Point: arch.At(section.Across(end).Middle))])
            .Map(track => (bed, track, new Line(arch.At(section.Inner(section.Beds[bed])), arch.At(section.Outer(section.Beds[bed])))));
    }

    private static Readout Edges(MasonryUnit stone, Arch arch)
        => Readout.Of($"Inside {Readout.Length(stone.Lengths.Intrados * arch.Length)}   Outside {Readout.Length(stone.Lengths.Extrados * arch.Length)}");

    private static Seq<Handle> KeySides(Bound<double> width, Bound<int> count, Arch arch, RingSection section)
        => width.Domain is Domain<double>.Measured { Scale: var scale } ? section.Middle.ToSeq()
            .Bind(middle => Seq(middle, middle + 1).Choose(index => BedTrack(arch, section, index, 2d * middle, scale.Low.At, scale.High.At))).Map(guide =>
                BedGrip(width, guide.Track, guide.Bed, 6, section.Ring.Crown * arch.Length).Gripped(grip => grip with {
                    Scroll = Some<Bound>(count),
                    Tooltip = "Drag to widen the keystone · Scroll for stones",
                    HoverInstance = new Key.Ordinal((uint)guide.Index),
                }) with { Follows = "of a stone" }).Strict() : [];

    private static Handle BedGrip(Bound value, Track track, Line bed, int rank, double thickness)
        => Barred(Handles.Along(value, track), bed.PointAt(0.5d), bed.Direction / 2d, rank, 6d, 15d, grip => thickness >= 9d * grip.PointLength());


    private static Handle Stone(WidgetState<ArchState> state, Arch arch, RingSection section, int stone, Bound<int> count,
        Option<(WidgetPart NegativeY, WidgetPart PositiveY)> transverse) {
        MasonryUnit cut = section.Stones[stone];
        (double from, double to) = section.Spans[stone];
        double station = (from + to) / 2d;
        (System.Numerics.Complex at, System.Numerics.Complex toward) = section.Bed(station);
        (Point3d inside, Point3d outside) = (arch.At(at), arch.At(section.Outer(station, section.Raised(stone))));
        Vector3d radial = arch.At(at + toward) - inside;
        Plane plane = new((inside + outside) / 2d, radial, Vector3d.CrossProduct(radial, arch.Facing.ZAxis));
        bool middle = section.Middle == Some(stone);
        bool foot = !middle && !arch.Shape.Type.HasSkewback && (stone is 0 || stone == section.Ring.Count - 1);
        Bound<double> pull = state.Of(middle ? ArchParameters.KeyProjection : foot ? ArchParameters.Foot : ArchParameters.Ring);
        double pace = middle || foot ? 1d : inside.DistanceTo(outside) / (section.Ring.Crown * arch.Length);
        Point3d origin = plane.Origin - plane.XAxis * (pull.Value.IfNone(0d) * pace);
        (Seq<System.Numerics.Complex> inner, Seq<System.Numerics.Complex> outer) = cut.Outlines(ArchStone.Drawn);
        Transform local = Transform.PlaneToPlane(plane, Plane.WorldXY);
        ScalarPoint Local(System.Numerics.Complex point) => local * arch.At(point);
        Primitive.Path face = new((inner + outer.Rev()).Map(Local).Strict()) { Closed = true };
        Key key = new Key.Ordinal((uint)stone).Under(s_stone);
        Readout title = ((middle && section.Ring.Keystone ? "Keystone"
            : Readout.Of($"Stone {ThrustSolutions.Numbered(stone + 1)} of {ThrustSolutions.Numbered(section.Ring.Count)}")) + "\n").Weighted(Font.FontWeight.Semibold);
        Handle handle = Handles.Along(pull, new Ray3d(origin, plane.XAxis), pace).Gripped(grip => grip with {
            Role = WidgetRole.Edge,
            Frame = new PartFrame.Model(plane with { Origin = origin }),
            Input = grip.Input is PartInput.Hold hold ? hold with { Transverse = transverse } : grip.Input,
            Primitives = [face],
            Rank = middle ? 8 : 9,
            HoverInstance = key,
            Style = s_face,
            Scroll = Some<Bound>(count),
            Readout = grip.Readout.Map(readout => title + readout + "   " + StoneCount(count)),
            Step = middle ? None : Some<Bound>(state.Of(ArchParameters.Ring)),
            Click = Some(middle ? state.Press(ArchParameters.Keystone, static set => !set) : state.Press(ArchParameters.Thrust, static shown => !shown)),
            Shown = Some(Fits(grip, arch, section.Ring.Crown, 6d)),
        });
        WidgetPart held = handle.Grip;
        Scalar hot = held.In(WidgetStyleState.Hover).Max(held.In(WidgetStyleState.Focused));
        Scalar point = held.PointLength();
        WidgetPart lift = new(new Primitive.Path(outer.Map(at => ((ScalarPoint)arch.At(at)).Offset(plane, 2.6d * point, 0d)).Strict())) {
            Shown = Some(hot), Style = WidgetStyle.Empty.Stroked(GuideDrawing.Active, 1d).Faded(0.64d) with { HaloWidth = 0d, Reveal = WidgetReveal.Always },
        };
        WidgetPart axes = new(Seq(Vector3d.XAxis, Vector3d.YAxis).Bind(static axis => {
            Vector3d across = Vector3d.CrossProduct(Vector3d.ZAxis, axis);
            Point3d tip = Point3d.Origin + axis * 12d;
            Point3d back = tip - axis * 4d;
            return Seq<Primitive>(new Primitive.Path(Point3d.Origin - 8d * axis, tip), new Primitive.Path(back - 3d * across, tip, back + 3d * across));
        })) {
            Frame = new PartFrame.Sized(plane), Shown = Some(hot * Fits(held, arch, section.Ring.Crown, 23d)),
            Style = WidgetStyle.Empty.Stroked(GuideDrawing.Ink, 1.3d) with { Reveal = WidgetReveal.Always },
        };
        Readout edges = !state.Held && HoveredStone(state.Hovered) == Some(stone)
            ? Measured() : new Readout();
        Readout hint = (middle, section.Ring.Keystone, state.Value.Thrust) switch {
            (true, true, _) => "Click to remove the keystone",
            (true, false, _) => "Click to add a keystone",
            (_, _, true) => "Click to hide the thrust",
            _ => "Click to show the thrust",
        };
        return handle with {
            Beside = [lift, axes],
            Follows = edges + hint,
        };

        Readout Measured() {
            Readout measured = Edges(cut, arch) + "\n";
            return state.Value.Thrust ? measured : measured + ThrustSolutions.Known(arch).Map<Readout>(result => result.Match(
                Succ: solution => ThrustSolutions.Status(solution, arch),
                Fail: error => ThrustSolutions.Unavailable(arch, error))).IfNone("Working out the thrust") + "\n";
        }
    }

    // --- [HANDLES]

    internal static PropertyHandle<ArchState, double> Left { get; } = Jambed(static ring => ring.LeftJamb, static ring => ring.RightJamb, -1d);
    internal static PropertyHandle<ArchState, double> Right { get; } = Jambed(static ring => ring.RightJamb, static ring => ring.LeftJamb, 1d);

    private static Option<RingBack> Backed(ArchState state) => state.Arch.Ring.Map(static ring => RingBack.Of(ring.Orders)).Filter(static back => back != RingBack.Nothing);

    public static Seq<PropertyHandle<ArchState>> Controls { get; } = [
        s_springings,
        s_ramp,
        Part(ArchParameters.Stilt, SpringingLine) with {
            Explanation = Construction.Courses,
            Matched = Matches(static (arch, other) => Caught(other.Foot(other.Ramp >= 0d), arch.Foot(arch.Ramp >= 0d), 1.4d, GuideDrawing.Broken)),
            Follows = static state => Readout.Of($"crown at {Readout.Length(state.Arch.Springing + state.Arch.Shape.Profile.Rise * state.Span)}"),
        },
        Part(ArchParameters.Ring, Ring) with {
            Follows = static state => state.Arch.Ring.Map(RingOrders.Of).Map(static orders => orders is { Rings: 1, HeadersDeep: 1 } ? new Readout()
                : Readout.Of($"Rings {ThrustSolutions.Numbered(orders.Rings)} · Headers deep {ThrustSolutions.Numbered(orders.HeadersDeep)}")).IfNone("A line, no stones"),
        },
        RingPart(ArchParameters.Foot, static (foot, arch, section, _) => Seq(0d, 2d).Map(station => {
            Point3d at = arch.At(section.Bed(station).At);
            return Handles.Along(foot, new Ray3d(at, arch.At(section.Outer(station)) - at))
                .Gripped(grip => Square(grip, 1, 12d, 120d) with { HoverInstance = new Key.Ordinal(station is 0d ? 0U : (uint)section.Ring.Count) });
        })) with {
            Offered = static state => state.Arch.Ring.IsSome && !state.Type.HasSkewback,
        },
        RingPart(ArchParameters.Slope, static (slope, arch, section, _) => [
            Cornered(new PartMotion.Rotate(slope, new Plane(arch.Foot(left: false), arch.Span.Frame.XAxis, arch.Up)), arch.At(section.Outer(2d)), 1, 12d, 120d),
        ]) with {
            Offered = static state => state.Arch.Ring.IsSome && state.Type.HasSkewback,
            Explanation = static state => GuideDrawing.SettingOutOf(state.Arch),
            Alongside = static state => GuideDrawing.SettingOutBeside(state.Arch),
            Follows = static state => Readout.Of($"joints meet {Readout.Length(state.Span / 2d * double.Tan(state.Stone.Slope))} below"),
        },
        Typed(ArchParameters.StoneCount) with {
            Offered = static state => state.Arch.Ring.IsSome,
            Explanation = static state => GuideDrawing.Joints(state.Arch),
        },
        RingPart(ArchParameters.Depth, static (depth, arch, section, _) => {
            Func<Point3d, Point3d> back = arch.AtDepth(1d);
            Point3d Low(System.Numerics.Complex at) => arch.Facing.PointAt(at.Real * arch.Length, -arch.Springing);
            return Handles.InSight(Seq(Low(section.Outer(0d)), Low(section.Outer(2d)), arch.At(section.Outer(1d)), Low(section.Inner(2d)), Low(section.Inner(0d))).Map((corner, index) => {
                Vector3d through = back(corner) - corner;
                return Handles.Along(depth, new Ray3d(corner, through / through.Length), through.Length).Arrowed(new Plane(corner, arch.Inward)).Gripped(grip => Near(grip, 2, 13d, 130d) with {
                    HoverInstance = new Key.Position((corner - arch.Facing.Origin) * arch.Facing.XAxis < 0d ? 0u : 1u).Under(new Key.Ordinal((uint)index)),
                });
            }));
        }) with {
            Matched = Matches(static (_, other) => Caught(other.Span.Start, other.Back(other.Span.Start), 3d)),
            Follows = static state => state.Arch.OutwardDepth != state.Placed.OutwardDepth ? "on the other side" : new Readout(),
        },
        Typed(ArchParameters.KeyProjection) with { Offered = static state => state.Arch.Ring.Exists(static ring => int.IsOddInteger(ring.Count)) },
        Typed(ArchParameters.KeyWidth) with { Offered = static state => state.Arch.Ring.Exists(static ring => ring.Keystone) },
        Typed(ArchParameters.KeyDrop) with { Offered = static state => state.Arch.Ring.Exists(static ring => ring.Keystone) },
        Typed(ArchParameters.KeyProud) with { Offered = static state => state.Arch.Ring.Exists(static ring => ring.Keystone) },
        Typed(ArchParameters.KeySteps) with { Offered = static state => state.Arch.Ring.Exists(static ring => ring.Keystone && ring.Count > 3) },
        Left, Right,
        Part(ArchParameters.Tilt, Turning) with {
            Offered = static state => state.Arch.Span.Tilt.IsSome,
        },
        Part(ArchParameters.Bays, Row) with { Follows = static state => state.Bays > 1 ? Readout.Of($"pier {Readout.Length(state.Pier)}") : new Readout() },
        Typed(ArchParameters.Piers) with { Offered = static state => state.Bays > 1 },
        Part(ArchParameters.Pier, Piers) with { Offered = static state => state.Bays > 1, Follows = static state => state.Arch.RingsMeet
            ? "rings end over the pier" : Readout.Of($"{ThrustSolutions.Numbered(state.Bays)} arches") },
        Typed(ArchParameters.OneSpringer) with { Offered = static state => state.Bays > 1 && state.Arch.Ring.IsSome && state.Arch.RingsMeet },
        RingPart(ArchParameters.Thrust, static (_, arch, section, state) => {
            Bound<int> count = state.Of(ArchParameters.StoneCount);
            Seq<(int Index, Handle Handle)> joints = Joints(count, state.Of(ArchParameters.Joint), arch, section, HoveredBed(state));
            Seq<Handle> sides = section.Ring.Keystone ? KeySides(state.Of(ArchParameters.KeyWidth), count, arch, section) : [];
            HashMap<int, WidgetPart> beds = toHashMap(joints.Map(static row => (row.Index, row.Handle.Grip)));
            Seq<Handle> faces = section.Stones.Map((_, stone) => {
                (Option<WidgetPart> left, Option<WidgetPart> right) = (beds.Find(stone), beds.Find(stone + 1));
                Option<(WidgetPart NegativeY, WidgetPart PositiveY)> transverse =
                    section.Middle == Some(stone) && sides is [var keyLeft, var keyRight]
                        ? Some((keyLeft.Grip, keyRight.Grip))
                        : from towardLeft in left | right
                          from towardRight in right | left
                          select (towardLeft, towardRight);
                return Stone(state, arch, section, stone, count, transverse);
            }).Strict();
            return Handles.Together(joints.Map(static row => row.Handle), GuideDrawing.Beds(arch, section).Styled(s_lit)) + sides + faces;
        }),
        Typed(ArchParameters.Type), Typed(ArchParameters.Name),
        Typed(ArchParameters.Heading) with { Offered = static state => state.Arch.Row.Rail.IsNone && state.Arch.Wall.IsNone },
        Typed(ArchParameters.Crown) with { Offered = static state => state.Type.Crowns.Count > 1 },
        Typed(ArchParameters.Lobes) with { Offered = static state => state.Type.Lobes.IsSome },
        Typed(ArchParameters.Keystone) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(ArchParameters.Joint) with { Offered = static state => state.Arch.Ring.IsSome },
        RingPart(ArchParameters.Rings, static (_, arch, section, state) => [
            Pulled(state.Of(ArchParameters.RingsOut), arch, section, 1.5d, RingOrders.Reach(section.Ring, count => RingOrders.Of(section.Ring) with { Rings = count }),
                "Pull outward to add rings", Arrow(8d, 32d)),
        ]) with { Follows = static state => Readout.Of($"{Readout.Length(state.Ring)} thick") },
        Typed(ArchParameters.RingStep) with { Offered = static state => state.Arch.Ring.Exists(static ring => RingOrders.Of(ring).Rings > 1) },
        RingPart(ArchParameters.HeadersDeep, static (_, arch, section, state) => [
            Pulled(state.Of(ArchParameters.HeadersOut), arch, section, 1.25d, RingOrders.Reach(section.Ring, count => RingOrders.Of(section.Ring) with { Rings = 1, HeadersDeep = count }),
                "Pull outward to make every ring a header deeper", Bar(0d, 8d), Arrow(0d, 18d)),
        ]) with { Follows = static state => Readout.Of($"{Readout.Length(state.Ring)} thick") },
        Typed(ArchParameters.WholeBricks) with { Offered = static state => state.Arch.Ring.IsSome },
        RingPart(ArchParameters.EdgeStrip, Strip) with {
            Follows = static state => RingOrders.Of(state.Stone) is { EdgeStrip: true } orders
                ? Readout.Of($"{Readout.Length(RingOrders.Thickness(state.Stone, orders.Strip.ToSeq()))} wide") : new Readout(),
        },
        RingPart(ArchParameters.CourseHeight, static (height, arch, section, _) => {
            Point3d at = arch.Span.Start - arch.Span.Frame.XAxis * section.Ring.Foot * arch.Length;
            return [Spare(Handles.Along(height, new Ray3d(at, arch.Up)).Arrowed(new Plane(at, arch.Up), 12d), arch, section, "Pull up to step the back to the wall courses")];
        }) with {
            Offered = static state => Backed(state).IsNone && state.Arch.Ring.Exists(static ring => !RingOrders.Of(ring).WholeBricks),
            Explanation = Construction.Courses,
        },
        Typed(ArchParameters.JambsFollow) with { Offered = static state => state.Arch.Springing > 0d && state.Arch.Ring.Exists(static ring => ring.Orders.Count > 1) },
        Typed(ArchParameters.ToothedEdge) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(ArchParameters.Chequer) with { Offered = static state => state.Arch.Ring.Exists(static ring => RingOrders.Of(ring).Rings > 1) },
        Typed(ArchParameters.Screen) with { Offered = static state => state.Arch.Ring.IsSome },
        RingPart(ArchParameters.ScreenBack, static (back, arch, section, _) => {
            Point3d at = (arch.Span.Frame.Origin + arch.Top) / 2d;
            return [Spare(Handles.Along(back, new Ray3d(at, arch.Inward)).Arrowed(new Plane(at, arch.Inward)), arch, section, "Push the screen into the opening")];
        }) with { Offered = static state => state.Arch.Ring.Exists(static ring => ring.Screen.IsSome) },
        Typed(ArchParameters.Back) with { Offered = static state => state.Arch.Ring.IsSome },
        RingPart(ArchParameters.BackWidth, static (width, arch, section, _) => [
            Pulled(width, arch, section, 0.75d, (section.Ring.Crown - RingOrders.Of(section.Ring).BackWidth, 1d / arch.Length),
                "Pull outward to widen the cover", Bar(0d, 7d), Arrow(4d, 22d)),
        ]) with { Offered = static state => Backed(state).IsSome },
        RingPart(ArchParameters.BackProud, static (proud, arch, section, _) => {
            Point3d at = arch.At(section.Outer(0.5d));
            return [Spare(Handles.Along(proud, new Ray3d(at, -arch.Inward)).Arrowed(new Plane(at, -arch.Inward)), arch, section, "Pull the hood out of the wall")];
        }) with { Offered = static state => Backed(state).Exists(static back => back != RingBack.Lip) },
        RingPart(ArchParameters.LevelCourses, Level) with {
            Offered = static state => state.Arch.Ring.IsSome && !state.Type.HasSkewback,
            Follows = static state => state.Arch.Standard.Bind(static bay => bay.Section).Filter(static section => section.Ring.Level > 0d)
                .Map(section => Readout.Of($"up to {Readout.Length(section.Ring.Level * section.Bed(1d).At.Imaginary * state.Span)}")).IfNone(new Readout()),
        },
        Typed(ArchParameters.Corner) with { Offered = static state => state.Arch.Ring.IsSome && state.Arch.Shape.Profile.Pointed && !state.Type.HasSkewback },
    ];

    public static Seq<PropertyHandle<ArchState>> All { get; } = Crown(None).Cons(Controls);
    public static Seq<PropertyHandle<ArchState>> Placement { get; } = [s_springings, s_ramp];
}
