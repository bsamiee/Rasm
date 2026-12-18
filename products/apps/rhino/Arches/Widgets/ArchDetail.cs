using System.Globalization;
using System.Numerics;
using Arches.Masonry;
using Arches.Profiles;
using MathNet.Numerics;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;

namespace Arches.Widgets;

// --- [DRAWING] -------------------------------------------------------------------------

internal sealed record ArchDetail(ArchState State, RhinoViewport Viewport, Seq<SKRect> Reserved) {
    private static readonly ColorBinding s_paper = GuideDrawing.Ground.With(new ColorModifier.Mix(GuideDrawing.Ink, 0.065d));
    private static readonly ColorBinding s_ink = GuideDrawing.Ink;
    private static readonly ColorBinding s_active = GuideDrawing.Active;
    private static readonly (double Pitch, double Width, ColorBinding Ink) s_hatch = (8d, 0.72d, Faded(s_active, 0.42d));

    private double Dpi => Viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d;
    private double Short => int.Min(Viewport.Size.Width, Viewport.Size.Height) / Dpi;
    private double Radius => double.Clamp(0.16d * Short, 49d, 114d);

    private static ColorBinding Faded(ColorBinding color, double alpha) => color.With(new ColorModifier.Adjust(ColorChannel.Alpha, alpha));

    private static DetailMark.Grid Grid(DocumentUnits units, double scale, Point2d origin)
        => new(Graduation.Linear(units, 18d / scale).Step * scale, Faded(s_ink, 0.11d), 0.8d) { Origin = origin };

    private static DetailMark.Dimension Measured(Point2d from, Point2d to, double offset, Readout text, bool active = true)
        => new(from, to, offset, s_ink, active ? s_active : s_ink) {
            Caption = Some((text, 11d)), CaptionInk = active ? Some(s_active) : None,
        };

    private static DetailMark.Dimension Noted(Point2d from, Point2d to, double offset, Readout text) => new(from, to, offset, s_ink, s_ink) { Caption = Some((text, 10.5d)), Width = 1d };

    private static DetailMark.Label Lettered(Point2d at, Readout text, double size = 11d) => new(at, text, s_ink, size);

    private Widget Drawn(WidgetState<ArchState> widget, Point3d source, double radius, Readout title, double scale, Seq<DetailMark> marks,
        Option<Primitive.Inset.Model> model = default) {
        using DimensionStyle dimensions = widget.Document.DimStyles.Current;
        return new Detail(source, radius, title, marks) {
            Slot = new Key.Named(Viewport.Id.ToString("D")).Under(new Key.Named(State.Owner.ToString("D"))),
            Scale = Some(new DetailScale(scale)),
            Dimensions = DetailDimensionStyle.From(dimensions),
            Siting = new DetailSiting {
                Reserved = Reserved,
                Outlines = State.Beside.Add(State.Arch).Bind(static arch => arch.Stood).Map(static bay => bay.Contour),
                KeepClear = widget.PointerIn(Viewport.Id).ToSeq(),
                Toward = Some(new Vector2d(0d, 1d)),
            },
            CaptionPlacement = DetailCaption.Above,
            Leader = new WidgetStyle { Stroke = Some<WidgetPaint>(Faded(s_ink, 0.55d)), Width = Some<Scalar>(0.85d), Dash = (2d, 3d), HaloWidth = 0d },
            Paper = Faded(s_paper, model.IsSome ? 0.20d : 0.94d),
            Model = model,
        }.In(widget, Viewport).IfFail(Widget.Empty);
    }

    private static bool Active(WidgetState<ArchState> widget, Property<ArchState> property) => widget.Held ? widget.Holds(property) : widget.Hovered.Exists(key => key.Within(property.Key));

    private bool Foreshortened(double pixels) {
        double span = State.Span * pixels / Dpi;
        return span < 130d
            || Viewport.WorldToClient(State.Arch.Span.Start).DistanceTo(Viewport.WorldToClient(State.Arch.Span.End)) / Dpi < double.Min(68d, 0.24d * span)
            || double.Abs(State.Arch.Facing.ZAxis * Viewport.CameraDirection) < 0.24d;
    }

    // --- [INSPECTION]

    internal static T InViewport<T>(WidgetState<ArchState> widget, Func<RhinoViewport, T> draw, T absent, Option<Guid> fixedViewport = default) where T : notnull {
        Option<Guid> pointed = fixedViewport || widget.PointerViewport;
        using RhinoViewport? activePort = widget.Document.Views.ActiveView?.ActiveViewport;
        Option<RhinoViewport> active = Optional(activePort);
        return pointed.Match(
            Some: id => active.Filter(viewport => viewport.Id == id)
                .Match(draw, () => Viewports.With(widget.Document, new ViewportTarget.Id(id), row => IO.lift(() => draw(row.Viewport))).RunSafe().IfFail(absent)),
            None: () => active.Map(draw).IfNone(absent));
    }

    public static Widget Inspect(WidgetState<ArchState> widget, Seq<SKRect> reserved = default, Option<(int Bay, Standing Solution)> solved = default)
        => InViewport(widget, viewport => new ArchDetail(widget.Value, viewport, reserved).In(widget, solved), Widget.Empty);

    private Widget In(WidgetState<ArchState> widget, Option<(int Bay, Standing Solution)> solved)
        => Short >= 188d && Viewport.GetWorldToScreenScale(State.Arch.Span.Frame.Origin, out double pixels) ? Chosen(widget, pixels, solved) : Widget.Empty;

