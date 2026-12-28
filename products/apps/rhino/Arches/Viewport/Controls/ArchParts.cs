using System.Globalization;
using System.Linq.Expressions;
using Arches.Placement;
using Arches.Viewport.Drawing;
using Arches.Viewport.Inspection;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Input;
using Rhino.Display;
using Rhino.DocObjects;

namespace Arches.Viewport.Controls;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchParts {

    // --- [GRIPS]

    private static readonly WidgetStyle s_engaged = new() {
        States = HashMap(
            (WidgetStyleState.Hover, new WidgetStyle { Stroke = Some<WidgetPaint>(GuideDrawing.Active) }),
            (WidgetStyleState.Focused, new WidgetStyle { Stroke = Some<WidgetPaint>(GuideDrawing.Active) })),
    };

    private static PropertyHandle<ArchState, T> Part<T>(Property<ArchState, T> value, Func<Bound<T>, Arch, WidgetState<ArchState>, Seq<Handle>> placed) where T : notnull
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
                ? new HandlePaint.Paint(GuideDrawing.Active) : handle.Appearance) with { Feedback = (GuideDrawing.Caught, GuideDrawing.Fault) },
        })
            .Map(handle => ArchParameters.Incremented(state, handle)));

    private static PropertyHandle<ArchState, T> RingPart<T>(Property<ArchState, T> value, Func<Bound<T>, Arch, RingSection, WidgetState<ArchState>, Seq<Handle>> placed) where T : notnull
        => Part(value, (bound, arch, state) => (from bay in arch.Standard
                                                from section in bay.Section.Filter(static section => section.JointsFit)
                                                select placed(bound, bay, section, state)).IfNone([]))
            with { Offered = static state => state.Arch.Ring.IsSome };

    private static PropertyHandle<ArchState, T> Typed<T>(Property<ArchState, T> value) where T : notnull => new(value, static (_, _) => []);

    private static readonly Key.Named s_stone = new(nameof(ArchParameters.Thrust));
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

    private static Func<ArchState, Detent, Widget> Matches(Func<Arch, Arch, Widget> drawn) => (state, mark) => state.Other(mark).Map(other => drawn(state.Arch, other)).IfNone(Widget.Empty);

    private static WidgetPart Caught(Point3d from, Point3d to, double width, Option<DashPattern> dash = default)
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

    internal static PropertyHandle<ArchState> Crown(Option<DraftingAids> aids) => Part(ArchParameters.Rise, (rise, arch, state) => {
        (Ray3d ray, double factor) = ArchGuides.CrownRay(arch);
        Handle crown = Handles.Along(rise, ray, factor).Gripped(grip => grip with {
            Rank = 0,
            Style = s_primary.Combine(grip.Style) with { PickboxRadius = 12d },
            Click = state.Value.Draft.IsNone && state.Value.Primary.ForAll(primary => primary.Owner == state.Value.Owner) ? Some(ArchMenu.Toggle(state)) : None,
            Scroll = state.Value.Type.Lobes.IsSome ? Some<Bound>(state.Of(ArchParameters.Lobes)) : Some<Bound>(state.Of(ArchParameters.Type)),
            Tooltip = state.Value.Draft.IsSome ? None : Some((state.Value.Primary.ForAll(primary => primary.Owner == state.Value.Owner), state.Value.Type.Lobes.IsSome) switch {
                (true, true) => "Click for profiles · Scroll for lobes",
                (true, false) => "Click for profiles · Scroll to change type",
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
        (Property<ArchState, double> span, Property<ArchState, double> heading, Plane plan, Ray3d wallRay, double share) = ArchGuides.FootPlace(state.Value, still, side);
        Option<ArchDraft> draft = state.Value.Draft.Filter(static prior => !prior.SpanPicked);
        Handle placed = draft.Bind(static prior => prior.Construction).Match(
            Some: construction => Handles.Reach(state.Of(span), state.Of(ConstructionHeading(heading, construction, still)),
                new Plane(plan.Origin, side * construction.XAxis, side * construction.YAxis), share),
            None: () => draft.Exists(static prior => prior.AlongFace)
                ? Handles.Along(state.Of(AcrossFace(span, still)), wallRay, share)
                : arch.Wall.IsSome || arch.Row.Rail.IsSome || double.Abs(wallRay.Direction.Z) > Rhino.RhinoMath.SqrtEpsilon
                    ? Handles.Along(state.Of(span), wallRay, share)
                    : Handles.Reach(state.Of(span), state.Of(heading), plan, share));
        return placed.Gripped(grip => grip with {
            Rank = 0,
            HoverInstance = new Key.Position(side < 0d ? 0u : 1u),
            Style = s_primary.Combine(grip.Style) with { PickboxRadius = 14d },
            Scroll = state.Value.Draft.IsSome && state.Value.Type.Lobes.IsSome ? Some<Bound>(state.Of(ArchParameters.Lobes)) : None,
        });
    }

    private static Property<ArchState, double> ConstructionHeading(Property<ArchState, double> heading, Plane plane, double still)
        => new(heading.Key, heading.Name, state => Some(state.Draft.Map(static draft => draft.Span).IfNone(state.Arch.Span).HeadingIn(plane))) {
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

    private static Seq<Handle> SpringingLine(Bound<double> stilt, Arch arch, WidgetState<ArchState> _) {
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
    }

    private static Seq<Handle> Turning(Bound<double> tilt, Arch arch, WidgetState<ArchState> _)
        => ArchGuides.TurnGuide(arch).ToSeq()
        .Bind(guide => Handles.InSight(Seq(1d, -1d).Map(side => Turned(tilt, arch, guide.Turning, guide.Radius, side))));

    private static Handle Turned(Bound<double> tilt, Arch arch, Plane turning, double radius, double side) {
        Handle handle = Handles.Of(new PartMotion.Rotate(tilt, turning)).Gripped(grip => grip with {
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

    private static Seq<Handle> Row(Bound<int> bays, Arch arch, WidgetState<ArchState> _) {
        (Ray3d ray, double pitch) = ArchGuides.RowGuide(arch);
        Option<Handle> row = arch.Row.Rail.IsNone ? Some(Handles.Along(bays, ray, pitch).Arrowed(new Plane(ray.Position, ray.Direction), 20d))
            : ArchGuides.RowTracks(arch).Bays.Map(curve => Handles.Of(new PartMotion.Along(bays, curve) { FollowsTangent = true })
                .Arrowed(new Plane(Point3d.Origin, Vector3d.XAxis), 20d));
        return row.ToSeq().Map(static handle => (handle with { Appearance = new HandlePaint.Paint(GuideDrawing.Ink) })
            .Gripped(static grip => grip with { Rank = 3, Style = grip.Style with { PickboxRadius = 15d, Reveal = WidgetReveal.Near(95d) } }));
    }

    // --- [RING]

    private static Seq<Handle> Ring(Bound<double> ring, Arch arch, WidgetState<ArchState> state) {
        (Track bedding, Seq<Point3d> outline, Plane outward) = ArchGuides.RingGuide(arch);
        static Primitive.Path Path(Seq<Point3d> points) => new(points.Map(static at => (ScalarPoint)at).Strict());
        Primitive.Path silhouette = Path(outline);
        Point3d gripOrigin = outline[outline.Count / 3];
        Primitive.Path edge = Path(outline.Map(at => Point3d.Origin + (at - gripOrigin)));
        Option<RingSection> section = arch.Section;
        PartMotion.Outward pull = new(ring, bedding, outward) { Origin = Some<ScalarPoint>(gripOrigin) };
        Handle handle = section.Filter(static held => held.Aim.IsNone && held.Ring.Taper is not 1d).Map(held => {
            WidgetPart Station(Track track) => new() { Motions = [pull with { Track = track, Spans = [(0d, 0d)], FollowsTangent = true }] };
            (WidgetPart inside, WidgetPart outside) = (Station(pull.Track), Station(new Track(silhouette, 0d, 1d)));
            Scalar thickness = ScalarPoint.Of(inside).Distance(ScalarPoint.Of(outside)) / (held.Ring.Crown * arch.Length);
            Scalar taper = thickness.Max(double.Min(held.Ring.Taper, 1d)).Min(double.Max(held.Ring.Taper, 1d));
            return Handles.Of(pull.Times(taper)) with { Beside = [inside, outside] };
        }).IfNone(() => Handles.Of(pull));
        return [
            handle.Drawn(new PartFrame.Model(Plane.WorldXY with { Origin = gripOrigin }), edge).Gripped(grip => grip with {
                Rank = 6, Role = WidgetRole.Edge,
                Style = grip.Style with { PickboxRadius = section.IsSome ? 7d : 8d, Reveal = WidgetReveal.Near(18d) },
                Scroll = state.Value.Arch.Ring.Map<Bound>(_ => state.Of(ArchParameters.StoneCount)),
                Tooltip = section.IsSome ? "Drag to size the ring · Scroll for stones · N types count" : "Pull outward to add stones",
                Readout = grip.Readout.Map(readout => section.IsSome
                    ? readout + new Readout(new ReadoutRun.Text("   "), StoneCount(state.Of(ArchParameters.StoneCount))) : readout),
                Shown = Some(section.Map(held => Fits(grip, arch, held.Ring.Crown, 6d)).IfNone(() => Fits(grip, arch, 1d, 30d))),
            }),
        ];
    }

    private static Seq<Handle> Slope(Bound<double> slope, Arch arch, RingSection section, WidgetState<ArchState> _) {
        (Plane plane, Point3d end) = ArchGuides.SlopeGuide(arch, section);
        return [
            Handles.Of(new PartMotion.Rotate(slope, plane)).Drawn(new PartFrame.Model(Plane.WorldXY with { Origin = end }), new Primitive.Path(ScalarPoint.Origin))
                .Gripped(static grip => grip with { Rank = 1, Style = Square(120d, 12d) }),
        ];
    }

    private static PropertyHandle<ArchState, double> Jambed(Expression<Func<ArchRing, double>> member, Func<ArchRing, double> opposite, double side) {
        (Property<ArchState, double> jamb, Property<ArchState, double> paired) = ArchParameters.Jamb(member, opposite);
        return RingPart(jamb, (value, arch, _, state) => {
            Point3d front = arch.Span.At((side + 1d) / 2d);
            Plane plane = new(front, arch.Inward, side * arch.Span.Frame.XAxis);
            Point3d back = arch.AtDepth(state.Value.Depth)(front);
            Handle Grip(Bound<double> target)
                => Handles.Of(new PartMotion.Rotate(target, plane)).Drawn(new PartFrame.Model(Plane.WorldXY with { Origin = back }), new Primitive.Path(ScalarPoint.Origin))
                    .Gripped(static grip => grip with { Rank = 4, Style = Square(100d, 11d) });
            return Handles.Paired(KeyModifiers.Primary, [Grip(value)], [Grip(state.Of(paired))]);
        }) with {
            Explanation = static state => GuideDrawing.Plan(state.Arch),
            Follows = static state => Readout.Of($"{Readout.Length(state.Span + state.Stone.Splay(state.Stone.Depth))} at the back"),
        };
    }

    // --- [STONES]

    private static readonly WidgetStyle s_lit = new() { Opacity = Some<Scalar>(0.45) };

    private static Seq<(int Index, Handle Handle)> Joints(Bound<int> count, Bound<double> joint, Arch arch, RingSection section,
        Option<int> inspected)
        => count.Domain is Domain<int>.Measured { Scale: var scale } && scale.Low.At < scale.High.At
            ? ArchGuides.JointGuides(arch, section, scale)
            .Map(row => {
                Handle handle = BedGrip(count, row.Track, row.Bed, 7, section.Ring.Crown * arch.Length).Gripped(grip => grip with {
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

    private static Seq<Handle> KeySides(Bound<double> width, Bound<int> count, Arch arch, RingSection section)
        => width.Domain is Domain<double>.Measured measured ? section.Middle.ToSeq()
            .Bind(middle => ArchGuides.KeySideGuides(arch, section, middle, measured.Scale)).Map(guide =>
            BedGrip(width, guide.Track, guide.Bed, 6, section.Ring.Crown * arch.Length)
                .Gripped(grip => grip with {
                    Scroll = Some<Bound>(count),
                    Tooltip = "Drag to widen the keystone · Scroll for stones",
                    HoverInstance = new Key.Ordinal((uint)guide.Index),
                }) with {
                Follows = "of a stone",
            }).Strict() : [];

    private static Handle BedGrip(Bound value, Track track, Line bed, int rank, double thickness) {
        Point3d middle = bed.PointAt(0.5d);
        Vector3d half = bed.Direction / 2d;
        return Handles.Along(value, track)
            .Drawn(new PartFrame.Model(Plane.WorldXY with { Origin = middle }), new Primitive.Path(Point3d.Origin - half, Point3d.Origin + half))
            .Gripped(grip => grip with {
                Role = WidgetRole.Edge,
                Rank = rank,
                Style = grip.Style with { PickboxRadius = 6d, Reveal = WidgetReveal.Near(15d) },
                Shown = Some(thickness >= 9d * new Scalar.PointAt(grip)),
            });
    }

    private static readonly PropertyHandle<ArchState> s_stones = RingPart(ArchParameters.Thrust, static (_, arch, section, state) => {
        Seq<(Seq<System.Numerics.Complex> Inner, Seq<System.Numerics.Complex> Outer)> outlines = section.StoneOutlines;
        Bound<int> count = state.Of(ArchParameters.StoneCount);
        Seq<(int Index, Handle Handle)> joints = Joints(count, state.Of(ArchParameters.Joint), arch, section, HoveredBed(state));
        Seq<Handle> sides = section.Ring.Keystone ? KeySides(state.Of(ArchParameters.KeyWidth), count, arch, section) : [];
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
        bool foot = !middle && !arch.Shape.Type.HasSkewback && (stone is 0 || stone == section.Ring.Count - 1);
        Bound<double> pull = state.Of(middle ? ArchParameters.KeyProjection : foot ? ArchParameters.Foot : ArchParameters.Ring);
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
            Step = middle ? None : Some<Bound>(state.Of(ArchParameters.Ring)),
            Click = Some(middle ? state.Press(ArchParameters.Keystone, static set => !set) : state.Press(ArchParameters.Thrust, static shown => !shown)),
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
            Readout measured = Readout.Of($"Inside {Readout.Length(inside * arch.Length)}   Outside {Readout.Length(outside * arch.Length)}\n");
            return state.Value.Thrust ? measured : measured + ThrustSolutions.Known(arch).Map(result => result.Match(
                Succ: solution => (Readout)(ThrustReadout.Status(solution, arch) + "\n"),
                Fail: error => (Readout)(ThrustSolutions.Unavailable(arch, error) + "\n")))
                .IfNone((Readout)"Calculating thrust\n");
        }
    }

    // --- [HANDLES]

    internal static PropertyHandle<ArchState, double> Left { get; } = Jambed(static ring => ring.LeftJamb, static ring => ring.RightJamb, -1d);
    internal static PropertyHandle<ArchState, double> Right { get; } = Jambed(static ring => ring.RightJamb, static ring => ring.LeftJamb, 1d);

    public static Seq<PropertyHandle<ArchState>> Controls { get; } = [
        s_springings,
        Part(ArchParameters.Stilt, SpringingLine) with {
            Matched = Matches(static (arch, other) => Caught(other.Facing.PointAt(other.Length / 2d, 0d), arch.Facing.PointAt(-arch.Length / 2d, 0d), 1.4d, GuideDrawing.Broken)),
            Follows = static state => Readout.Of($"crown at {Readout.Length(state.Arch.Stilt + state.Arch.Shape.Profile.Rise * state.Span)}"),
        },
        Part(ArchParameters.Ring, Ring) with {
            Follows = static state => state.Arch.Ring.IsNone ? "A line, no stones" : new Readout(),
        },
        RingPart(ArchParameters.Foot, static (foot, arch, section, _) =>
            Seq(0d, 2d).Map(station => Handles.Along(foot, ArchGuides.FootRay(arch, section, station))
                .Gripped(grip => grip with {
                    Rank = 1,
                    Style = Square(120d, 12d),
                    HoverInstance = new Key.Ordinal(station is 0d ? 0U : (uint)section.Ring.Count),
                }))) with {
            Offered = static state => state.Arch.Ring.IsSome && !state.Type.HasSkewback,
        },
        RingPart(ArchParameters.Slope, Slope) with {
            Offered = static state => state.Arch.Ring.IsSome && state.Type.HasSkewback,
            Explanation = static state => GuideDrawing.SettingOutOf(state.Arch),
            Alongside = static state => GuideDrawing.SettingOutBeside(state.Arch),
            Follows = static state => Readout.Of($"joints meet {Readout.Length(state.Span / 2d * double.Tan(state.Stone.Slope))} below"),
        },
        Typed(ArchParameters.StoneCount) with {
            Offered = static state => state.Arch.Ring.IsSome,
            Explanation = static state => GuideDrawing.Joints(state.Arch),
        },
        RingPart(ArchParameters.Depth, static (depth, arch, section, _) =>
            Handles.InSight(ArchGuides.DepthGuides(arch, section).Map((guide, index) =>
                Handles.Along(depth, guide.Ray, guide.Scale).Arrowed(new Plane(guide.Corner, arch.Inward))
                    .Gripped(grip => grip with {
                        Rank = 2, Style = grip.Style with { PickboxRadius = 13d, Reveal = WidgetReveal.Near(130d) },
                        HoverInstance = new Key.Position((guide.Corner - arch.Facing.Origin) * arch.Facing.XAxis < 0d ? 0u : 1u).Under(new Key.Ordinal((uint)index)),
                    })))) with {
            Matched = Matches(static (_, other) => Caught(other.Span.Start,
                other.AtDepth(other.Ring.Map(static ring => ring.Depth).IfNone(0d))(other.Span.Start), 3d)),
            Follows = static state => state.Arch.OutwardDepth != state.Placed.OutwardDepth ? "on the other side" : new Readout(),
        },
        Typed(ArchParameters.KeyProjection) with { Offered = static state => state.Arch.Ring.Exists(static ring => int.IsOddInteger(ring.Count)) },
        Typed(ArchParameters.KeyWidth) with { Offered = static state => state.Arch.Ring.Exists(static ring => ring.Keystone) },
        Left, Right,
        Part(ArchParameters.Tilt, Turning) with {
            Offered = static state => state.Arch.Span.Tilt.IsSome,
        },
        Part(ArchParameters.Bays, Row) with { Follows = static state => state.Bays > 1 ? Readout.Of($"pier {Readout.Length(state.Pier)}") : new Readout() },
        Typed(ArchParameters.Piers) with { Offered = static state => state.Bays > 1 },
        Part(ArchParameters.Pier, static (pier, arch, _) =>
            (arch.Row.Rail.IsNone ? Some(Handles.Along(pier, ArchGuides.PierRay(arch)))
                : ArchGuides.RowTracks(arch).Pier.Map(curve => Handles.Of(new PartMotion.Along(pier, curve))))
            .ToSeq().Map(static handle => (handle with { Appearance = new HandlePaint.Paint(GuideDrawing.Ink) })
                .Gripped(static grip => grip with { Rank = 2, Style = grip.Style with { PickboxRadius = 12d, Reveal = WidgetReveal.Near(90d) } })))
            with { Offered = static state => state.Bays > 1, Follows = static state => string.Create(CultureInfo.CurrentCulture, $"{state.Bays} bays") },
        s_stones, Typed(ArchParameters.Type), Typed(ArchParameters.Name),
        Typed(ArchParameters.Heading) with { Offered = static state => state.Arch.Row.Rail.IsNone && state.Arch.Wall.IsNone },
        Typed(ArchParameters.Crown) with { Offered = static state => state.Type.Crowns.Count > 1 },
        Typed(ArchParameters.Lobes) with { Offered = static state => state.Type.Lobes.IsSome },
        Typed(ArchParameters.Keystone) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(ArchParameters.Joint) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(ArchParameters.Rings) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(ArchParameters.RingStep) with { Offered = static state => state.Arch.Ring.Exists(static ring => ring.Rings > 1) },
        Typed(ArchParameters.WholeBricks) with { Offered = static state => state.Arch.Ring.IsSome },
        Typed(ArchParameters.Corner) with { Offered = static state => state.Arch.Ring.IsSome && state.Arch.Shape.Profile.Pointed && !state.Type.HasSkewback },
    ];

    public static Seq<PropertyHandle<ArchState>> All { get; } = Crown(None).Cons(Controls);
    public static Seq<PropertyHandle<ArchState>> Placement { get; } = [s_springings];
}
