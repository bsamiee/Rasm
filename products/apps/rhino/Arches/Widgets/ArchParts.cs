using System.Globalization;
using System.Linq.Expressions;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Media;
using Rasm.Presentation.Styling;
using Rhino.Display;
using Rhino.DocObjects;

namespace Arches.Widgets;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchParts {

    // --- [GRIPS]

    private static readonly WidgetStyle s_engaged = new() {
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Stroke = Some<WidgetPaint>(GuideDrawing.Active) }),
            (WidgetStyleState.Focused, new WidgetStyle { Stroke = Some<WidgetPaint>(GuideDrawing.Active) })),
    };

    private static Handle<ArchState, T> Part<T>(Property<ArchState, T> value, Func<Bound<T>, Arch, WidgetState<ArchState>, Seq<Handle>> placed) where T : notnull
        => new(value, (bound, state) => placed(bound, state.Value.Arch, state).Map(static handle => handle.Gripped(static grip => grip with {
            Style = s_engaged.Combine(grip.Style),
            Readout = grip.Readout.Map(readout => {
                Scalar size = grip.In(WidgetStyleState.Pressed).Max(grip.In(WidgetStyleState.Faulted)).Choose(20d, 17.5d);
                return new Readout(readout.Runs.Map(run => run is ReadoutRun.Value or ReadoutRun.Field
                    ? run with { Size = Some(size), Weight = run.Weight | Some(Font.FontWeight.Normal) }
                    : run));
            }),
        }) with {
            Appearance = (handle.Appearance is HandlePaint.Directed { Axis.IsNone: true }
                ? new HandlePaint.Paint(GuideDrawing.Active) : handle.Appearance) with { Feedback = (GuideDrawing.Active, GuideDrawing.Fault) },
        })
            .Map(handle => ArchGuides.Incremented(state, handle)));

    private static Handle<ArchState, T> RingPart<T>(Property<ArchState, T> value, Func<Bound<T>, Arch, RingSection, WidgetState<ArchState>, Seq<Handle>> placed) where T : notnull
        => Part(value, (bound, arch, state) => arch.Section.Map(section => placed(bound, arch, section, state)).IfNone([]))
            with { Offered = static state => state.Arch.Ring.IsSome };

    private static Handle<ArchState, T> Typed<T>(Property<ArchState, T> value) where T : notnull => new(value, static (_, _) => []);

    private static readonly Key.Named s_stone = new(nameof(ArchGuides.Thrust));
    private static readonly WidgetStyle s_faceFocus = new() {
        Stroke = Some<WidgetPaint>(GuideDrawing.Active), Width = Some<Scalar>(1.5d), WidthFactor = 1d,
        Fill = WidgetStyleSheet.Tint(GuideDrawing.Active, 0.13d),
    };

    private static readonly WidgetStyle s_face = new() {
        Width = Some<Scalar>(0d), HaloWidth = 0d, PickboxRadius = 8d, Fill = WidgetStyleSheet.Tint(GuideDrawing.Active, 0d),
        States = HashMap((WidgetStyleState.Hover, s_faceFocus), (WidgetStyleState.Focused, s_faceFocus)),
    };

    internal static Option<int> HoveredStone(Option<Key> hovered)
        => hovered.Bind(static key => key is Key.Path { Segments: [.., Key.Named group, Key.Ordinal { Index: <= int.MaxValue and var index }] }
            && group == s_stone ? Some((int)index) : None);

    internal static Option<int> HoveredBed(WidgetState<ArchState> widget) {
        Option<Key> target = widget.Held ? widget.Captured | widget.Hovered : widget.Hovered;
        return HoveredStone(target).IsNone ? target.Bind(key => key is Key.Path { Segments: [.., Key.Ordinal { Index: <= int.MaxValue and var index }] }
            ? widget.Value.Arch.Ring.Bind(ring => Bed(key, (int)index, ring.Count)) : None) : None;

        Option<int> Bed(Key key, int selected, int count) => key switch {
            _ when key.Within(widget.Of(ArchGuides.Foot).Key) => Some(selected is 0 ? 0 : count),
            _ when key.Within(widget.Of(ArchGuides.KeyWidth).Key) => selected > 0 && selected < count ? Some(selected) : None,
            _ when count > 1 && key.Within(widget.Of(ArchGuides.Count).Key) => Moved(selected, count),
            _ => None,
        };

        Option<int> Moved(int selected, int count) {
            int prior = widget.Holds(ArchGuides.Count) ? widget.Value.Placed.Ring.Map(static ring => ring.Count).IfNone(count) : count;
            int carried = selected <= prior / 2 ? selected : count - (prior - selected);
            return Some(int.Clamp(carried, 1, count - 1));
        }
    }

    private static WidgetStyle Square(double near, double reach)
        => new() {
            Point = PointStyle.ControlPoint,
            Extent = Some<Scalar>(6.6d), PickboxRadius = reach, Reveal = WidgetReveal.Near(near),
        };

    private static Scalar Fits(WidgetPart grip, Arch arch, double share, double points) => share * arch.Length >= points * new Scalar.PointAt(grip);

    private static ReadoutRun.Field StoneCount(Bound<int> count)
        => new(count, new Notation.Number(0) { Suffix = " stones" }) { Accelerator = Some('N') };

    private static ReadoutRun.Field Mortar(Bound<double> joint)
        => new(joint, Scale.Length.Notation) { Accelerator = Some('J') };

    // --- [MATCHES]

    private static Func<ArchState, Landmark, Widget> Matches(Func<Arch, Arch, Widget> drawn) => (state, mark) => state.Other(mark).Map(other => drawn(state.Arch, other)).IfNone(Widget.Empty);

    private static WidgetPart Caught(Point3d from, Point3d to, double width, Option<(double On, double Off)> dash = default)
        => new(new Primitive.Path(from, to)) { Role = WidgetRole.Caught, Style = new WidgetStyle { Width = Some<Scalar>(width), Dash = dash, Reveal = WidgetReveal.Always } };

    // --- [OUTLINE]

    private static readonly WidgetStyle s_primary = new() {
        Extent = Some<Scalar>(7.3d), Width = Some<Scalar>(1.45d), Opacity = Some<Scalar>(0.68d),
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Opacity = Some<Scalar>(1d) }),
            (WidgetStyleState.Focused, new WidgetStyle { Opacity = Some<Scalar>(1d) }),
            (WidgetStyleState.Pressed, new WidgetStyle { Opacity = Some<Scalar>(1d) }),
            (WidgetStyleState.Faulted, new WidgetStyle { Opacity = Some<Scalar>(1d) })),
    };

    private static readonly Handle<ArchState> s_crown = Part(ArchGuides.Rise, static (rise, arch, state) => {
        (Ray3d ray, double factor) = ArchGuides.CrownRay(arch);
        Handle crown = Handles.Along(rise, ray, factor).Gripped(grip => grip with {
            Rank = 0,
            Style = s_primary.Combine(grip.Style) with { PickboxRadius = 12d },
            Click = state.Value.Draft.IsNone && state.Value.Primary.ForAll(primary => primary.Owner == state.Value.Owner) ? Some(ArchMenu.Toggle(state)) : None,
            Scroll = state.Value.Type.Lobes.IsSome ? Some<Bound>(state.Of(ArchGuides.Lobes)) : Some<Bound>(state.Of(ArchGuides.Type)),
            Tooltip = state.Value.Draft.IsSome ? None : Some((state.Value.Primary.ForAll(primary => primary.Owner == state.Value.Owner), state.Value.Type.Lobes.IsSome) switch {
                (true, true) => "Click for profiles · Scroll for lobes",
                (true, false) => "Click for profiles · Scroll to change type",
                (false, true) => "Scroll for lobes",
                (false, false) => "Scroll to change type",
            }),
        });
        return Construction.Across(state, rise, crown);
    }) with {
        Alongside = static state => GuideDrawing.SettingOutBeside(state.Arch),
    };

    private static readonly Handle<ArchState> s_springings = Part(ArchGuides.Span, static (_, arch, state) => state.Value.Draft.Exists(static draft => draft.Centered)
        ? [Footed(arch, state, 0.5, 1d), Footed(arch, state, 0.5, -1d)]
        : Handles.Paired(KeyModifiers.Primary, [Footed(arch, state, 0d, 1d), Footed(arch, state, 1d, -1d)], [Footed(arch, state, 0.5, 1d), Footed(arch, state, 0.5, -1d)])) with {
        Matched = Matches(static (_, other) => Caught(other.Span.Start, other.Span.End, 2.6d)),
        Follows = static state => state.Arch.Row.Rail.IsSome ? ArchReason.CurveSetsSpan.Message
            : state.Type.Focus.IsSome ? new Readout() : Readout.Of($"rise {Readout.Length(double.Abs(state.Rise))}"),
    };

    private static Handle Footed(Arch arch, WidgetState<ArchState> state, double still, double side) {
        (Property<ArchState, double> span, Property<ArchState, double> heading, Plane plan, Ray3d wallRay, double share) = ArchGuides.FootPlace(state.Value, still, side);
        Handle placed = arch.Wall.IsSome || arch.Row.Rail.IsSome || state.Value.Draft.Exists(static draft => draft.AlongFace)
            || double.Abs(wallRay.Direction.Z) > Rhino.RhinoMath.SqrtEpsilon
            ? Handles.Along(state.Of(span), wallRay, share)
            : Handles.Reach(state.Of(span), state.Of(heading), plan, share);
        return placed.Gripped(grip => grip with {
            Rank = 0,
            Style = s_primary.Combine(grip.Style) with { PickboxRadius = 14d },
            Scroll = state.Value.Draft.IsSome && state.Value.Type.Lobes.IsSome ? Some<Bound>(state.Of(ArchGuides.Lobes)) : None,
        });
    }

    private static readonly Handle<ArchState> s_springingLine = Part(ArchGuides.Stilt, static (stilt, arch, _) => {
        (Ray3d ray, Line bar) = ArchGuides.StiltGuide(arch);
        Point3d middle = bar.PointAt(0.5d);
        return [
            Handles.Along(stilt, ray)
                .Drawn(new PartFrame.Model(Plane.WorldXY with { Origin = middle }),
                    new Primitive.Path(Point3d.Origin + (bar.From - middle), Point3d.Origin + (bar.To - middle)))
                .Gripped(grip => grip with {
                    Rank = 5, Role = WidgetRole.Edge,
                    Style = grip.Style with { PickboxRadius = 7d, Reveal = WidgetReveal.Near(18d) },
                    Shown = Some(Fits(grip, arch, 0.88d, 44d)),
                }),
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
        Handle handle = Handles.Of(new Motion.Rotate(tilt, turning)).Gripped(grip => grip with {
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

    private static readonly Handle<ArchState> s_ring = Part(ArchGuides.Ring, static (ring, arch, state) => {
        (Rail bedding, Seq<Point3d> outline, Plane outward) = ArchGuides.RingGuide(arch);
        static Primitive.Path Path(Seq<Point3d> points) => new(points.Map(static at => (ScalarPoint)at).Strict());
        Primitive.Path silhouette = Path(outline);
        Point3d gripOrigin = outline[outline.Count / 3];
        Primitive.Path edge = Path(outline.Map(at => Point3d.Origin + (at - gripOrigin)));
        Option<RingSection> section = arch.Section;
        Motion.Outward pull = new(ring, bedding, outward);
        Handle handle = section.Filter(static held => held.Aim.IsNone && held.Ring.Taper is not 1d).Map(held => {
            WidgetPart Station(Rail rail) => new() { Motions = [pull with { Rail = rail, Spans = [(0d, 0d)], FollowsTangent = true }] };
            (WidgetPart inside, WidgetPart outside) = (Station(pull.Rail), Station(new Rail(silhouette, 0d, 1d)));
            Scalar thickness = ScalarPoint.Of(inside).Distance(ScalarPoint.Of(outside)) / (held.Ring.Crown * arch.Length);
            Scalar taper = thickness.Max(double.Min(held.Ring.Taper, 1d)).Min(double.Max(held.Ring.Taper, 1d));
            return Handles.Of(pull.Times(taper)) with { Beside = [inside, outside] };
        }).IfNone(() => Handles.Of(pull));
        return [
            handle.Drawn(new PartFrame.Model(Plane.WorldXY with { Origin = gripOrigin }), edge).Gripped(grip => grip with {
                Rank = 6, Role = WidgetRole.Edge,
                Style = grip.Style with { PickboxRadius = section.IsSome ? 7d : 8d, Reveal = WidgetReveal.Near(18d) },
                Scroll = state.Value.Arch.Ring.Map<Bound>(_ => state.Of(ArchGuides.Count)), Tooltip = section.IsSome ? "Drag to size the ring · Scroll for stones · N types count" : "Pull outward to add stones",
                Readout = grip.Readout.Map(readout => section.IsSome
                    ? readout + new Readout(new ReadoutRun.Text("   "), StoneCount(state.Of(ArchGuides.Count))) : readout),
                Shown = Some(section.Map(held => Fits(grip, arch, held.Ring.Crown, 6d)).IfNone(() => Fits(grip, arch, 1d, 30d))),
            }),
        ];
    }) with {
        Follows = static state => state.Arch.Ring.IsNone ? "A line, no stones" : new Readout(),
    };

    private static readonly Handle<ArchState> s_foot = RingPart(ArchGuides.Foot, static (foot, arch, section, _) =>
        Seq(0d, 2d).Map(station => Handles.Along(foot, ArchGuides.FootRay(arch, section, station))
            .Gripped(grip => grip with {
                Rank = 1,
                Style = Square(120d, 12d),
                HoverInstance = new Key.Ordinal(station is 0d ? 0U : (uint)section.Ring.Count),
            }))) with {
        Offered = static state => state.Arch.Ring.IsSome && state.Type.Focus.IsNone,
    };

    private static readonly Handle<ArchState> s_slope = RingPart(ArchGuides.Slope, static (slope, arch, section, _) => {
        (Plane plane, Point3d end) = ArchGuides.SlopeGuide(arch, section);
        return [
            Handles.Of(new Motion.Rotate(slope, plane)).Gripped(grip => grip with {
                Frame = new PartFrame.Model(Plane.WorldXY with { Origin = end }), Motions = [],
                Rank = 1, Style = Square(120d, 12d),
            }),
        ];
    }) with {
        Offered = static state => state.Arch.Ring.IsSome && state.Type.Focus.IsSome,
        Explanation = static state => GuideDrawing.SettingOutOf(state.Arch),
        Alongside = static state => GuideDrawing.SettingOutBeside(state.Arch),
        Follows = static state => Readout.Of($"joints meet {Readout.Length(state.Span / 2d * double.Tan(state.Stone.Slope))} below"),
    };

    private static readonly Handle<ArchState> s_depth = RingPart(ArchGuides.Depth, static (depth, arch, section, _) =>
        Handles.InSight(ArchGuides.DepthGuides(arch, section).Map(guide =>
            Handles.Along(depth, guide.Ray, guide.Scale).Arrowed(new Plane(guide.Corner, arch.Inward))
                .Gripped(static grip => grip with { Rank = 2, Style = grip.Style with { PickboxRadius = 13d, Reveal = WidgetReveal.Near(130d) } })))) with {
        Matched = Matches(static (_, other) => Caught(other.Span.Start,
            other.Deep(other.Ring.Map(static ring => ring.Depth).IfNone(0d), belowSpringing: true) * other.Span.Start, 3d)),
        Follows = static state => state.Arch.OutwardDepth != state.Placed.OutwardDepth ? "on the other side" : new Readout(),
    };

    private static Handle<ArchState, double> Jambed(Expression<Func<ArchRing, double>> member, Func<ArchRing, double> opposite, double side) {
        (Property<ArchState, double> jamb, Property<ArchState, double> paired) = ArchGuides.Jamb(member, opposite);
        return RingPart(jamb, (value, arch, _, state) => {
            Point3d front = arch.Span.At((side + 1d) / 2d);
            Plane plane = new(front, arch.Inward, side * arch.Span.Frame.XAxis);
            Point3d back = arch.Deep(state.Value.Depth, belowSpringing: true) * front;
            Handle Grip(Bound<double> target)
                => Handles.Of(new Motion.Rotate(target, plane)).Gripped(grip => grip with {
                    Frame = new PartFrame.Model(Plane.WorldXY with { Origin = back }),
                    Motions = [],
                    Rank = 4,
                    Style = Square(100d, 11d),
                });
            return Handles.Paired(KeyModifiers.Primary, [Grip(value)], [Grip(state.Of(paired))]);
        }) with {
            Explanation = static state => GuideDrawing.Plan(state.Arch),
            Follows = static state => Readout.Of($"{Readout.Length(state.Span + state.Stone.Splay(state.Stone.Depth))} at the back"),
        };
    }

    // --- [JOINTS]

    private static readonly Handle<ArchState> s_joints = Typed(ArchGuides.Count) with {
        Offered = static state => state.Arch.Ring.IsSome,
        Explanation = static state => GuideDrawing.Joints(state.Arch),
    };

    private static readonly WidgetStyle s_lit = new() { Opacity = Some<Scalar>(0.45) };

    private static Seq<(int Index, Handle Handle)> Joints(Bound<int> count, Bound<double> joint, Arch arch, RingSection section,
        Option<int> inspected)
        => count.Domain is Domain<int>.Measured { Scale: var scale } && scale.Low.At < scale.High.At
            ? ArchGuides.JointGuides(arch, section, scale)
            .Map(row => {
                Handle handle = BedGrip(count, row.Rail, row.Bed, 7, section.Ring.Crown * arch.Length).Gripped(grip => grip with {
                    HoverInstance = new Key.Ordinal((uint)row.Index),
                    Shown = Some(grip.Shown.IfNone(1d) * Fits(grip, arch, section.Length / section.Ring.Count, 10d)),
                    Readout = Some(new Readout(StoneCount(count), new ReadoutRun.Text("   "), Mortar(joint), new ReadoutRun.Text(" joint"))),
                    Tooltip = "Drag or scroll for stones · J types joint width",
                });
                return (row.Index, inspected == Some(row.Index) ? handle with { Follows = Edges(section, arch, row.Index) } : handle);
            }).Strict()
            : [];

    private static Readout Edges(RingSection section, Arch arch, int bed) {
        int stone = bed <= section.Ring.Count / 2 ? bed - 1 : bed;
        (double inside, double outside) = section.EdgeLengths(stone);
        return Readout.Of($"Inside {Readout.Length(inside * arch.Length)}   Outside {Readout.Length(outside * arch.Length)}");
    }

    // --- [STONES]

    private static Seq<Handle> KeySides(Bound<double> width, Bound<int> count, Arch arch, RingSection section)
        => section.Middle.ToSeq()
        .Bind(middle => ArchGuides.KeySideGuides(arch, section, middle).Map(guide =>
            BedGrip(width, guide.Rail, guide.Bed, 6, section.Ring.Crown * arch.Length)
                .Gripped(grip => grip with {
                    Scroll = Some<Bound>(count),
                    Tooltip = "Drag to widen the keystone · Scroll for stones",
                    HoverInstance = new Key.Ordinal((uint)guide.Index),
                }) with {
                Follows = "of a stone",
            })).Strict();

    private static Handle BedGrip(Bound value, Rail rail, Line bed, int rank, double thickness) {
        Point3d middle = bed.PointAt(0.5d);
        Vector3d half = bed.Direction / 2d;
        return Handles.Of(new Motion.Along(value, rail))
            .Drawn(new PartFrame.Model(Plane.WorldXY with { Origin = middle }), new Primitive.Path(Point3d.Origin - half, Point3d.Origin + half))
            .Gripped(grip => grip with {
                Role = WidgetRole.Edge,
                Rank = rank,
                Style = grip.Style with { PickboxRadius = 6d, Reveal = WidgetReveal.Near(15d) },
                Shown = Some(thickness >= 9d * new Scalar.PointAt(grip)),
            });
    }

    private static readonly Handle<ArchState> s_stones = RingPart(ArchGuides.Thrust, static (_, arch, section, state) => {
        Seq<(Seq<System.Numerics.Complex> Inner, Seq<System.Numerics.Complex> Outer)> outlines = section.StoneOutlines;
        Bound<int> count = state.Of(ArchGuides.Count);
        Seq<(int Index, Handle Handle)> joints = Joints(count, state.Of(ArchGuides.Joint), arch, section, HoveredBed(state));
        Seq<Handle> sides = section.Ring.Keystone ? KeySides(state.Of(ArchGuides.KeyWidth), count, arch, section) : [];
        HashMap<int, WidgetPart> beds = toHashMap(joints.Map(static row => (row.Index, row.Handle.Grip)));
        Seq<Handle> faces = outlines.Map((outline, stone) => {
            (Option<WidgetPart> left, Option<WidgetPart> right) = (beds.Find(stone), beds.Find(stone + 1));
            Option<(WidgetPart NegativeY, WidgetPart PositiveY)> transverse =
                section.Middle == Some(stone) && sides is [var keyLeft, var keyRight]
                    ? Some((keyLeft.Grip, keyRight.Grip))
                    : from towardLeft in left | right
                      from towardRight in right | left
                      select (towardLeft, towardRight);
            return Stone(state, arch, section, stone, count, outline, transverse);
        }).Strict();
        return Handles.Together(joints.Map(static row => row.Handle), GuideDrawing.Beds(arch, section).Styled(s_lit)) + sides + faces;
    });

    private static Handle Stone(WidgetState<ArchState> state, Arch arch, RingSection section, int stone, Bound<int> count,
        (Seq<System.Numerics.Complex> Inner, Seq<System.Numerics.Complex> Outer) outline,
        Option<(WidgetPart NegativeY, WidgetPart PositiveY)> transverse) {
        (Plane plane, double scale) = ArchGuides.StoneGuide(arch, section, stone);
        bool middle = section.Middle == Some(stone);
        bool foot = !middle && arch.Shape.Type.Focus.IsNone && (stone is 0 || stone == section.Ring.Count - 1);
        Bound<double> pull = state.Of(middle ? ArchGuides.KeyProjection : foot ? ArchGuides.Foot : ArchGuides.Ring);
        double pace = middle || foot ? 1d : scale;
        Point3d origin = plane.Origin - plane.XAxis * (pull.Value.IfNone(0d) * pace);
        (Seq<System.Numerics.Complex> inner, Seq<System.Numerics.Complex> outer) = outline;
        Transform local = Transform.PlaneToPlane(plane, Plane.WorldXY);
        ScalarPoint Local(System.Numerics.Complex point) => local * arch.At(point);
        Primitive.Path face = new((inner + outer.Rev()).Map(Local).Strict()) { Closed = true };
        Key key = new Key.Ordinal((uint)stone).Under(s_stone);
        string name = middle && section.Ring.Keystone ? "Keystone"
            : string.Create(CultureInfo.CurrentCulture, $"Stone {stone + 1} of {section.Ring.Count}");
        Readout title = ((Readout)$"{name}\n").Weighted(Font.FontWeight.Semibold);
        Handle handle = Handles.Along(pull, new Ray3d(origin, plane.XAxis), pace).Gripped(grip => grip with {
            Role = WidgetRole.Edge,
            Frame = new PartFrame.Model(plane with { Origin = origin }),
            Input = grip.Input is PartInput.Hold hold ? hold with { Transverse = transverse } : grip.Input,
            Primitives = [face],
            Rank = middle ? 8 : 9,
            HoverInstance = key,
            Style = s_face,
            Scroll = Some<Bound>(count),
            Readout = grip.Readout.Map(readout => title + readout + new Readout(new ReadoutRun.Text("   "), StoneCount(count))),
            Step = middle ? None : Some<Bound>(state.Of(ArchGuides.Ring)),
            Click = Some(middle ? state.Press(ArchGuides.Keystone, static set => !set) : state.Press(ArchGuides.Thrust, static shown => !shown)),
            Shown = Some(Fits(grip, arch, section.Ring.Crown, 6d)),
        });
        WidgetPart held = handle.Grip;
        Scalar hot = held.In(WidgetStyleState.Hover).Max(held.In(WidgetStyleState.Focused));
        Scalar point = new Scalar.PointAt(held);
        WidgetPart lift = new(new Primitive.Path(outer.Map(at => ((ScalarPoint)arch.At(at)).Offset(plane, 2.6d * point, 0d)).Strict())) {
            Shown = Some(hot), Style = new WidgetStyle {
                Stroke = Some<WidgetPaint>(GuideDrawing.Active), Width = Some<Scalar>(1d), Opacity = Some<Scalar>(0.64d), HaloWidth = 0d, Reveal = WidgetReveal.Always,
            },
        };
        WidgetPart axes = new(Seq(Vector3d.XAxis, Vector3d.YAxis).Bind(static axis => {
            Vector3d across = Vector3d.CrossProduct(Vector3d.ZAxis, axis);
            Point3d tip = Point3d.Origin + axis * 12d;
            Point3d back = tip - axis * 4d;
            return Seq<Primitive>(new Primitive.Path(Point3d.Origin - 8d * axis, tip), new Primitive.Path(back - 3d * across, tip, back + 3d * across));
        })) {
            Frame = new PartFrame.Sized(plane), Shown = Some(hot * Fits(held, arch, section.Ring.Crown, 23d)),
            Style = new WidgetStyle { Stroke = Some<WidgetPaint>(GuideDrawing.Ink), Width = Some<Scalar>(1.3d), Reveal = WidgetReveal.Always },
        };
        Readout edges = !state.Held && HoveredStone(state.Hovered) == Some(stone)
            ? Measured() : new Readout();
        Readout hint = (middle, section.Ring.Keystone, state.Value.Thrust) switch {
            (true, true, _) => "Click to remove the keystone",
            (true, false, _) => "Click to add a keystone",
            (_, _, true) => "Click to hide thrust",
            _ => "Click to pin thrust",
        };
        return handle with {
            Beside = [lift, axes],
            Follows = edges + hint,
        };

        Readout Measured() {
            (double inside, double outside) = section.EdgeLengths(stone);
            Arch bay = arch.Stood[0];
            Readout measured = Readout.Of($"Inside {Readout.Length(inside * bay.Length)}   Outside {Readout.Length(outside * bay.Length)}\n");
            return state.Value.Thrust ? measured : measured + Standing.Known(bay).Map(result => result.Match(
                Succ: solution => (Readout)(ThrustDrawing.Status(solution, bay) + "\n"),
                Fail: error => (Readout)(Standing.Unavailable(bay, error) + "\n")))
                .IfNone((Readout)"Calculating thrust\n");
        }
    }

    // --- [ROW]

    private static readonly Handle<ArchState> s_row = Part(ArchGuides.Bays, static (bays, arch, _) => {
        (Ray3d ray, double pitch) = ArchGuides.RowGuide(arch);
        Option<Handle> row = arch.Row.Rail.IsNone ? Some(Handles.Along(bays, ray, pitch).Arrowed(new Plane(ray.Position, ray.Direction), 20d))
            : ArchGuides.RowTracks(arch).Bays.Map(curve => Handles.Of(new Motion.Along(bays, curve) { FollowsTangent = true })
                .Arrowed(new Plane(Point3d.Origin, Vector3d.XAxis), 20d));
        return row.ToSeq().Map(static handle => (handle with { Appearance = new HandlePaint.Paint(GuideDrawing.Ink) })
            .Gripped(static grip => grip with { Rank = 3, Style = grip.Style with { PickboxRadius = 15d, Reveal = WidgetReveal.Near(95d) } }));
    }) with { Follows = static state => state.Bays > 1 ? Readout.Of($"pier {Readout.Length(state.Pier)}") : new Readout() };

    private static readonly Handle<ArchState> s_between = Part(ArchGuides.Pier, static (pier, arch, _) =>
        (arch.Row.Rail.IsNone ? Some(Handles.Along(pier, ArchGuides.PierRay(arch)))
            : ArchGuides.RowTracks(arch).Pier.Map(curve => Handles.Of(new Motion.Along(pier, curve))))
        .ToSeq().Map(static handle => (handle with { Appearance = new HandlePaint.Paint(GuideDrawing.Ink) })
            .Gripped(static grip => grip with { Rank = 2, Style = grip.Style with { PickboxRadius = 12d, Reveal = WidgetReveal.Near(90d) } })))
        with { Offered = static state => state.Bays > 1, Follows = static state => string.Create(CultureInfo.CurrentCulture, $"{state.Bays} bays") };

    // --- [WIDGET]

    internal static Handle<ArchState, double> Left { get; } = Jambed(static ring => ring.LeftJamb, static ring => ring.RightJamb, -1d);
    internal static Handle<ArchState, double> Right { get; } = Jambed(static ring => ring.RightJamb, static ring => ring.LeftJamb, 1d);

    public static Seq<Handle<ArchState>> All { get; } = [
        s_crown, s_springings, s_springingLine, s_ring, s_foot, s_slope, s_joints, s_depth,
        Typed(ArchGuides.KeyProjection) with { Offered = static state => state.Arch.Ring.Exists(static ring => int.IsOddInteger(ring.Count)) },
        Typed(ArchGuides.KeyWidth) with { Offered = static state => state.Arch.Ring.Exists(static ring => ring.Keystone) },
        Left, Right,
        s_turning, s_row, s_between, s_stones, Typed(ArchGuides.Type),
        Typed(ArchGuides.Heading) with { Offered = static state => state.Arch.Row.Rail.IsNone && state.Arch.Wall.IsNone },
        Typed(ArchGuides.Crown) with { Offered = static state => state.Type.Crowns.Count > 1 },
        Typed(ArchGuides.Lobes) with { Offered = static state => state.Type.Lobes.IsSome },
        Typed(ArchGuides.Keystone) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(ArchGuides.Joint) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(ArchGuides.Corner) with { Offered = static state => state.Arch.Ring.IsSome && state.Arch.Shape.Profile.Pointed && state.Type.Focus.IsNone },
    ];

    private static readonly WidgetStyle s_old = new() {
        Width = Some<Scalar>(1d), Dash = (3d, 3d), Opacity = Some<Scalar>(0.42d), HaloWidth = 0d, Reveal = WidgetReveal.Always,
        Depth = WidgetDepth.XRay, OccludedOpacity = 0.32d,
        Leave = ArchMotion.Leaving,
    };

    private static readonly WidgetStyle s_live = new() {
        Stroke = Some<WidgetPaint>(GuideDrawing.Active), Width = Some<Scalar>(1.7d), Depth = WidgetDepth.XRay,
        OccludedDash = (2d, 3d), OccludedOpacity = 0.38d, Reveal = WidgetReveal.Always,
    };

    private static readonly WidgetStyle s_beds = new() {
        Width = Some<Scalar>(1.15d), Opacity = Some<Scalar>(0.74d), Depth = WidgetDepth.Visible, Reveal = WidgetReveal.Always,
    };

    private static readonly WidgetStyle s_rear = s_beds with {
        Depth = WidgetDepth.XRay,
        Width = Some<Scalar>(0.85d),
        Opacity = Some<Scalar>(0.49d),
        Dash = (4d, 3d),
        OccludedDash = (2d, 4d),
        OccludedOpacity = 0.32d,
        HaloWidth = 0d,
    };

    internal static Widget Contour(Arch arch, WidgetStyle style)
        => new(arch.Stood.Map(bay => new WidgetPart(new Primitive.Path(bay.Contour.Map(static at => (ScalarPoint)at)
            .Strict()) { Closed = arch.Ring.IsSome }) { Role = WidgetRole.Line, Style = style }).Strict());

    internal static Widget Seams(Arch arch, WidgetStyle style)
        => new(arch.Stood.Bind(bay => bay.Section.ToSeq().Map(section => new WidgetPart(
            Beds(section).Map<Primitive>(ends => new Primitive.Path(bay.At(ends.Intrados), bay.At(ends.Extrados))).Strict()) {
            Role = WidgetRole.Line, Style = style,
        })).Strict());

    private static Seq<Joint> Beds(RingSection section)
        => toSeq(Range(0, section.Ring.Count)).Map(section.StoneEnds).Bind(static pair => Seq(pair.Start, pair.End)).Distinct();

    private static Widget Drafted(Arch arch, ArchDraft draft)
        => Preview(arch)
            + new WidgetPart(new Primitive.Path(arch.Span.Start, arch.Span.End)) {
                Role = WidgetRole.Line,
                Style = new WidgetStyle { Width = Some<Scalar>(1d), Dash = (4d, 4d), Opacity = Some<Scalar>(0.75), Reveal = WidgetReveal.Always },
            }
            + new Widget(draft.Picks.Map(static at => new WidgetPart(new Primitive.Path(at)) {
                Role = WidgetRole.Handle,
                Style = Square(0d, 0d) with { Extent = Some<Scalar>(6.4), Width = Some<Scalar>(1.4), Reveal = WidgetReveal.Always },
            }).Strict())
            + SettingOutWitnesses(arch, draft);

    private static Widget SettingOutWitnesses(Arch arch, ArchDraft draft) {
        Plane face = arch.Facing;
        Point3d foot = face.Origin;
        double half = arch.Length / 2d;
        WidgetStyle style = s_old with { Opacity = Some<Scalar>(0.67d) };
        WidgetPart Trace(params Seq<ScalarPoint> through) => new(new Primitive.Path(through)) { Style = style, Role = WidgetRole.Trace };
        return (draft.Picks.Count > 1
            ? (Widget)Trace(foot, arch.Top) + Trace(face.PointAt(-0.7d * arch.Length, arch.Shape.Profile.Rise * arch.Length),
                face.PointAt(0.7d * arch.Length, arch.Shape.Profile.Rise * arch.Length)) : Widget.Empty)
            + (draft.Centered ? (Widget)Trace(face.PointAt(-half, 0d), foot, face.PointAt(half, 0d)) : Widget.Empty);
    }

    internal static Widget Preview(Arch arch) => Preview(arch, s_live, s_beds, s_rear);

    internal static Widget Preview(Arch arch, WidgetStyle contour, WidgetStyle seams, WidgetStyle rear) => new(arch.Stood.Bind(bay => {
        WidgetPart Linework(Seq<Primitive> lines, WidgetStyle style) => new(lines) { Role = WidgetRole.Line, Style = style };
        Primitive Outline(Seq<Point3d> line) => new Primitive.Path(line.Map(static at => (ScalarPoint)at).Strict()) { Closed = bay.Ring.IsSome };
        return bay.Section.Match(
            Some: section => {
                Seq<Seq<Point3d>> faces = ArchGeometry.Faces(bay, section).Map(bay.At).Strict();
                double depth = bay.Ring.Map(static ring => ring.Depth).IfNone(0d);
                Func<Point3d, Point3d> toBack = bay.AtDepth(depth);
                Seq<WidgetPart> back = double.Abs(depth) > Rhino.RhinoMath.ZeroTolerance
                    ? [Linework(faces.Map(face => Outline(face.Map(toBack)))
                        + toSeq(Seq(bay.Span.Start, bay.Span.End) + Beds(section).Bind(ends => Seq(bay.At(ends.Intrados), bay.At(ends.Extrados))))
                            .Distinct().Map<Primitive>(at => new Primitive.Path(at, toBack(at))), rear)]
                    : [];
                return back + Seq(Linework(faces.Map(Outline), seams), Linework([Outline(bay.Contour)], contour));
            },
            None: () => Seq(Linework([Outline(bay.Contour)], contour)));
    }).Strict());

    private static Widget Pressure(WidgetState<ArchState> state, bool inspect = false) {
        ArchState current = state.Value;
        bool comparing = state.Held && (state.Holds(ArchGuides.Ring) || state.Holds(ArchGuides.Foot));
        bool approaching = !state.Held && current.Arch.Ring.IsSome && (HoveredStone(state.Hovered).IsSome
            || state.Hovered.Exists(key => key.Within(state.Of(ArchGuides.Ring).Key) || key.Within(state.Of(ArchGuides.Foot).Key)));
        Seq<ArchState> targets = (current.Thrust, comparing, approaching) switch {
            (true, false, _) => state.Targets.Filter(static target => target.Touched),
            (_, true, _) => state.Targets,
            (_, _, true) => [current],
            _ => [],
        };
        bool diagram = !state.Held && current.Menu.IsNone && targets.Exists(target => target.Owner == current.Owner && target.Thrust)
            && current.Primary.ForAll(primary => primary.Owner == current.Owner);
        return Monoid.combine(targets.Map(target => ThrustDrawing.Draw(target, state, diagram, comparing, inspect)))
            + (inspect && !diagram ? ArchDetail.Inspect(state) : Widget.Empty);
    }

    private static readonly WidgetStyleSheet s_figures = new(HashMap(
        ((WidgetRole.Readout, Option<uint>.None), new WidgetStyle {
            Ink = Some<WidgetPaint>(GuideDrawing.Ink), Stroke = WidgetStyleSheet.Tint(GuideDrawing.Ink, 0.25d), Width = Some<Scalar>(0.75d),
            Fill = GuideDrawing.Wash(GuideDrawing.Ground.With(new ColorModifier.Mix(GuideDrawing.Ink, 0.045d)), 0.94d, 0.87d),
            FontSize = Some<Scalar>(11.5d), Weight = Font.FontWeight.Normal, Inset = new Vector2d(9d, 5d), Gap = 20d,
            Corners = Corners.Round(5f).ThrowIfFail(), Shadow = new WidgetShadow(new Vector2d(0d, -4d), 12d, 0.15d),
            Reveal = WidgetReveal.Engaged, Leave = ArchMotion.Leaving,
            States = HashMap(
                (WidgetStyleState.Pressed, new WidgetStyle { Stroke = WidgetStyleSheet.Tint(GuideDrawing.Active, 0.77d) }),
                (WidgetStyleState.Faulted, new WidgetStyle { Stroke = Some<WidgetPaint>(GuideDrawing.Fault), Width = Some<Scalar>(1.35d) })),
        }),
        ((WidgetRole.Caught, Option<uint>.None), new WidgetStyle { Ink = Some<WidgetPaint>(GuideDrawing.Active), Stroke = Some<WidgetPaint>(GuideDrawing.Active) })));

    private static WidgetDefinition<ArchState> Over(Seq<Handle<ArchState>> handles, bool proposed = false) {
        WidgetDefinition<ArchState> parts = new(handles) { Clock = TimeProvider.System };
        return parts with {
            Of = state => {
                Widget outline = state.Value.Draft.Map(held => Drafted(state.Value.Arch, held)).IfNone(() => state.Held
                    ? Contour(state.Value.Placed, s_old) + Monoid.combine(state.Targets.Map(static held => Preview(held.Arch)))
                    : proposed ? Preview(state.Value.Arch) : Widget.Empty);
                Widget menu = !state.Held && state.Value.Draft.IsNone
                    ? ArchDetail.InViewport(state, viewport => ArchMenu.At(state, viewport), Widget.Empty, state.Value.Menu.Bind(static menu => menu.Viewport)) : Widget.Empty;
                return state.Value.Menu.IsSome && !state.Held && !menu.Parts.IsEmpty
                    ? (proposed ? outline : Widget.Empty) + menu + (state.Value.Thrust ? Pressure(state) : Widget.Empty)
                    : outline + parts.Of(state).Styled(s_figures) + menu + Pressure(state, state.Inspecting || state.Held || state.Hovered.IsSome)
                        + (state.Value is { Draft.IsNone: true, Touched: true } ? Standing.PreparePlaces(state.Value) : Widget.Empty);
            }
        };
    }

    public static WidgetDefinition<ArchState> Definition { get; } = Over(All) with {
        TracksViewport = true,
        Echo = Some<(TimingCurve, Func<ArchState, ArchState, Widget>)>((ArchMotion.Leaving, ArchMotion.Echo)),
        Transforming = Some(ArchMotion.Transforming),
    };

    public static WidgetDefinition<ArchState> Prompted { get; } = Over([s_crown, s_springings]) with { TracksViewport = true };

    public static WidgetDefinition<ArchState> Review { get; } = Over(All, proposed: true) with { TracksViewport = true };
}