    private Widget Chosen(WidgetState<ArchState> widget, double pixels, Option<(int Bay, Standing Solution)> solved) {
        bool foreshortened = Foreshortened(pixels);
        bool left = Active(widget, ArchParts.Left.Value);
        bool depth = Active(widget, ArchGuides.Depth);
        Point2d Cursor() => widget.PointerIn(Viewport.Id).IfNone(() => Viewport.WorldToClient(State.Arch.Top));
        bool StartsAt(Point2d cursor) => cursor.DistanceTo(Viewport.WorldToClient(State.Arch.Span.Start)) < cursor.DistanceTo(Viewport.WorldToClient(State.Arch.Span.End));
        bool row = Active(widget, ArchGuides.Bays) || Active(widget, ArchGuides.Pier);
        bool sectioned = Active(widget, ArchGuides.Ring) || Active(widget, ArchGuides.Foot);
        bool stone = (widget.Inspecting || widget.Held || ArchParts.HoveredStone(widget.Hovered).IsNone)
            && Seq<Property<ArchState>>(ArchGuides.KeyProjection, ArchGuides.KeyWidth, ArchGuides.Count, ArchGuides.Joint, ArchGuides.Ring, ArchGuides.Foot)
                .Exists(property => Active(widget, property));
        Option<(int Bay, int Bed)> plotBed = widget.Inspecting ? ThrustDrawing.SelectedBed(widget.Hovered, State.Owner)
            | (State.Thrust && !widget.Held ? ArchParts.HoveredBed(widget).Map(static bed => (0, bed)) : None) : None;
        return (Plan: left || depth || Active(widget, ArchParts.Right.Value), Full: widget.Inspecting || foreshortened) switch {
            (true, _) when widget.Held || widget.Inspecting => Plan(widget, left || (depth && StartsAt(Cursor())) ? -1d : 1d, depth, Cursor()),
            (true, _) => Widget.Empty,
            _ when plotBed.IsSome => (from picked in plotBed
                                      from bay in State.Arch.Stood.At(picked.Bay)
                                      from section in bay.Section
                                      from standing in solved.Filter(result => result.Bay == picked.Bay).Map(static result => result.Solution)
                                          | Standing.Known(bay).Bind(static result => result.ToOption())
                                      from bed in standing.AtBed(picked.Bed)
                                      select ForceDetail(widget, bay, section, picked.Bay, standing, bed)).IfNone(Widget.Empty),
            (_, true) when Active(widget, ArchGuides.Tilt) => Moved(State.Placed, widget),
            _ when row && (widget.Held || widget.Inspecting || foreshortened) && State.Arch.Row.Rail.IsSome => RowPlan(widget, Cursor()),
            _ when stone && (!foreshortened || sectioned) => State.Arch.Section.Map(section => Magnified(widget, section, Cursor(), foreshortened)).IfNone(Widget.Empty)
                + (sectioned ? Standing.Prepare(State.Arch) : Widget.Empty),
            (_, true) => Elevation(widget, Active(widget, ArchGuides.Span) ? StartsAt(Cursor()) ? State.Arch.Span.Start : State.Arch.Span.End : State.Arch.Top,
                widget.Inspecting || row ? State.Bays : 1,
                stone ? State.Arch.Section.Map(section => Selected(widget, section, Cursor())) : None),
            _ => Widget.Empty,
        };
    }

    // --- [ORTHOGRAPHIC]

    private Widget Plan(WidgetState<ArchState> widget, double side, bool depthActive, Point2d cursor) {
        double end = (side + 1d) / 2d;
        Arch bay = State.Arch.Stood.MinBy(candidate => cursor.DistanceTo(Viewport.WorldToClient(candidate.Span.At(end)))) ?? State.Arch;
        return (from ring in bay.Ring
                from section in bay.Section
                from plan in SettingOut.Footprint(bay)
                select Draw(ring, section, plan.Front, plan.Back)).IfNone(Widget.Empty);

        Widget Draw(ArchRing ring, RingSection section, Line frontEdge, Line backEdge) {
            Point3d pivot = frontEdge.PointAt(end);
            Vector3d along = bay.Facing.XAxis;
            Vector3d inward = bay.Inward;
            Point2d Project(Point3d at) => new((at - pivot) * along, (at - pivot) * inward);
            double foot = side * (-section.Haunch.Real - 0.5d) * bay.Length;
            Point3d outside = pivot + along * foot;
            Point3d back = backEdge.PointAt(end);
            double depth = ring.Depth;
            Point3d corner = back + along * (foot * bay.Widened(depth));
            Point2d front = Project(outside);
            Point2d rear = Project(back);
            Point2d far = Project(corner);
            Point2d square = Project(pivot + inward * depth);
            double offset = rear.X - square.X;
            double normal = double.CopySign(double.Pi / 2d, depth);
            double turn = -side * (side < 0d ? ring.LeftJamb : ring.RightJamb);
            return DetailProjection.Fit([Point2d.Origin, front, rear, far, square], Radius - 22d).Map(fit => {
                double scale = fit.Scale;
                (Point2d a, Point2d b, Point2d rightAngle) = (fit.Project(Point2d.Origin), fit.Project(front), fit.Project(square));
                (Point2d c, Point2d d) = (fit.Project(rear), fit.Project(far));
                ColorBinding turnInk = depthActive ? s_ink : s_active;
                Seq<DetailMark> splay = rightAngle.DistanceTo(c) <= 1d
                    ? [Lettered(c + (d - c) / 2d + new Vector2d(0d, 12d), Readout.Of($"Back opening  {Readout.Length(backEdge.Length)}"), 10.5d)]
                    : [
                        Measured(rightAngle, c, double.CopySign(10d, offset), Readout.Length(double.Abs(offset)), !depthActive),
                        new DetailMark.Angular(a, normal, turn, double.Min(Radius / 2d, 0.55d * double.Abs(depth) * scale), turnInk) {
                            Caption = Some((Readout.Angle(side < 0d ? ring.LeftJamb : ring.RightJamb), 10.5d)),
                            Width = 1.45d,
                        },
                        new DetailMark.Dot(c, 2.7d, turnInk),
                    ];
                return Drawn(widget, back, Radius, "Jamb plan", scale, [
                    Grid(widget.Units, scale, a),
                    new DetailMark.Path([a, b, d, c], s_ink, 1.15d) { Closed = true, Fill = Faded(s_ink, 0.08d) },
                    new DetailMark.Path([a, rightAngle], s_ink, 1d) { Dash = (4d, 3d) },
                    new DetailMark.Path(depthActive ? [a, rightAngle] : [a, c], s_active, 1.55d),
                    Measured(a, rightAngle, double.CopySign(1d, depth) * side * (13d + double.Max(0d, -side * offset * scale)), Readout.Length(depth), depthActive),
                    Noted(a, b, -side * 10d, Readout.Length(double.Abs(foot))),
                    .. splay,
                ]);
            }).IfNone(Widget.Empty);
        }
    }

