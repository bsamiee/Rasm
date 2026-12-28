using System.Globalization;
using System.Numerics;
using Arches.Viewport.Controls;
using Arches.Viewport.Drawing;
using MathNet.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Callouts;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using SkiaSharp;

namespace Arches.Viewport.Inspection;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ArchDetail(ArchState State, RhinoViewport Viewport, CalloutViewport Screen, Seq<SKRect> Occupied,
    Seq<(Point2d From, Point2d To)> Leaders = default) {
    private static readonly ColorBinding s_paper = GuideDrawing.Ground.With(new ColorModifier.Mix(GuideDrawing.Ink, 0.065d));
    private static readonly (double Pitch, double Width, ColorBinding Ink) s_hatch = (8d, 0.72d, GuideDrawing.Faded(GuideDrawing.Active, 0.42d));

    private double Short => int.Min(Screen.Port.Width, Screen.Port.Height) / Screen.Dpi;
    private Point2d Client(Point3d point) => Screen.Project(point).IfNone(Point2d.Unset);
    private double Radius => double.Clamp(0.16d * Short, 49d, 114d);

    // --- [DRAWING]

    private static CalloutMark.Grid Grid(DocumentUnits units, double scale, Point2d origin)
        => new(Graduation.Linear(units, 18d / scale).Step * scale, GuideDrawing.Faded(GuideDrawing.Ink, 0.11d), 0.8d) { Origin = origin };

    internal static CalloutMark.Dimension Measured(Point2d from, Point2d to, double offset, Readout text, bool active = true)
        => new(from, to, offset, GuideDrawing.Ink, active ? GuideDrawing.Active : GuideDrawing.Ink) {
            Caption = Some((text, 11d)), CaptionInk = active ? Some(GuideDrawing.Active) : None,
        };

    private static CalloutMark.Dimension Noted(Point2d from, Point2d to, double offset, Readout text)
        => Measured(from, to, offset, text, active: false) with { Caption = Some((text, 10.5d)), Width = 1d };

    internal static CalloutMark.Label Lettered(Point2d at, Readout text, double size = 11d) => new(at, text, GuideDrawing.Ink, size);

    private Option<CalloutPlacement> Drawn(WidgetState<ArchState> widget, Point3d source, double radius, Readout title, double scale, Seq<CalloutMark> marks,
        Option<Primitive.Inset.Model> model = default, Option<Key> occurrence = default, [System.Runtime.CompilerServices.CallerMemberName] string role = "") {
        using DimensionStyle dimensions = widget.Document.DimStyles.Current;
        Key slot = new Key.Named(role).Under(new Key.Named(State.Owner.ToString("N")));
        Option<Key> target = occurrence || ArchParts.Target(widget);
        double headroom = Screen.Project(source).Map(static point => point.Y).IfNone(0d) / (Screen.Dpi * widget.Presence.EffectiveScale);
        Callout callout = new(source, radius, title, marks) {
            Slot = target.Map(key => key.Under(slot)).IfNone(slot),
            Scale = Some(new CalloutScale(scale)),
            Dimensions = CalloutDimensionStyle.From(dimensions),
            Siting = Siting with {
                KeepClear = Screen.Project(source).ToSeq() + widget.PointerIn(Screen.Id).ToSeq(),
                Toward = Some(new Vector2d(0d, 1d)),
                Directions = 16,
                Gaps = [Gap.Group, new StyleLength { Controls = 2f }, new StyleLength { Controls = 3f }],
            },
            CaptionPlacements = headroom > 2d * radius ? [CalloutCaption.Above, CalloutCaption.Below] : [CalloutCaption.Below, CalloutCaption.Above],
            Leader = new WidgetStyle { Stroke = Some<WidgetPaint>(GuideDrawing.Faded(GuideDrawing.Ink, 0.55d)), Width = Some<Scalar>(0.85d), Dash = DashPattern.Of(2d, 3d), HaloWidth = 0d },
            Paper = GuideDrawing.Faded(s_paper, model.IsSome ? 0.20d : 0.94d),
            Model = model,
        };
        return Callout.Arrange([callout], widget, Viewport, Screen, Occupied).ToOption().Bind(static rows => rows.Head)
            .Bind(static row => row.ToOption().Flatten());
    }

    internal ArchDetail Avoiding(CalloutPlacement pose) => this with {
        Occupied = Occupied + (pose.Occupied + pose.Destination).Distinct(),
        Leaders = Leaders + pose.Leader,
    };

    internal CalloutSiting Siting => new() {
        KeepClearLines = Leaders,
        Outlines = (State.Beside.Map(static row => row.Bay) + State.Arch.Stood).Bind(static bay =>
            bay.Ring.Map(ring => Seq(bay.Contour, bay.Contour.Map(bay.AtDepth(ring.Depth)))).IfNone([bay.Contour])),
        Avoid = [State.Arch.Span.Start, State.Arch.Top, State.Arch.Span.End],
    };

    private bool Foreshortened(Arch bay, double pixels) {
        double span = bay.Length * pixels / Screen.Dpi;
        return span < 130d
            || Client(bay.Span.Start).DistanceTo(Client(bay.Span.End)) / Screen.Dpi < double.Min(68d, 0.24d * span)
            || double.Abs(bay.Facing.ZAxis * Viewport.CameraDirection) < 0.24d;
    }

    // --- [INSPECTION]

    internal Option<CalloutPlacement> Inspect(WidgetState<ArchState> widget)
        => Short < 188d ? None : Sight(widget).Bind(bay =>
            Viewport.GetWorldToScreenScale(bay.Span.Frame.Origin, out double pixels) ? Chosen(widget, bay, pixels) : None);

    private Option<Arch> Sight(WidgetState<ArchState> widget) {
        Seq<Arch> bays = State.Arch.Stood;
        return widget.Held || ArchParts.Target(widget).IsSome ? bays.Head
            : widget.PointerIn(Screen.Id).Bind(Near) | bays.Head;

        Option<Arch> Near(Point2d cursor) {
            Seq<(Arch Bay, double Distance)> projected = bays.Choose(bay =>
                from left in Screen.Project(bay.Span.Start)
                from right in Screen.Project(bay.Span.End)
                from top in Screen.Project(bay.Top)
                select (bay, double.Min(Distance(left, right), double.Min(Distance(left, top), Distance(top, right)))));
            return projected.Head.Map(_ => projected.MinBy(static bay => bay.Distance).Bay);

            double Distance(Point2d from, Point2d to)
                => new Line(new Point3d(from.X, from.Y, 0d), new Point3d(to.X, to.Y, 0d))
                    .DistanceTo(new Point3d(cursor.X, cursor.Y, 0d), limitToFiniteSegment: true);
        }
    }

    private Option<CalloutPlacement> Chosen(WidgetState<ArchState> widget, Arch subject, double pixels) {
        bool foreshortened = Foreshortened(subject, pixels);
        Option<Key> field = ArchParts.Field(widget);
        bool left = widget.Active(ArchParts.Left.Value);
        bool depth = widget.Active(ArchParameters.Depth);
        bool row = widget.Active(ArchParameters.Bays) || widget.Active(ArchParameters.Pier);
        Point2d cursor = widget.PointerIn(Screen.Id).IfNone(() => Client(subject.Top));
        bool starts = ArchParts.Target(widget).Match(
            Some: key => key is Key.Path { Segments: [.., Key.Position { Index: var end }] } ? end is 0 : NearStart(),
            None: NearStart);
        bool NearStart() => cursor.DistanceTo(Client(subject.Span.Start)) < cursor.DistanceTo(Client(subject.Span.End));
        Option<RingSection> masonry = subject.Section;
        bool sectioned = widget.Active(ArchParameters.Ring) || widget.Active(ArchParameters.Foot);
        bool stone = (widget.Inspecting || widget.Held || ArchParts.HoveredStone(widget.Hovered).IsNone)
            && Seq<Property<ArchState>>(ArchParameters.KeyProjection, ArchParameters.KeyWidth, ArchParameters.StoneCount, ArchParameters.Joint, ArchParameters.Ring, ArchParameters.Foot)
                .Exists(widget.Active);
        Option<(int Bay, int Bed)> plotBed = widget.Inspecting && !widget.Held && field.IsNone ? ThrustDrawing.SelectedBed(widget.Hovered, State.Owner)
            | (State.Thrust ? ArchParts.HoveredBed(widget).Map(static bed => (Bay: 0, Bed: bed)) : None) : None;
        bool lost = ((widget.Holds(ArchParameters.StoneCount) && widget.Captured.IsSome)
            || field.Exists(static key => key is Key.Path { Segments: [.., Key.Ordinal] })) && ArchParts.HoveredBed(widget).IsNone;
        return (Plan: left || depth || widget.Active(ArchParts.Right.Value), Full: widget.Inspecting || foreshortened) switch {
            _ when lost => None,
            _ when field.IsSome => masonry.Bind(section => Magnified(widget, subject, section, cursor, foreshortened)),
            (true, _) when widget.Held || widget.Inspecting => Plan(widget, subject, left || (depth && starts) ? -1d : 1d, depth),
            (true, _) => None,
            _ when plotBed.IsSome => (from picked in plotBed
                                      from bay in State.Arch.Stood.At(picked.Bay)
                                      from section in bay.Section
                                      from standing in ThrustSolutions.Known(bay).Bind(static result => result.ToOption())
                                      from bed in standing.Beds.At(picked.Bed)
                                      select ForceDetail(widget, bay, section, picked.Bay, standing, bed)).Flatten(),
            (_, true) when widget.Active(ArchParameters.Tilt) => Moved(State.Placed, widget),
            _ when row && (widget.Held || widget.Inspecting || foreshortened) && State.Arch.Row.Rail.IsSome => RowPlan(widget, cursor),
            _ when stone && (!foreshortened || sectioned || widget.Active(ArchParameters.Joint)) =>
                masonry.Bind(section => Magnified(widget, subject, section, cursor, foreshortened)),
            (_, true) => Elevation(widget, subject, widget.Active(ArchParameters.Span) ? starts ? subject.Span.Start : subject.Span.End : subject.Top,
                widget.Inspecting || row ? State.Bays : 1,
                stone ? masonry.Map(section => Selected(widget, subject, section, cursor)) : None),
            _ => None,
        };
    }

    private Option<CalloutPlacement> Fitted(WidgetState<ArchState> widget, Point3d source, string title, double reach, Seq<Point2d> extent,
        Func<Func<Point2d, Point2d>, double, Seq<CalloutMark>> geometry, [System.Runtime.CompilerServices.CallerMemberName] string role = "")
        => CalloutProjection.Fit(extent, reach).Bind(fit => Drawn(widget, source, Radius, title, fit.Scale,
            Grid(widget.Units, fit.Scale, fit.Project(Point2d.Origin)).Cons(geometry(fit.Project, fit.Scale)), role: role));

    // --- [ORTHOGRAPHIC]

    private Option<CalloutPlacement> Plan(WidgetState<ArchState> widget, Arch bay, double side, bool depthActive) {
        double end = (side + 1d) / 2d;
        return (from ring in bay.Ring
                from plan in bay.Footprint()
                from outside in bay.Footprint(outsideRing: true)
                select Draw(ring, plan, outside)).Flatten();

        Option<CalloutPlacement> Draw(ArchRing ring, (Line Front, Line Back) plan, (Line Front, Line Back) outside) {
            Point3d pivot = plan.Front.PointAt(end);
            Point2d Project(Point3d at) => new((at - pivot) * bay.Facing.XAxis, (at - pivot) * bay.Inward);
            Point3d back = plan.Back.PointAt(end);
            double depth = ring.Depth;
            Point2d front = Project(outside.Front.PointAt(end));
            Point2d rear = Project(back);
            Point2d far = Project(outside.Back.PointAt(end));
            Point2d square = new(0d, depth);
            double angle = side < 0d ? ring.LeftJamb : ring.RightJamb;
            return Fitted(widget, back, "Jamb plan", Radius - 22d, [Point2d.Origin, front, rear, far, square], (project, scale) => {
                (Point2d a, Point2d b, Point2d rightAngle) = (project(Point2d.Origin), project(front), project(square));
                (Point2d c, Point2d d) = (project(rear), project(far));
                ColorBinding turnInk = depthActive ? GuideDrawing.Ink : GuideDrawing.Active;
                Seq<CalloutMark> splay = rightAngle.DistanceTo(c) <= 1d
                    ? [Lettered(c + (d - c) / 2d + new Vector2d(0d, 12d), Readout.Of($"Back opening  {Readout.Length(plan.Back.Length)}"), 10.5d)]
                    : [
                        Measured(rightAngle, c, double.CopySign(10d, rear.X), Readout.Length(double.Abs(rear.X)), !depthActive),
                        new CalloutMark.Angular(a, double.Pi / 2d, -side * angle, double.Min(Radius / 2d, 0.55d * depth * scale), turnInk) {
                            Caption = Some((Readout.Angle(angle), 10.5d)),
                            Width = 1.45d,
                        },
                        new CalloutMark.Dot(c, 2.7d, turnInk),
                    ];
                return [
                    new CalloutMark.Path([a, b, d, c], GuideDrawing.Ink, 1.15d) { Closed = true, Fill = GuideDrawing.Faded(GuideDrawing.Ink, 0.08d) },
                    new CalloutMark.Path([a, rightAngle], GuideDrawing.Ink, 1d) { Dash = DashPattern.Of(4d, 3d) },
                    new CalloutMark.Path(depthActive ? [a, rightAngle] : [a, c], GuideDrawing.Active, 1.55d),
                    Measured(a, rightAngle, side * (13d + double.Max(0d, -side * rear.X * scale)), Readout.Length(depth), depthActive),
                    Noted(a, b, -side * 10d, Readout.Length(double.Abs(front.X))),
                    .. splay,
                ];
            });
        }
    }

    private Option<CalloutPlacement> RowPlan(WidgetState<ArchState> widget, Point2d cursor) {
        Arch arch = State.Arch;
        Point2d Project(Point3d point) => new((point - arch.Span.Frame.Origin) * arch.Span.Frame.XAxis, (point - arch.Span.Frame.Origin) * arch.Inward);
        Seq<(Line Front, Line Back)> plans = arch.Stood.Map(bay => {
            Line span = new(bay.Span.Start, bay.Span.End);
            return bay.Footprint(outsideRing: true).IfNone((Front: span, Back: span));
        }).Strict();
        Seq<Point2d> corners = plans.Bind(plan => Seq(plan.Front.From, plan.Front.To, plan.Back.From, plan.Back.To).Map(Project));
        Seq<(double Distance, int Index)> candidates = plans.Map((plan, index) => (cursor.DistanceTo(Client(plan.Front.PointAt(0.5d))), index));
        return candidates.Head.Bind(_ => Draw(candidates.MinBy(static candidate => candidate.Distance).Index));

        Option<CalloutPlacement> Draw(int selected) => Fitted(widget, plans[selected].Front.PointAt(0.5d), "Row plan", Radius - 23d, corners, (project, _) => {
            Point2d At(Point3d point) => project(Project(point));
            bool pier = widget.Active(ArchParameters.Pier);
            Seq<CalloutMark> shells = plans.Map(CalloutMark (plan, index) => {
                bool active = index == selected;
                ColorBinding ink = active && !pier ? GuideDrawing.Active : GuideDrawing.Ink;
                return plan.Front == plan.Back
                    ? new CalloutMark.Path([At(plan.Front.From), At(plan.Front.To)], ink, active ? 1.8d : 1.15d)
                    : new CalloutMark.Path([At(plan.Front.From), At(plan.Front.To), At(plan.Back.To), At(plan.Back.From)], ink,
                        active ? 1.4d : 0.85d) { Closed = true, Fill = GuideDrawing.Faded(ink, active ? 0.15d : 0.06d) };
            });
            int pair = int.Min(selected, plans.Count - 2);
            return pair < 0 ? shells : shells.Add(Gap(plans[pair].Front.To, plans[pair + 1].Front.From));

            CalloutMark Gap(Point3d from, Point3d to)
                => Measured(At(from), At(to), -12d, Readout.Of($"Front gap  {Readout.Length(from.DistanceTo(to))}"), pier);
        });
    }

    private Option<CalloutPlacement> Elevation(WidgetState<ArchState> widget, Arch subject, Point3d source, int count, Option<int> selected) {
        Arch arch = State.Arch;
        bool rising = widget.Active(ArchParameters.Rise);
        bool stilting = widget.Active(ArchParameters.Stilt);
        bool spanning = widget.Active(ArchParameters.Span);
        Seq<Arch> bays = count > 1 ? arch.Stood.Take(count) : [subject];
        Arch axis = count > 1 ? arch : subject;
        Transform elevation = Transform.PlaneToPlane(new Rhino.Geometry.Plane(axis.Span.Frame.Origin, axis.Span.Frame.XAxis, axis.Up), Rhino.Geometry.Plane.WorldXY);
        Point2d Project(Point3d point) => new(elevation * point);
        Seq<Seq<Point2d>> backs = bays.Choose(bay => bay.Ring.Bind(ring => {
            Func<Point3d, Point3d> back = bay.AtDepth(ring.Depth);
            Point3d origin = bay.Facing.Origin;
            Vector3d shift = elevation * (back(origin) - origin);
            return ring.Square && double.Hypot(shift.X, shift.Y) <= bay.Length * ArchProfile.Tolerance
                ? None
                : Some(bay.Contour.Map(point => Project(back(point))).Strict());
        })).Strict();
        Seq<Point2d> extent = bays.Bind(bay => bay.Contour.Add(bay.Span.Start).Add(bay.Span.End).Map(Project)) + backs.Flatten();
        return bays.Head.Bind(first => Fitted(widget, source, "Elevation", Radius - 20d, extent, (project, _) => {
            Point2d At(Point3d point) => project(Project(point));
            Seq<CalloutMark> backEdges = backs.Map<CalloutMark>(outline =>
                new CalloutMark.Path(outline.Map(project), GuideDrawing.Faded(GuideDrawing.Ink, 0.6d), 0.8d) { Dash = DashPattern.Of(3d, 3d) });
            Seq<CalloutMark> faces = bays.Bind(bay => {
                Point2d Front(Complex point) => At(bay.At(point));
                Option<UnitAddress> lit = from at in selected.Filter(_ => bay == subject) from section in bay.Section from stone in section.Stones.At(at) select stone.Address;
                return ArchStone.Shown(bay).Map(CalloutMark (stone) => lit == Some(stone.Unit.Address)
                        ? new CalloutMark.Path(stone.Face.Map(Front), GuideDrawing.Active, 1.5d) { Fill = GuideDrawing.Faded(GuideDrawing.Active, 0.18d) }
                        : new CalloutMark.Path(stone.Face.Map(Front), GuideDrawing.Ink, 0.9d) { Fill = GuideDrawing.Faded(GuideDrawing.Ink, 0.07d) })
                    .Add(new CalloutMark.Path(bay.Shape.Profile.Line.Sampled().Map(Front), rising && bay == subject ? GuideDrawing.Active : GuideDrawing.Ink, 1.35d));
            });
            bool row = bays.Count > 1;
            (Point3d from, Point3d to) = (first.Span.Start, row && arch.Row.Rail.IsNone ? bays[^1].Span.End : first.Span.End);
            Point3d springing = first.Span.Frame.Origin + first.Up * first.Stilt;
            double rise = springing.DistanceTo(first.Top);
            Seq<CalloutMark> measures = row
                ? [Measured(At(first.Span.End), At(bays[1].Span.Start), 12d, Readout.Of($"Pier  {Readout.Length(first.Span.End.DistanceTo(bays[1].Span.Start))}"),
                    widget.Active(ArchParameters.Pier))]
                : [
                    .. first.Stilt > 0d ? Seq<CalloutMark>(new CalloutMark.Path([
                        At(from + first.Up * first.Stilt), At(to + first.Up * first.Stilt),
                    ], stilting ? GuideDrawing.Active : GuideDrawing.Ink, 0.85d) { Dash = DashPattern.Of(4d, 3d) }) : [],
                    .. selected.Map(index => Lettered(At(first.Facing.PointAt(-0.19d * first.Length, rise / 2d)),
                        string.Create(CultureInfo.CurrentCulture, $"Stone {index + 1}"))).ToSeq(),
                    Measured(At(springing), At(first.Top), 0d, Readout.Length(rise), rising),
                    Measured(At(first.Span.Frame.Origin), At(springing), 0d, Readout.Length(first.Stilt), stilting),
                    new CalloutMark.Dot(At(first.Top), 2.7d, rising ? GuideDrawing.Active : GuideDrawing.Ink),
                ];
            return [.. backEdges, .. faces, Measured(At(from), At(to), -10d, Readout.Length(from.DistanceTo(to)), spanning), .. measures];
        }));
    }

    // --- [STONEWORK]

    private int Selected(WidgetState<ArchState> widget, Arch bay, RingSection section, Point2d cursor, bool joint = false) {
        int count = section.Stones.Count;
        double Distance(double station) => Client(bay.At(section.Across(station).Middle)).DistanceTo(cursor);
        Option<int> face = ArchParts.HoveredStone(ArchParts.Target(widget)).Filter(index => index < count);
        Option<int> bed = ArchParts.HoveredBed(widget).Filter(index => index <= count);
        bool free = widget.Field.IsNone;
        bool keyed = free && (widget.Active(ArchParameters.KeyProjection) || widget.Active(ArchParameters.KeyWidth));
        return (joint, keyed, free && widget.Active(ArchParameters.Foot)) switch {
            (true, _, _) => bed.Filter(index => index > 0 && index < count).IfNone(() => Range(1, count - 1).MinBy(index => Distance(section.Beds[index]))),
            (_, true, _) => section.Middle.IfNone(count / 2),
            (_, _, true) => face.IfNone(() => bed.Map(index => index is 0 ? 0 : count - 1).IfNone(() => Distance(0d) <= Distance(2d) ? 0 : count - 1)),
            _ => (face | bed.Map(index => index <= count / 2 ? int.Max(0, index - 1) : int.Min(index, count - 1)))
                .IfNone(() => Range(0, count).MinBy(index => Distance((section.Beds[index] + section.Beds[index + 1]) / 2d))),
        };
    }

    private Option<CalloutPlacement> Magnified(WidgetState<ArchState> widget, Arch arch, RingSection section, Point2d cursor, bool orthographic) {
        bool joint = section.Ring.Count > 1 && ArchParts.Field(widget).Match(key => key.Within(widget.Of(ArchParameters.Joint).Key),
            () => widget.Active(ArchParameters.Joint));
        int stone = Selected(widget, arch, section, cursor, joint);
        (Seq<Complex> inner, Seq<Complex> outer) = section.Stones[stone].Outlines(ArchStone.Drawn);
        bool ring = widget.Inspecting && !widget.Held && ArchParts.HoveredStone(ArchParts.Target(widget)).IsSome;
        Point2d Projected(Complex point) => Client(arch.At(point));
        return (widget.Field.IsNone && widget.Active(ArchParameters.KeyProjection), joint,
            widget.Active(ArchParameters.KeyWidth) && widget.Field.IsNone, widget.Active(ArchParameters.Foot)) switch {
                (true, _, _, _) => Key(),
                (_, true, _, _) => JointWidth(),
                (_, _, var wide, _) when ring || wide || widget.Active(ArchParameters.StoneCount) || widget.Field.IsSome =>
                    Draw(new Joint(inner[0], inner[^1]), inner + outer.Rev(), string.Create(CultureInfo.CurrentCulture, $"Stone {stone + 1}"),
                        (face, _) => Blocked(widget, arch, section, stone, face, wide ? None : Some(ring)), whole: true),
                (_, _, _, true) => Across(section.Across(stone is 0 ? section.Beds[0] : section.Beds[^1]), "Foot", "Springing section"),
                _ => Across(section.Across(NearestStation(section, Projected, cursor)), "Ring", "Ring section"),
            };

        Option<CalloutPlacement> Key() {
            Joint bed = new(section.Outer(1d), section.Outer(1d, section.Raised(stone)));
            bool flush = Complex.Abs(bed.Span) <= ArchProfile.Tolerance;
            return Draw(bed, flush ? inner + outer.Rev() : [bed.Intrados, bed.Extrados], "Keystone projection",
                (face, radius) => Keyed(widget.Units, arch, section, stone, face, bed, radius), whole: flush);
        }

        Option<CalloutPlacement> JointWidth() {
            Joint previous = section.Stones[stone - 1].Beds[1];
            return Draw(new Joint(previous.Intrados, inner[0]), [previous.Intrados, inner[0], previous.Extrados, outer[0]], "Joint width",
                (face, radius) => Opened(arch.Length, section, stone, face, previous.Intrados, inner[0], radius), closest: 36d);
        }

        Option<CalloutPlacement> Across(Joint bed, string name, string label) => Draw(bed, [bed.Intrados, bed.Extrados], label,
            (face, radius) => Bed(arch, face, bed, name, radius));

        Option<CalloutPlacement> Draw(Joint bed, Seq<Complex> outline, Readout title, Func<Func<Complex, Point2d>, double, Seq<CalloutMark>> marks,
            bool whole = false, double closest = 12d) {
            return widget.Held || widget.Inspecting || widget.Field.IsSome || orthographic || Projected(bed.Intrados).DistanceTo(Projected(bed.Extrados)) / Screen.Dpi is >= 0.25d and < 26d
                ? Fit() : None;

            Option<CalloutPlacement> Fit() {
                double radius = double.Min(Radius, 104d);
                Complex pivot = (whole ? Load.Region(section.Stones[stone].Face, 1d).ToOption().Map(static load => load.At) : None)
                    .IfNone(() => outline.Fold(Complex.Zero, static (total, at) => total + at) / outline.Count);
                Point3d focus = arch.At(pivot);
                Seq<Point3d> fit = arch.At(outline);
                double reach = radius * (whole ? 0.76d : 0.55d);
                return (orthographic ? CalloutProjection.Fit(arch.Facing, focus, fit, reach)
                    : CalloutProjection.Fit(Viewport, Screen, focus, fit, reach, new Interval(whole ? 1d : 1.25d, closest), arch.At(inner[0])))
                    .Bind(projection => Sheet(projection, radius));
            }

            Option<CalloutPlacement> Sheet(CalloutProjection projection, double radius) {
                Point2d Face(Complex point) => projection.Project(arch.At(point));
                Option<Primitive.Inset.Model> image = !State.Parts.IsEmpty && State.Arch == State.Placed
                    ? Some(projection.Model(radius) with { Objects = State.Parts }) : None;
                ColorBinding ink = GuideDrawing.Faded(GuideDrawing.Ink, image.IsSome ? 0.32d : 0.59d);
                Option<ColorBinding> fill = image.IsNone ? Some(GuideDrawing.Faded(GuideDrawing.Ink, 0.34d)) : None;
                Seq<CalloutMark> context = ArchStone.Shown(arch).Map(stone => stone.Face.Map(Face).Strict())
                    .Filter(points => points.Min(static point => point.X) <= radius && points.Max(static point => point.X) >= -radius
                        && points.Min(static point => point.Y) <= radius && points.Max(static point => point.Y) >= -radius)
                    .Map<CalloutMark>(points => new CalloutMark.Path(points, ink, 0.9d) { Closed = true, Fill = fill });
                Option<int> selected = ArchParts.HoveredBed(widget);
                Point3d anchor = selected.Bind(index => section.Beds.At(index)).Map(at => arch.At(section.Across(at).Extrados)).IfNone(() => arch.At(bed.Extrados));
                return Drawn(widget, anchor, radius, title, projection.PointsPerUnit, context + marks(Face, radius), image, role: nameof(Magnified));
            }
        }
    }

    private static double NearestStation(RingSection section, Func<Complex, Point2d> project, Point2d cursor) {
        static Point3d Screen(Point2d at) => new(at.X, at.Y, 0d);
        Polyline lip = [.. section.Sections.Map(cut => Screen(project(cut.Joint.Extrados)))];
        double parameter = lip.ClosestParameter(Screen(cursor));
        int start = int.Clamp((int)parameter, 0, lip.Count - 1);
        return double.Lerp(section.Sections[start].At, section.Sections[int.Min(start + 1, lip.Count - 1)].At, parameter - start);
    }

    private static Seq<CalloutMark> Keyed(DocumentUnits units, Arch arch, RingSection section, int k, Func<Complex, Point2d> face, Joint crown, double radius) {
        (double from, double to) = section.Spans[k];
        Seq<Point2d> top = section.Stones[k].Outlines(ArchStone.Drawn).Extrados.Map(face).Strict();
        (Point2d a, Point2d b) = (face(crown.Intrados), face(crown.Extrados));
        double added = crown.Span.Imaginary * arch.Length;
        double height = (crown.Extrados.Imaginary - arch.Shape.Profile.Rise) * arch.Length;
        Seq<Point2d> flush = section.Extrados(from, to).Map(face);
        Vector2d delta = b - a;
        Seq<CalloutMark> drawn = [
            new CalloutMark.Path(top + flush.Rev(), GuideDrawing.Active, 0d) { Closed = true, Fill = GuideDrawing.Faded(GuideDrawing.Active, 0.11d), Hatch = s_hatch },
            new CalloutMark.Path(flush, GuideDrawing.Ink, 1.15d) { Dash = DashPattern.Of(5d, 3d) },
            new CalloutMark.Path(top, GuideDrawing.Active, 1.75d),
        ];
        double projection = section.Ring.KeyProjection * arch.Length;
        bool pointed = double.Abs(projection - added) >= Quantities.As(units.Resolution.Length, units.Length) / 2d;
        static Seq<CalloutMark> Caption(double x, Readout label, double value) => [Lettered(new Point2d(x, 7d), label, 10.5d), Lettered(new Point2d(x, -7d), Readout.Length(value))];
        return delta.Length > 2d && added > 0d
            ? drawn + Seq<CalloutMark>(
                new CalloutMark.Dimension(a, b, 0d, GuideDrawing.Ink, GuideDrawing.Active),
                new CalloutMark.Graduated(a, b, Graduation.Linear(units, 9d * added / delta.Length), added,
                    static index => (index % 5 is 0 ? -6d : -3d, 0.95d, GuideDrawing.Ink)))
                + Caption(-0.47d * radius, pointed ? "Projection" : "At tip", pointed ? projection : added)
                + Caption(0.47d * radius, pointed ? "At tip" : "Height", pointed ? added : height)
            : drawn.Add(Lettered(Point2d.Origin, "Flush with ring"));
    }

    private static Seq<CalloutMark> Opened(double length, RingSection section, int k, Func<Complex, Point2d> face, Complex first, Complex second, double radius) {
        (Complex prior, Complex following) = (section.Stones[k - 1].Beds[1].Extrados, section.Stones[k].Beds[0].Extrados);
        (Point2d previous, Point2d next, Point2d a, Point2d b) = (face(prior), face(following), face(first), face(second));
        (double inside, double outside) = (Complex.Abs(first - second), Complex.Abs(prior - following));
        Point2d middle = previous + (next - previous) / 2d;
        Vector2d along = b - a;
        Vector2d normal = along.IsTiny() ? Vector2d.Zero : new Vector2d(-along.Y, along.X) / along.Length;
        double side = double.CopySign(1d, normal * (middle - Point2d.Origin));
        Seq<CalloutMark> drawn = [
            new CalloutMark.Path([a, b, next, previous], GuideDrawing.Active, 0d) { Closed = true, Fill = GuideDrawing.Faded(GuideDrawing.Active, 0.18d), Hatch = s_hatch },
            new CalloutMark.Path([a, previous], GuideDrawing.Active, 1.6d),
            new CalloutMark.Path([b, next], GuideDrawing.Active, 1.6d),
        ];
        Readout insideWidth = Readout.Of($"Inside  {Readout.Length(inside * length)}");
        Readout outsideWidth = Readout.Of($"Outside  {Readout.Length(outside * length)}");
        Seq<CalloutMark> dimensions = (double.Max(inside, outside), along.Length) switch {
            ( <= ArchProfile.Tolerance, _) => [new CalloutMark.Path([Point2d.Origin, middle], GuideDrawing.Active, 1.45d), Lettered(new Point2d(0d, -20d), "Closed joint")],
            (_, < 1d) => [
                Lettered(new Point2d(0d, 10d), insideWidth),
                Lettered(new Point2d(0d, -10d), outsideWidth),
            ],
            _ => [
                new CalloutMark.Path([Point2d.Origin, middle], GuideDrawing.Faded(GuideDrawing.Ink, 0.75d), 1d) { Dash = DashPattern.Of(4d, 3d) },
                Measured(a, b, -side * 12d, insideWidth),
                .. previous.DistanceTo(next) >= 1d
                    ? Seq<CalloutMark>(Noted(previous, next, side * 12d, outsideWidth))
                    : Seq<CalloutMark>(Lettered(Point2d.Origin + normal * (0.58d * side * radius), outsideWidth) with {
                        Angle = double.Atan2(along.Y, along.X),
                    }),
            ],
        };
        return drawn + dimensions;
    }

    private static Seq<CalloutMark> Blocked(WidgetState<ArchState> widget, Arch arch, RingSection section, int k, Func<Complex, Point2d> face, Option<bool> ring) {
        double middle = (section.Beds[k] + section.Beds[k + 1]) / 2d;
        (Seq<Complex> inner, Seq<Complex> outer) = section.Stones[k].Outlines(ArchStone.Drawn);
        (Seq<Point2d> within, Seq<Point2d> without) = (inner.Map(face).Strict(), outer.Map(face).Strict());
        Complex tip = outer.MaxBy(static point => point.Imaginary);
        (double inside, double outside) = section.Stones[k].Lengths;
        return [
            new CalloutMark.Path(within + without.Rev(), GuideDrawing.Active, 0d) { Closed = true, Fill = GuideDrawing.Faded(GuideDrawing.Active, 0.09d) },
            new CalloutMark.Path([within[0], without[0]], GuideDrawing.Active, 1.55d),
            new CalloutMark.Path([within[^1], without[^1]], GuideDrawing.Active, 1.55d),
            new CalloutMark.Path(within, GuideDrawing.Faded(GuideDrawing.Ink, 0.8d), 1d),
            new CalloutMark.Path(without, GuideDrawing.Faded(GuideDrawing.Ink, 0.8d), 1d),
            .. EdgeDimension(widget, without, 7d, Readout.Of($"Extrados  {Readout.Length(outside * arch.Length)}"), GuideDrawing.Ink),
            .. EdgeDimension(widget, within, -7d, Readout.Of($"Intrados  {Readout.Length(inside * arch.Length)}"), GuideDrawing.Active),
            .. ring.Match(
                Some: thick => Seq(
                    Lettered(new Point2d(0d, 7d), string.Create(CultureInfo.CurrentCulture, $"Stone {k + 1}")),
                    Lettered(new Point2d(0d, -7d), thick
                        ? Readout.Of($"Ring  {Readout.Length(Complex.Abs(section.Outer(middle) - section.Inner(middle)) * arch.Length)}")
                        : Readout.Of($"Joint  {Readout.Length(section.Ring.Joint * arch.Length)}"), 10.5d)),
                None: () => Seq(Lettered(Point2d.Origin, Readout.Of($"Height  {Readout.Length((tip.Imaginary - arch.Shape.Profile.Rise) * arch.Length)}")))),
        ];
    }

    private static Seq<CalloutMark> EdgeDimension(WidgetState<ArchState> widget, Seq<Point2d> edge, double offset, Readout caption, ColorBinding ink) {
        return (from path in ParametricCurve.Spline.Polyline(edge.Map(static point => new Point3d(point.X, point.Y, 0d).ToVector3D())).ToOption()
                from theme in widget.Theme
                select MeasuredEdge(path, theme)).IfNone([]);

        Seq<CalloutMark> MeasuredEdge(ParametricCurve path, SolvedTheme theme) {
            double length = path.Domain.End;
            double middle = length / 2d;
            Vector2d Normal(double at) {
                CurvePoint place = path.Evaluate(at);
                return new Vector2d(-place.Velocity.Y, place.Velocity.X);
            }

            Point2d At(double at, double distance) {
                CurvePoint place = path.Evaluate(at);
                return new Point2d(place.Position.X, place.Position.Y) + distance * Normal(at);
            }

            Seq<Point2d> dimension = path.Joins.Map(at => At(at, offset)).Strict();
            CalloutMark.Label label = new(At(middle, offset), caption, ink, 10.5d);
            SKRect bounds = caption.Measure(theme, new WidgetStyle { FontSize = Some<Scalar>(label.Size) }).Bounds;
            Vector2d normal = double.CopySign(1d, offset) * Normal(middle);
            Vector2d along = new(normal.Y, -normal.X);
            double clear = bounds.Height / 2d + 2d * theme.Stem;
            double shift = double.Max(0d, (length - bounds.Width) / 2d);
            return [
                new CalloutMark.Path(dimension, ink, 1.2d),
                .. Seq(0d, length).Map<CalloutMark>(index => new CalloutMark.Path(
                    [At(index, 0d), At(index, offset + double.CopySign(3d, offset))], GuideDrawing.Faded(ink, 0.65d), 0.85d)),
                label with {
                    Center = label.Center + clear * normal,
                    Angle = double.Ieee754Remainder(double.Atan2(along.Y, along.X), double.Pi),
                    Offsets = [Vector2d.Zero, shift * along, -shift * along, bounds.Height * normal, -2d * clear * normal],
                },
            ];
        }
    }

    private Option<CalloutPlacement> ForceDetail(WidgetState<ArchState> widget, Arch bay, RingSection section, int bayIndex, RingStability standing, BedThrust selected) {
        Joint joint = selected.Governing.Joint;
        int index = selected.Ordinal;
        Point3d anchor = bay.At(joint.Middle);
        return CalloutProjection.Fit(bay.Facing, anchor, [bay.At(joint.Intrados), bay.At(joint.Extrados)], 0.47d * Radius).Bind(fit => {
            Point2d Face(Complex point) => fit.Project(bay.At(point));
            Seq<CalloutMark> context = Seq(index - 1, index).Choose(stone => stone >= 0 && stone < section.Ring.Count ? Some(section.Stones[stone].Face.Flattened(ArchStone.Drawn)[0]) : None)
                .Map<CalloutMark>(face => new CalloutMark.Path(face.Map(Face), GuideDrawing.Faded(GuideDrawing.Ink, 0.67d), 0.9d) { Closed = true, Fill = GuideDrawing.Faded(GuideDrawing.Ink, 0.08d) });
            string name = ThrustSolutions.Name(selected, CultureInfo.CurrentCulture) + (selected.Result.Faces.IsEmpty ? "" : " · Governing face");
            Readout title = State.Bays > 1 ? string.Create(CultureInfo.CurrentCulture, $"Bay {bayIndex + 1} · {name}") : name;
            return Drawn(widget, anchor, Radius, title, fit.PointsPerUnit, [
                Grid(widget.Units, fit.PointsPerUnit, Face(Complex.Zero)), .. context, .. Bed(bay, Face, joint, "Bed", Radius, Some((standing, selected))),
            ], occurrence: ThrustDrawing.BedKey(State.Owner, bayIndex, index));
        });
    }

    // --- [THRUST]

    private static Seq<CalloutMark> Bed(Arch arch, Func<Complex, Point2d> face, Joint bed, string label, double radius,
        Option<(RingStability Solution, BedThrust Bed)> selected = default) {
        (Point2d a, Point2d b) = (face(bed.Intrados), face(bed.Extrados));
        double thickness = Complex.Abs(bed.Span) * arch.Length;
        double margin = 0.58d * radius;
        Option<Fin<RingStability>> solution = selected.Map(static held => Fin.Succ(held.Solution)) | ThrustSolutions.Known(arch);
        return a.DistanceTo(b) >= 1d ? solution.Map(result => result.Match(Succ: Traced, Fail: error => Seq<CalloutMark>(
                Lettered(new Point2d(0d, -margin), ThrustSolutions.Unavailable(arch, error), 10.5d) with { Ink = ThrustDrawing.Ink(BedPressure.Departure) })))
            .IfNone(() => Seq<CalloutMark>(Lettered(new Point2d(0d, -margin), "Calculating thrust", 10.5d)))
            .Add(Measured(a, b, 14d, Readout.Of($"{label}  {Readout.Length(thickness)}"), active: selected.IsNone) with { CaptionAngle = 0d })
            : [];

        Seq<CalloutMark> Traced(RingStability standing) {
            Seq<CalloutMark> bands = standing.Thirds.Map<CalloutMark>(band => {
                ColorBinding ink = ThrustDrawing.Ink(band.Pressure);
                return new CalloutMark.Path((band.Inside + band.Outside.Rev()).Map(face), ink, 0.65d) {
                    Closed = true, Fill = GuideDrawing.Faded(ink, 0.16d), Hatch = (7d, 0.55d, GuideDrawing.Faded(ink, 0.36d)),
                };
            });
            Seq<CalloutMark> traces = standing.Traces.Bind(segment => {
                Seq<Point2d> path = segment.Points.Map(face).Strict();
                Option<DashPattern> dash = ThrustDrawing.Dash(segment.Pressure);
                return Seq<CalloutMark>(new CalloutMark.Path(path, s_paper, 3.9d) { Dash = dash },
                    new CalloutMark.Path(path, ThrustDrawing.Ink(segment.Pressure), 2.25d) { Dash = dash });
            });
            Option<(double At, BedPressure Pressure, Option<JointThrust> Exact)> crossing = selected.Match(
                Some: held => Some(((1d + held.Bed.Governing.Eccentricity) / 2d, held.Bed.Pressure, Some(held.Bed.Governing))),
                None: () => Crossing(standing, bed));
            return bands + traces + crossing.ToSeq().Bind(row => Contact(row.At, row.Pressure, row.Exact, standing.Weight));
        }

        Seq<CalloutMark> Contact(double at, BedPressure pressure, Option<JointThrust> exact, double weight) {
            ColorBinding ink = ThrustDrawing.Ink(pressure);
            double clamped = double.IsFinite(at) ? double.Clamp(at, 0d, 1d) : 0.5d;
            Point2d edge = face(bed.Intrados + bed.Span * clamped);
            double clearance = exact.Map(joint => joint.EdgeClearance * arch.Length).IfNone(() => double.Min(at, 1d - at) * thickness);
            Readout words = ThrustSolutions.Contact(exact.Map(static joint => joint.Normal).IfNone(1d), clearance, 2d * at - 1d);
            Point2d resultant = double.IsFinite(at) ? face(bed.Intrados + bed.Span * at) : edge;
            bool showDeparture = pressure is BedPressure.Departure && resultant.IsValid && resultant.DistanceTo(Point2d.Origin) < 0.78d * radius
                && resultant.DistanceTo(edge) >= 2d;
            Point2d hit = showDeparture ? resultant : edge;
            Seq<CalloutMark> marker = pressure switch {
                BedPressure.Departure => [new CalloutMark.Path([hit + new Vector2d(-3d, -3d), hit + new Vector2d(3d, 3d)], ink, 1.9d),
                    new CalloutMark.Path([hit + new Vector2d(-3d, 3d), hit + new Vector2d(3d, -3d)], ink, 1.9d)],
                BedPressure.Central => [new CalloutMark.Dot(hit, 4.35d, s_paper), new CalloutMark.Dot(hit, 2.95d, ink)],
                BedPressure.Eccentric or BedPressure.Edge => [new CalloutMark.Dot(hit, 4.35d, s_paper), new CalloutMark.Dot(hit, 3.4d, ink), new CalloutMark.Dot(hit, 1.9d, s_paper)],
            };
            static Readout Force(double share) => Readout.Of(share, Scale.Percent.Notation);
            return (showDeparture ? [new CalloutMark.Path([edge, hit], ink, 1.15d) { Dash = DashPattern.Of(2d, 2d) }, .. marker] : marker)
                .Add(new CalloutMark.Label(new Point2d(0d, -margin), words, ink, 11d))
                + exact.Map<CalloutMark>(joint => Lettered(new Point2d(0d, margin),
                    Readout.Of($"Normal {Force(joint.Normal / weight)}   Shear {Force(joint.Shear / weight)}"), 10.5d)).ToSeq();
        }
    }

    private static Option<(double At, BedPressure Pressure, Option<JointThrust> Exact)> Crossing(RingStability standing, Joint bed) {
        static Point3d Point(Complex point) => new(point.Real, point.Imaginary, 0d);
        Line bedLine = new(Point(bed.Intrados), Point(bed.Extrados));
        return standing.Traces.Bind(span => span.Points.Zip(span.Points.Tail)
            .Choose(pair => Intersection.LineLine(bedLine, new Line(Point(pair.First), Point(pair.Second)), out double at, out double station)
                && double.IsFinite(at) && station is >= -ArchProfile.Tolerance and <= 1d + ArchProfile.Tolerance
                    ? Some((At: at, span.Pressure, Exact: Option<JointThrust>.None)) : None))
            .Map(static row => Some(row)).DefaultIfEmpty(None).MinBy(static row => row.Map(static held => double.Abs(held.At - 0.5d)).IfNone(double.PositiveInfinity));
    }

    // --- [MOVEMENT]

    public Option<CalloutPlacement> Moved(Arch before, WidgetState<ArchState> widget)
        => Short >= 250d && (widget.Inspecting || !Viewport.GetWorldToScreenScale(State.Arch.Span.Frame.Origin, out double pixels) || Foreshortened(State.Arch, pixels))
            ? Sectioned(widget, before)
            : None;

    private Option<CalloutPlacement> Sectioned(WidgetState<ArchState> widget, Arch before) {
        bool turn = double.Abs(double.Ieee754Remainder(State.Heading - before.Span.Heading, double.Tau)) > RhinoMath.SqrtEpsilon;
        bool upright = widget.Active(ArchParameters.Tilt) || before.Span.Tilt != State.Arch.Span.Tilt
            || double.Abs(before.Span.Start.Z - State.Arch.Span.Start.Z) > RhinoMath.SqrtEpsilon;
        Vector3d across = State.Arch.Span.Turning.Map(static plane => plane.XAxis).IfNone(Vector3d.XAxis);
        Point2d Project(Point3d point) => upright ? new Point2d((point - Point3d.Origin) * across, point.Z) : new Point2d(point.X, point.Y);
        Seq<Point2d> Outline(Arch arch)
            => (upright
                ? Seq(arch.Span.Frame.Origin, arch.Top, arch.Top + arch.Inward * arch.Ring.Map(static ring => ring.Depth).IfNone(0d),
                    arch.Span.Frame.Origin + arch.Inward * arch.Ring.Map(static ring => ring.Depth).IfNone(0d))
                : arch.Footprint().Map(static plan => Seq(plan.Front.From, plan.Front.To, plan.Back.To, plan.Back.From))
                    .IfNone(() => Seq(arch.Span.Start, arch.Span.End))).Map(Project).Strict();
        (Seq<Point2d> previous, Seq<Point2d> live) = (Outline(before), Outline(State.Arch));
        int index = upright ? 1 : 0;
        Vector2d delta = live[index] - previous[index];
        (Readout shift, Readout basis) = (turn, upright) switch {
            (true, _) => (Readout.Of($"Chord  {Readout.Length(delta.Length)}"), Readout.Of($"From X  {Readout.Angle(Euclid.Modulus(State.Heading, double.Tau), places: 1)}")),
            (_, true) => (Readout.Of($"Crown  {Readout.Length(live[1].Y)}"), Readout.Of($"Reach  {Readout.Length(double.Abs(live[1].X - live[0].X))}")),
            _ => (Readout.Of($"X  {Readout.Length(delta.X)}"), Readout.Of($"Y  {Readout.Length(delta.Y)}")),
        };
        Point3d anchor = upright ? State.Arch.Top : State.Arch.Span.Start;
        return Fitted(widget, anchor, upright ? "Section" : "Plan", 2d * Radius / 2.85d, previous + live, (project, _) => {
            (Seq<Point2d> from, Seq<Point2d> to) = (previous.Map(project).Strict(), live.Map(project).Strict());
            return [
                new CalloutMark.Path(from.Add(from[0]), GuideDrawing.Faded(GuideDrawing.Ink, 0.7d), 1d) { Dash = DashPattern.Of(4d, 3d) },
                new CalloutMark.Path(to, GuideDrawing.Active, 1.25d) { Fill = GuideDrawing.Faded(GuideDrawing.Active, 0.16d) },
                new CalloutMark.Path([to[0], to[1]], GuideDrawing.Active, 1.9d),
                new CalloutMark.Path([from[index], to[index]], GuideDrawing.Ink, 1.1d),
                new CalloutMark.Dot(to[index], 2.6d, GuideDrawing.Active),
                Lettered(new Point2d(0d, 0.78d * Radius), shift),
                Lettered(new Point2d(0d, -0.78d * Radius), basis),
            ];
        });
    }
}