    private Widget RowPlan(WidgetState<ArchState> widget, Point2d cursor) {
        Arch arch = State.Arch;
        Point2d Project(Point3d point) => new((point - arch.Span.Frame.Origin) * arch.Span.Frame.XAxis, (point - arch.Span.Frame.Origin) * arch.Inward);
        Seq<(Line Front, Line Back)> plans = arch.Stood.Map(bay => {
            Line span = new(bay.Span.Start, bay.Span.End);
            return SettingOut.Footprint(bay).Map(plan => {
                double outward = bay.Section.Map(section => double.Max(0d, -section.Haunch.Real - 0.5d) * bay.Length).IfNone(0d);
                Vector3d along = bay.Facing.XAxis * outward;
                Vector3d rear = along * bay.Widened(bay.Ring.Map(static ring => ring.Depth).IfNone(0d));
                return (Front: new Line(plan.Front.From - along, plan.Front.To + along), Back: new Line(plan.Back.From - rear, plan.Back.To + rear));
            }).IfNone((Front: span, Back: span));
        }).Strict();
        Seq<Point2d> corners = plans.Bind(plan => Seq(plan.Front.From, plan.Front.To, plan.Back.From, plan.Back.To).Map(Project));
        return DetailProjection.Fit(corners, Radius - 23d).Map(fit => {
            Point2d At(Point3d point) => fit.Project(Project(point));
            var nearest = plans.Map((plan, index) => (Distance: cursor.DistanceTo(Viewport.WorldToClient(plan.Front.PointAt(0.5d))), Index: index))
                .MinBy(static candidate => candidate.Distance);
            int selected = nearest.Index;
            bool pier = Active(widget, ArchGuides.Pier);
            Seq<DetailMark> shells = plans.Map(DetailMark (plan, index) => {
                bool active = index == selected;
                ColorBinding ink = active && !pier ? s_active : s_ink;
                return plan.Front == plan.Back
                    ? new DetailMark.Path([At(plan.Front.From), At(plan.Front.To)], ink, active ? 1.8d : 1.15d)
                    : new DetailMark.Path([At(plan.Front.From), At(plan.Front.To), At(plan.Back.To), At(plan.Back.From)], ink,
                        active ? 1.4d : 0.85d) { Closed = true, Fill = Faded(ink, active ? 0.15d : 0.06d) };
            });
            int pair = int.Min(selected, plans.Count - 2);
            Seq<DetailMark> gap = pair >= 0 ? Measure(plans[pair].Front.To, plans[pair + 1].Front.From) : [];
            return Drawn(widget, plans[selected].Front.PointAt(0.5d), Radius, "Row plan", fit.Scale,
                [Grid(widget.Units, fit.Scale, At(arch.Span.Frame.Origin)), .. shells, .. gap]);

            Seq<DetailMark> Measure(Point3d from, Point3d to)
                => [Measured(At(from), At(to), -12d, Readout.Of($"Front gap  {Readout.Length(from.DistanceTo(to))}"), pier)];
        }).IfNone(Widget.Empty);
    }

    private Widget Elevation(WidgetState<ArchState> widget, Point3d source, int count, Option<int> selected) {
        Arch arch = State.Arch;
        bool rising = Active(widget, ArchGuides.Rise);
        bool stilting = Active(widget, ArchGuides.Stilt);
        bool spanning = Active(widget, ArchGuides.Span);
        Seq<Arch> bays = arch.Stood.Take(count);
        Transform elevation = Transform.PlaneToPlane(new Rhino.Geometry.Plane(arch.Span.Frame.Origin, arch.Span.Frame.XAxis, arch.Up), Rhino.Geometry.Plane.WorldXY);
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
        return DetailProjection.Fit(extent, Radius - 20d).Map(fit => {
            Point2d At(Point3d point) => fit.Project(Project(point));
            Seq<DetailMark> backEdges = backs.Map<DetailMark>(outline =>
                new DetailMark.Path(outline.Map(fit.Project), Faded(s_ink, 0.6d), 0.8d) { Dash = (3d, 3d) });
            Seq<DetailMark> faces = bays.Map((bay, index) => {
                Point2d Front(Complex point) => At(bay.At(point));
                return bay.Section.ToSeq().Bind(section => ArchGeometry.Faces(bay, section).Map(DetailMark (face, at) => index is 0 && selected == Some(at)
                        ? new DetailMark.Path(face.Map(Front), s_active, 1.5d) { Fill = Faded(s_active, 0.18d) }
                        : new DetailMark.Path(face.Map(Front), s_ink, 0.9d) { Fill = Faded(s_ink, 0.07d) }))
                    .Add(new DetailMark.Path(bay.Shape.Profile.Line.Sampled().Map(Front), rising && index is 0 ? s_active : s_ink, 1.35d));
            }).Flatten();
            Arch first = bays[0];
            bool row = bays.Count > 1;
            (Point3d from, Point3d to) = (first.Span.Start, row && arch.Row.Rail.IsNone ? bays[^1].Span.End : first.Span.End);
            Point3d springing = first.Span.Frame.Origin + first.Up * first.Stilt;
            double rise = springing.DistanceTo(first.Top);
            Seq<DetailMark> measures = row
                ? [Measured(At(first.Span.End), At(bays[1].Span.Start), 12d, Readout.Of($"Pier  {Readout.Length(first.Span.End.DistanceTo(bays[1].Span.Start))}"),
                    Active(widget, ArchGuides.Pier))]
                : [
                    .. first.Stilt > 0d ? Seq<DetailMark>(new DetailMark.Path([
                        At(from + first.Up * first.Stilt), At(to + first.Up * first.Stilt),
                    ], stilting ? s_active : s_ink, 0.85d) { Dash = (4d, 3d) }) : [],
                    .. selected.Map(index => Lettered(At(first.Facing.PointAt(-0.19d * first.Length, rise / 2d)),
                        string.Create(CultureInfo.CurrentCulture, $"Stone {index + 1}"))).ToSeq(),
                    Measured(At(springing), At(first.Top), 0d, Readout.Length(rise), rising),
                    Measured(At(first.Span.Frame.Origin), At(springing), 0d, Readout.Length(first.Stilt), stilting),
                    new DetailMark.Dot(At(first.Top), 2.7d, rising ? s_active : s_ink),
                ];
            return Drawn(widget, source, Radius, "Elevation", fit.Scale, [
                Grid(widget.Units, fit.Scale, At(arch.Span.Frame.Origin)), .. backEdges, .. faces,
                Measured(At(from), At(to), -10d, Readout.Length(from.DistanceTo(to)), spanning), .. measures,
            ]);
        }).IfNone(Widget.Empty);
    }

    // --- [STONEWORK]

    private int Selected(WidgetState<ArchState> widget, RingSection section, Point2d cursor) {
        int count = section.Ring.Count;
        double Distance(double station) => Viewport.WorldToClient(State.Arch.At(section.Across(station).Middle)).DistanceTo(cursor);
        Option<int> face = ArchParts.HoveredStone(widget.Hovered).Filter(index => index < count);
        Option<int> bed = ArchParts.HoveredBed(widget).Filter(index => index <= count);
        bool joint = Active(widget, ArchGuides.Joint) && count > 1;
        return (joint, Active(widget, ArchGuides.KeyProjection) || Active(widget, ArchGuides.KeyWidth), Active(widget, ArchGuides.Foot)) switch {
            (true, _, _) => bed.Filter(index => index > 0 && index < count).IfNone(() => Range(1, count - 1).MinBy(index => Distance(section.Beds[index]))),
            (_, true, _) => section.Middle.IfNone(count / 2),
            (_, _, true) => face.IfNone(() => bed.Map(index => index == 0 ? 0 : count - 1).IfNone(() => Distance(0d) <= Distance(2d) ? 0 : count - 1)),
            _ => (face | bed.Map(index => index <= count / 2 ? int.Max(0, index - 1) : int.Min(index, count - 1)))
                .IfNone(() => Range(0, count).MinBy(index => Distance((section.Beds[index] + section.Beds[index + 1]) / 2d))),
        };
    }

    private Widget Magnified(WidgetState<ArchState> widget, RingSection section, Point2d cursor, bool orthographic) {
        bool key = Active(widget, ArchGuides.KeyProjection);
        bool wide = Active(widget, ArchGuides.KeyWidth);
        bool joint = Active(widget, ArchGuides.Joint);
        bool foot = Active(widget, ArchGuides.Foot);
        bool ring = widget.Inspecting && ArchParts.HoveredStone(widget.Hovered).IsSome;
        bool block = ring || wide || Active(widget, ArchGuides.Count);
        Point2d Project(Complex point) => Viewport.WorldToClient(State.Arch.At(point));
        int k = Selected(widget, section, cursor);
        (Seq<Complex> inner, Seq<Complex> outer) = section.StoneOutline(k);
        Complex tip = outer.MaxBy(static point => point.Imaginary);
        (Complex first, Complex second) = (key, joint && k > 0, block, foot) switch {
            (true, _, _, _) => new Joint(section.Outer(1d), tip),
            (_, true, _, _) => new Joint(section.StoneEnds(k - 1).End.Intrados, inner[0]),
            (_, _, true, _) => new Joint(inner[0], inner[^1]),
            (_, _, _, true) => section.Across(k is 0 ? section.Beds[0] : section.Beds[^1]),
            _ => section.Across(NearestStation(section, Project, cursor)),
        };
        double gap = Project(first).DistanceTo(Project(second)) / Dpi;
        if (!widget.Held && !widget.Inspecting && !orthographic && gap is not (< 26d and >= 0.25d))
            return Widget.Empty;

        double radius = double.Min(Radius, 104d);
        bool whole = block || key && Complex.Abs(first - second) <= ArchProfile.Tolerance;
        Seq<Complex> subject = whole && !joint ? inner + outer.Rev()
            : joint && k > 0 ? [first, second, section.StoneEnds(k - 1).End.Extrados, outer[0]]
            : [first, second];
        Complex middle = subject.Fold(Complex.Zero, static (total, at) => total + at) / subject.Count;
        Complex center = whole ? Load.Region(subject, 1d).Map(static load => load.At).IfFail(middle) : middle;
        double reach = radius * (whole ? 0.76d : 0.55d);
        Point3d focus = State.Arch.At(center);
        Seq<Point3d> fit = State.Arch.At(subject);
        return (orthographic ? DetailProjection.Fit(State.Arch.Facing, focus, fit, reach)
            : DetailProjection.Fit(Viewport, focus, fit, reach, new Interval(whole ? 1d : 1.25d, joint ? 36d : 12d), State.Arch.At(inner[0]))).Map(projection => {
                Point2d Face(Complex point) => projection.Project(State.Arch.At(point));
                Option<Primitive.Inset.Model> model = State.Owner != Guid.Empty && State.Arch == State.Placed
                    ? Some(projection.Model(radius) with { Objects = [State.Owner] })
                    : None;
                Option<ColorBinding> fill = model.IsNone ? Some(Faded(s_ink, 0.34d)) : None;
                ColorBinding contextInk = Faded(s_ink, model.IsSome ? 0.32d : 0.59d);
                Seq<DetailMark> context = ArchGeometry.Faces(State.Arch, section).Map(face => face.Map(Face).Strict())
                    .Filter(points => points.Min(static point => point.X) <= radius && points.Max(static point => point.X) >= -radius
                        && points.Min(static point => point.Y) <= radius && points.Max(static point => point.Y) >= -radius)
                    .Map<DetailMark>(points => new DetailMark.Path(points, contextInk, 0.9d) { Closed = true, Fill = fill });
                Seq<DetailMark> marks = (key, joint && k > 0, block) switch {
                    (true, _, _) => Keyed(widget.Units, section, k, Face, first, tip, radius),
                    (_, true, _) => Opened(section, k, Face, first, second, radius),
                    (_, _, true) => Blocked(section, k, Face, wide ? None : Some(ring)),
                    _ => Bearing(State.Arch, Face, new Joint(first, second), foot ? "Foot" : "Ring", radius),
                };
                Readout title = (key, joint, block, foot) switch {
                    (true, _, _, _) => "Keystone projection",
                    (_, true, _, _) => "Joint width",
                    (_, _, true, _) => string.Create(CultureInfo.CurrentCulture, $"Stone {k + 1}"),
                    (_, _, _, true) => "Springing section",
                    _ => "Ring section",
                };
                return Drawn(widget, State.Arch.At(second), radius, title, projection.PointsPerUnit, context + marks, model);
            }).IfNone(Widget.Empty);
    }

    private static double NearestStation(RingSection section, Func<Complex, Point2d> project, Point2d cursor) {
        Seq<(double Station, Point2d At)> lip = section.Stations.Zip(section.Sections, (station, joint) => (station, project(joint.Extrados))).Strict();
        return lip.Zip(lip.Tail, (start, end) => {
            Vector2d edge = end.At - start.At;
            double squared = edge.SquareLength;
            double share = squared > 0d ? double.Clamp(((cursor - start.At) * edge) / squared, 0d, 1d) : 0d;
            return (Station: double.Lerp(start.Station, end.Station, share), Distance: cursor.DistanceTo(start.At + share * edge));
        }).MinBy(static sample => sample.Distance).Station;
    }

    private Seq<DetailMark> Keyed(DocumentUnits units, RingSection section, int k, Func<Complex, Point2d> face, Complex first, Complex tip, double radius) {
        (double from, double to) = section.Stones[k];
        Seq<Point2d> top = section.StoneOutline(k).Outer.Map(face).Strict();
        (Point2d a, Point2d b) = (face(first), face(tip));
        double added = (tip.Imaginary - first.Imaginary) * State.Span;
        double height = (tip.Imaginary - State.Arch.Shape.Profile.Rise) * State.Span;
        Seq<Point2d> flush = section.Extrados(from, to).Map(face);
        Vector2d delta = b - a;
        Seq<DetailMark> drawn = [
            new DetailMark.Path(top + flush.Rev(), s_active, 0d) { Closed = true, Fill = Faded(s_active, 0.11d), Hatch = s_hatch },
            new DetailMark.Path(flush, s_ink, 1.15d) { Dash = (5d, 3d) },
            new DetailMark.Path(top, s_active, 1.75d),
        ];
        double projection = State.Stone.KeyProjection;
        bool pointed = double.Abs(projection - added) >= Quantities.As(units.Resolution.Length, units.Length) / 2d;
        static Seq<DetailMark> Caption(double x, Readout label, double value) => [Lettered(new Point2d(x, 7d), label, 10.5d), Lettered(new Point2d(x, -7d), Readout.Length(value))];
        return delta.Length > 2d && added > 0d
            ? drawn + Seq<DetailMark>(
                new DetailMark.Dimension(a, b, 0d, s_ink, s_active),
                new DetailMark.Graduated(a, b, Graduation.Linear(units, 9d * added / delta.Length), added,
                    static index => (index % 5 is 0 ? -6d : -3d, 0.95d, s_ink)))
                + Caption(-0.47d * radius, pointed ? "Projection" : "At tip", pointed ? projection : added)
                + Caption(0.47d * radius, pointed ? "At tip" : "Height", pointed ? added : height)
            : drawn.Add(Lettered(Point2d.Origin, "Flush with ring"));
    }

    private Seq<DetailMark> Opened(RingSection section, int k, Func<Complex, Point2d> face, Complex first, Complex second, double radius) {
        (Complex prior, Complex following) = (section.StoneEnds(k - 1).End.Extrados, section.StoneOutline(k).Outer[0]);
        (Point2d previous, Point2d next, Point2d a, Point2d b) = (face(prior), face(following), face(first), face(second));
        (double inside, double outside) = (Complex.Abs(first - second), Complex.Abs(prior - following));
        Point2d middle = previous + (next - previous) / 2d;
        Vector2d along = b - a;
        Vector2d normal = along.IsTiny() ? Vector2d.Zero : new Vector2d(-along.Y, along.X) / along.Length;
        double side = double.CopySign(1d, normal * (middle - Point2d.Origin));
        Seq<DetailMark> drawn = [
            new DetailMark.Path([a, b, next, previous], s_active, 0d) { Closed = true, Fill = Faded(s_active, 0.18d), Hatch = s_hatch },
            new DetailMark.Path([a, previous], s_active, 1.6d),
            new DetailMark.Path([b, next], s_active, 1.6d),
        ];
        Readout insideWidth = Readout.Of($"Inside  {Readout.Length(inside * State.Span)}");
        Readout outsideWidth = Readout.Of($"Outside  {Readout.Length(outside * State.Span)}");
        Seq<DetailMark> dimensions = (double.Max(inside, outside), along.Length) switch {
            ( <= ArchProfile.Tolerance, _) => [new DetailMark.Path([Point2d.Origin, middle], s_active, 1.45d), Lettered(new Point2d(0d, -20d), "Closed joint")],
            (_, < 1d) => [
                Lettered(new Point2d(0d, 10d), insideWidth),
                Lettered(new Point2d(0d, -10d), outsideWidth),
            ],
            _ => [
                new DetailMark.Path([Point2d.Origin, middle], Faded(s_ink, 0.75d), 1d) { Dash = (4d, 3d) },
                Measured(a, b, -side * 12d, insideWidth),
                .. previous.DistanceTo(next) >= 1d
                    ? Seq<DetailMark>(Noted(previous, next, side * 12d, outsideWidth))
                    : Seq<DetailMark>(Lettered(Point2d.Origin + normal * (0.58d * side * radius), outsideWidth) with {
                        Angle = double.Atan2(along.Y, along.X),
                    }),
            ],
        };
        return drawn + dimensions;
    }

    private Seq<DetailMark> Blocked(RingSection section, int k, Func<Complex, Point2d> face, Option<bool> ring) {
        double middle = (section.Beds[k] + section.Beds[k + 1]) / 2d;
        (Seq<Complex> inner, Seq<Complex> outer) = section.StoneOutline(k);
        (Seq<Point2d> within, Seq<Point2d> without) = (inner.Map(face).Strict(), outer.Map(face).Strict());
        Complex tip = outer.MaxBy(static point => point.Imaginary);
        (double inside, double outside) = section.EdgeLengths(k);
        return [
            new DetailMark.Path(within + without.Rev(), s_active, 0d) { Closed = true, Fill = Faded(s_active, 0.09d) },
            new DetailMark.Path([within[0], without[0]], s_active, 1.55d),
            new DetailMark.Path([within[^1], without[^1]], s_active, 1.55d),
            new DetailMark.Path(within, Faded(s_ink, 0.8d), 1d),
            new DetailMark.Path(without, Faded(s_ink, 0.8d), 1d),
            .. EdgeDimension(without, 7d, Readout.Of($"Extrados  {Readout.Length(outside * State.Span)}"), s_ink),
            .. EdgeDimension(within, -7d, Readout.Of($"Intrados  {Readout.Length(inside * State.Span)}"), s_active),
            .. ring.Match(
                Some: thick => Seq(
                    Lettered(new Point2d(0d, 7d), string.Create(CultureInfo.CurrentCulture, $"Stone {k + 1}")),
                    Lettered(new Point2d(0d, -7d), thick
                        ? Readout.Of($"Ring  {Readout.Length(Complex.Abs(section.Outer(middle) - section.Inner(middle)) * State.Span)}")
                        : Readout.Of($"Joint  {Readout.Length(State.Stone.Joint)}"), 10.5d)),
                None: () => Seq(Lettered(Point2d.Origin, Readout.Of($"Height  {Readout.Length((tip.Imaginary - State.Arch.Shape.Profile.Rise) * State.Span)}")))),
        ];
    }

    private static Seq<DetailMark> EdgeDimension(Seq<Point2d> edge, double offset, Readout caption, ColorBinding ink) {
        Seq<Point2d> points = toSeq(edge.Distinct()).Strict();
        if (points.Count < 2)
            return [];

        Vector2d Normal(int index) {
            Vector2d tangent = points[int.Min(points.Count - 1, index + 1)] - points[int.Max(0, index - 1)];
            return tangent.Length > 0d ? new Vector2d(-tangent.Y, tangent.X) / tangent.Length : Vector2d.Zero;
        }

        Seq<Point2d> dimension = points.Map((point, index) => point + offset * Normal(index)).Strict();
        int center = points.Count / 2;
        ColorBinding witness = Faded(ink, 0.65d);
        return [
            new DetailMark.Path(dimension, ink, 1.2d),
            new DetailMark.Path([points[0], dimension[0] + double.CopySign(3d, offset) * Normal(0)], witness, 0.85d),
            new DetailMark.Path([points[^1], dimension[^1] + double.CopySign(3d, offset) * Normal(points.Count - 1)], witness, 0.85d),
            new DetailMark.Label(dimension[center] + double.CopySign(11d, offset) * Normal(center), caption, ink, 10.5d),
        ];
    }

    private static Seq<DetailMark> Bearing(Arch arch, Func<Complex, Point2d> face, Joint bed, string label, double radius,
        Option<(Standing Solution, Standing.Bed Bed)> selected = default) {
        (Point2d a, Point2d b) = (face(bed.Intrados), face(bed.Extrados));
        double thickness = Complex.Abs(bed.Span) * arch.Length;
        double margin = 0.58d * radius;
        if (a.DistanceTo(b) < 1d)
            return [];

        DetailMark.Dimension depth = Measured(a, b, 14d, Readout.Of($"{label}  {Readout.Length(thickness)}"), active: selected.IsNone) with { CaptionAngle = 0d };
        Option<Fin<Standing>> solution = selected.Map(static held => Fin.Succ(held.Solution)) | Standing.Known(arch);
        return solution.Map(result => result.Match(
            Succ: Traced,
            Fail: error => Seq<DetailMark>(new DetailMark.Label(new Point2d(0d, -margin), Standing.Unavailable(arch, error), ThrustDrawing.Ink(BedPressure.Departure), 10.5d))))
            .IfNone(() => Seq<DetailMark>(Lettered(new Point2d(0d, -margin), "Calculating thrust", 10.5d)))
            .Add(depth);

        Seq<DetailMark> Traced(Standing standing) {
            ColorBinding compression = ThrustDrawing.Ink(BedPressure.Central);
            (Seq<Complex> inside, Seq<Complex> outside) = standing.Band;
            Seq<DetailMark> traces = standing.Traces.Bind(segment => {
                Seq<Point2d> path = segment.Points.Map(face).Strict();
                Option<(double On, double Off)> dash = segment.Pressure is BedPressure.Departure ? Some((4d, 3d)) : None;
                return Seq<DetailMark>(new DetailMark.Path(path, s_paper, 3.9d) { Dash = dash },
                    new DetailMark.Path(path, ThrustDrawing.Ink(segment.Pressure), 2.25d) { Dash = dash });
            });
            Option<(double At, BedPressure Pressure, Option<JointThrust> Exact)> crossing = selected.Match(
                Some: held => Some(((1d + held.Bed.Governing.Eccentricity) / 2d, held.Bed.Pressure, Some(held.Bed.Governing))),
                None: () => Crossing(standing, bed));
            return Seq<DetailMark>(new DetailMark.Path((inside + outside.Rev()).Map(face), compression, 0.8d) {
                Closed = true, Fill = Faded(compression, 0.16d), Dash = (2d, 3d), Hatch = (7d, 0.55d, Faded(compression, 0.42d)),
            }) + traces + crossing.ToSeq().Bind(row => Contact(row.At, row.Pressure, row.Exact, standing.Weight));
        }

        Seq<DetailMark> Contact(double at, BedPressure pressure, Option<JointThrust> exact, double weight) {
            ColorBinding ink = ThrustDrawing.Ink(pressure);
            double clamped = double.IsFinite(at) ? double.Clamp(at, 0d, 1d) : 0.5d;
            Point2d edge = face(bed.Intrados + bed.Span * clamped);
            double clearance = exact.Map(joint => joint.EdgeClearance * arch.Length).IfNone(() => double.Min(at, 1d - at) * thickness);
            Readout words = ThrustDrawing.ContactReadout(exact.Map(static joint => joint.Normal).IfNone(1d), clearance, 2d * at - 1d);
            Point2d resultant = double.IsFinite(at) ? face(bed.Intrados + bed.Span * at) : edge;
            bool showDeparture = pressure is BedPressure.Departure && resultant.IsValid && resultant.DistanceTo(Point2d.Origin) < 0.78d * radius
                && resultant.DistanceTo(edge) >= 2d;
            Point2d hit = showDeparture ? resultant : edge;
            Seq<DetailMark> marker = pressure switch {
                BedPressure.Departure => [new DetailMark.Path([hit + new Vector2d(-3d, -3d), hit + new Vector2d(3d, 3d)], ink, 1.9d),
                    new DetailMark.Path([hit + new Vector2d(-3d, 3d), hit + new Vector2d(3d, -3d)], ink, 1.9d)],
                BedPressure.Central => [new DetailMark.Dot(hit, 4.35d, s_paper), new DetailMark.Dot(hit, 2.95d, ink)],
                _ => [new DetailMark.Dot(hit, 4.35d, s_paper), new DetailMark.Dot(hit, 3.4d, ink), new DetailMark.Dot(hit, 1.9d, s_paper)],
            };
            Point2d note = new(0d, -margin);
            return (showDeparture ? marker.Cons(new DetailMark.Path([edge, hit], ink, 1.15d) { Dash = (2d, 2d) }) : marker)
                .Add(new DetailMark.Label(note, words, ink, 11d))
                + exact.Map(joint => (DetailMark)Lettered(new Point2d(0d, margin), Readout.Of($"Normal {Readout.Of(joint.Normal / weight, Scale.Percent.Notation)}   Shear {Readout.Of(joint.Shear / weight, Scale.Percent.Notation)}"), 10.5d)).ToSeq();
        }
    }

    private static Option<(double At, BedPressure Pressure, Option<JointThrust> Exact)> Crossing(Standing standing, Joint bed) {
        double length = Complex.Abs(bed.Span);
        Option<double> Crossed(Complex start, Complex end) {
            Complex ray = end - start;
            double cross = (Complex.Conjugate(bed.Span) * ray).Imaginary;
            if (double.Abs(cross) <= ArchProfile.Tolerance * length * Complex.Abs(ray))
                return None;

            Complex from = start - bed.Intrados;
            double along = -(Complex.Conjugate(bed.Span) * from).Imaginary / cross;
            return along >= -ArchProfile.Tolerance && along <= 1d + ArchProfile.Tolerance
                ? Some((Complex.Conjugate(from) * ray).Imaginary / cross).Filter(double.IsFinite)
                : None;
        }

        return standing.Traces.Bind(span => span.Points.Zip(span.Points.Tail)
            .Choose(pair => Crossed(pair.First, pair.Second).Map(at => (At: at, span.Pressure, Exact: Option<JointThrust>.None))))
            .Fold(Option<(double At, BedPressure Pressure, Option<JointThrust> Exact)>.None, static (best, next) =>
                best.Exists(held => double.Abs(held.At - 0.5d) <= double.Abs(next.At - 0.5d)) ? best : Some(next));
    }

    private Widget ForceDetail(WidgetState<ArchState> widget, Arch bay, RingSection section, int bayIndex, Standing standing, Standing.Bed selected) {
        Joint joint = selected.Governing.Joint;
        int index = selected.Ordinal;
        Point3d anchor = bay.At(joint.Middle);
        return DetailProjection.Fit(bay.Facing, anchor, [bay.At(joint.Intrados), bay.At(joint.Extrados)], 0.47d * Radius).Map(fit => {
            Point2d Face(Complex point) => fit.Project(bay.At(point));
            Seq<DetailMark> context = Seq(index - 1, index).Choose(stone => stone >= 0 && stone < section.Ring.Count ? Some(section.Face(stone)) : None)
                .Map<DetailMark>(face => new DetailMark.Path(face.Map(Face), Faded(s_ink, 0.67d), 0.9d) { Closed = true, Fill = Faded(s_ink, 0.08d) });
            string name = selected.Name(CultureInfo.CurrentCulture);
            Readout title = State.Bays > 1 ? string.Create(CultureInfo.CurrentCulture, $"Bay {bayIndex + 1} · {name}") : name;
            return Drawn(widget, anchor, Radius, title, fit.PointsPerUnit, [
                Grid(widget.Units, fit.PointsPerUnit, Face(Complex.Zero)), .. context, .. Bearing(bay, Face, joint, "Bed", Radius, Some((standing, selected))),
            ]);
        }).IfNone(Widget.Empty);
    }

    // --- [MOVEMENT]

    public Widget Moved(Arch before, WidgetState<ArchState> widget)
        => Short >= 250d && (widget.Inspecting || !Viewport.GetWorldToScreenScale(State.Arch.Span.Frame.Origin, out double pixels) || Foreshortened(pixels))
            ? Sectioned(widget, before)
            : Widget.Empty;

    private Widget Sectioned(WidgetState<ArchState> widget, Arch before) {
        bool turn = double.Abs(double.Ieee754Remainder(State.Heading - before.Span.Heading, double.Tau)) > RhinoMath.SqrtEpsilon;
        bool upright = Active(widget, ArchGuides.Tilt) || before.Span.Tilt != State.Arch.Span.Tilt
            || double.Abs(before.Span.Start.Z - State.Arch.Span.Start.Z) > RhinoMath.SqrtEpsilon;
        Vector3d across = State.Arch.Span.Turning.Map(static plane => plane.XAxis).IfNone(Vector3d.XAxis);
        Point2d Project(Point3d point) => upright ? new Point2d((point - Point3d.Origin) * across, point.Z) : new Point2d(point.X, point.Y);
        Seq<Point2d> Outline(Arch arch)
            => (upright
                ? Seq(arch.Span.Frame.Origin, arch.Top, arch.Top + arch.Inward * arch.Ring.Map(static ring => ring.Depth).IfNone(0d),
                    arch.Span.Frame.Origin + arch.Inward * arch.Ring.Map(static ring => ring.Depth).IfNone(0d))
                : SettingOut.Footprint(arch).Map(static plan => Seq(plan.Front.From, plan.Front.To, plan.Back.To, plan.Back.From))
                    .IfNone(() => Seq(arch.Span.Start, arch.Span.End))).Map(Project).Strict();
        (Seq<Point2d> previous, Seq<Point2d> live) = (Outline(before), Outline(State.Arch));
        int index = upright ? 1 : 0;
        Vector2d delta = live[index] - previous[index];
        (Readout shift, Readout basis) = (turn, upright) switch {
            (true, _) => (Readout.Of($"Chord  {Readout.Length(delta.Length)}"), Readout.Of($"From X  {Readout.Angle(Euclid.Modulus(State.Heading, double.Tau), places: 1)}")),
            (_, true) => (Readout.Of($"Crown  {Readout.Length(live[1].Y)}"), Readout.Of($"Reach  {Readout.Length(double.Abs(live[1].X - live[0].X))}")),
            _ => (Readout.Of($"X  {Readout.Length(delta.X)}"), Readout.Of($"Y  {Readout.Length(delta.Y)}")),
        };
        return DetailProjection.Fit(previous + live, 2d * Radius / 2.85d).Map(fit => {
            (Seq<Point2d> from, Seq<Point2d> to) = (previous.Map(fit.Project).Strict(), live.Map(fit.Project).Strict());
            return Drawn(widget, upright ? State.Arch.Top : State.Arch.Span.Start, Radius, upright ? "Section" : "Plan", fit.Scale, [
                Grid(widget.Units, fit.Scale, fit.Project(Point2d.Origin)),
                new DetailMark.Path(from.Add(from[0]), Faded(s_ink, 0.7d), 1d) { Dash = (4d, 3d) },
                new DetailMark.Path(to, s_active, 1.25d) { Fill = Faded(s_active, 0.16d) },
                new DetailMark.Path([to[0], to[1]], s_active, 1.9d),
                new DetailMark.Path([from[index], to[index]], s_ink, 1.1d),
                new DetailMark.Dot(to[index], 2.6d, s_active),
                Lettered(new Point2d(0d, 0.78d * Radius), shift),
                Lettered(new Point2d(0d, -0.78d * Radius), basis),
            ]);
        }).IfNone(Widget.Empty);
    }
}
