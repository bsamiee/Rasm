using System.Globalization;
using System.Numerics;
using Arches.Masonry;
using Arches.Profiles;
using MathNet.Numerics;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rhino;
using Rhino.Display;
using Rhino.Geometry.Intersect;

namespace Arches.Widgets;

// --- [DRAWING] -------------------------------------------------------------------------

internal sealed record ArchDetail(ArchState State, RhinoViewport Viewport) {
    private static readonly ColorBinding s_paper = new ColorBinding.Inherit(new ThemeKey.Ground(), [new ColorModifier.Adjust(ColorChannel.Alpha, 0.16d)]);
    private static readonly ColorBinding s_ink = GuideDrawing.Ink;
    private static readonly ColorBinding s_accent = GuideDrawing.Mint;
    private static readonly (double Pitch, double Width, ColorBinding Ink) s_hatch = (8d, 0.72d, GuideDrawing.Mint.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0.42d)));

    private double Dpi => Viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d;
    private double Short => int.Min(Viewport.Size.Width, Viewport.Size.Height) / Dpi;
    private double Radius => double.Clamp(0.142d * Short, 68d, 114d);

    private static ColorBinding Faded(ColorBinding color, double alpha) => color.With(new ColorModifier.Adjust(ColorChannel.Alpha, alpha));

    private static DetailMark.Grid Grid(DocumentUnits units, double scale)
        => new(Graduation.Linear(units, 18d / scale).Step * scale, Faded(s_ink, 0.11d), 0.8d);

    private static DetailMark.Dimension Measured(Point2d from, Point2d to, double offset, Readout text) => new(from, to, offset, s_ink, s_accent) { Caption = Some((text, 11d)) };

    private static DetailMark.Dimension Noted(Point2d from, Point2d to, double offset, Readout text) => new(from, to, offset, s_ink, s_ink) { Caption = Some((text, 10.5d)), Width = 1d };

    private static DetailMark.Label Lettered(Point2d at, Readout text, double size = 11d) => new(at, text, s_ink, size);

    private Widget Drawn(WidgetState<ArchState> widget, Point3d source, double radius, Readout title, double scale, Seq<DetailMark> marks,
        Option<Primitive.Inset.Model> model = default)
        => widget.Theme.Map(theme => new Detail(source, radius, title, marks) {
            Scale = Some((Graduation.Linear(widget.Units, double.Min(19d, radius / 4d) / scale), scale)),
            Avoid = State.Beside.Add(State.Arch).Bind(static arch => arch.Stood).Bind(static bay => bay.Contour),
            KeepClear = widget.PointerIn(Viewport.Id).ToSeq(),
            Sites = Seq(60d, 101d, 142d).Bind(gap => toSeq(Range(0, 16)).Map(index => new Vector2d(double.CosPi(index / 8d), double.SinPi(index / 8d)) * (radius + gap))),
            Paper = s_paper,
            Model = model,
        }.In(Viewport, theme).ThrowIfFail()).IfNone(Widget.Empty);

    private static bool Active(WidgetState<ArchState> widget, Property<ArchState> property) => widget.Held ? widget.Holds(property) : widget.Hovered.Exists(key => key.Within(property.Key));

    private bool Foreshortened(double pixels) {
        double span = State.Span * pixels / Dpi;
        return span < 130d
            || Viewport.WorldToClient(State.Arch.Span.Start).DistanceTo(Viewport.WorldToClient(State.Arch.Span.End)) / Dpi < double.Min(68d, 0.24d * span)
            || double.Abs(State.Arch.Facing.ZAxis * Viewport.CameraDirection) < 0.24d;
    }

    // --- [INSPECTION]

    public static Widget Inspect(WidgetState<ArchState> widget) {
        Option<RhinoView> active = Optional(widget.Document.Views.ActiveView);
        Option<RhinoView> pointed = widget.PointerViewport.Bind(id => active.Filter(view => view.ActiveViewportID == id)
            || toSeq(widget.Document.Views.GetViewList(ViewTypeFilter.All)).Find(view => view.ActiveViewportID == id));
        return (pointed | active)
            .Map(view => new ArchDetail(widget.Value, view.ActiveViewport).In(widget)).IfNone(Widget.Empty);
    }

    private Widget In(WidgetState<ArchState> widget)
        => Short >= 250d && Viewport.GetWorldToScreenScale(State.Arch.Span.Frame.Origin, out double pixels) ? Chosen(widget, pixels) : Widget.Empty;

    private Widget Chosen(WidgetState<ArchState> widget, double pixels) {
        bool front = Foreshortened(pixels);
        bool left = Active(widget, ArchParts.Left.Value);
        bool depth = Active(widget, ArchGuides.Depth);
        Point2d Cursor() => widget.PointerIn(Viewport.Id).IfNone(() => Viewport.WorldToClient(State.Arch.Top));
        bool StartsAt(Point2d cursor) => cursor.DistanceTo(Viewport.WorldToClient(State.Arch.Span.Start)) < cursor.DistanceTo(Viewport.WorldToClient(State.Arch.Span.End));
        bool stone = Seq<Property<ArchState>>(ArchGuides.KeyProjection, ArchGuides.KeyWidth, ArchGuides.Count, ArchGuides.Joint, ArchGuides.Ring, ArchGuides.Foot)
            .Exists(property => Active(widget, property));
        return (Plan: left || depth || Active(widget, ArchParts.Right.Value), Full: widget.Inspecting || front) switch {
            (true, _) when widget.Held || widget.Inspecting => Plan(widget, left || (depth && StartsAt(Cursor())) ? -1d : 1d),
            (true, _) => Widget.Empty,
            (_, true) when Active(widget, ArchGuides.Tilt) => Moved(State.Placed, widget),
            _ when stone && !front => State.Arch.Section.Map(section => Magnified(widget, section, Cursor())).IfNone(Widget.Empty),
            (_, true) => Elevation(widget, Active(widget, ArchGuides.Span) ? StartsAt(Cursor()) ? State.Arch.Span.Start : State.Arch.Span.End : State.Arch.Top,
                Active(widget, ArchGuides.Bays) || Active(widget, ArchGuides.Pier) ? State.Bays : 1,
                stone ? State.Arch.Section.Map(section => Selected(widget, section, Cursor())) : None),
            _ => Widget.Empty,
        };
    }

    // --- [ORTHOGRAPHIC]

    private Widget Plan(WidgetState<ArchState> widget, double side) {
        ArchRing stone = State.Stone;
        (double depth, double width) = (stone.Depth, stone.Foot);
        double offset = side * depth * double.Tan(side < 0d ? stone.LeftJamb : stone.RightJamb);
        double backWidth = width * State.Arch.Widened(depth);
        double low = double.Min(0d, side * offset);
        double high = double.Max(width, side * offset + backWidth);
        double scale = 2d * (Radius / double.Sqrt(2d) - 20d) / double.Max(double.Abs(depth), 1.08d * (high - low));
        Point2d inside = new(-scale * side * (low + high) / 2d, -depth * scale / 2d);
        Point2d outside = inside + new Vector2d(side * width * scale, 0d);
        Point2d square = inside + new Vector2d(0d, depth * scale);
        Point2d rear = square + new Vector2d(offset * scale, 0d);
        Point2d far = rear + new Vector2d(side * backWidth * scale, 0d);
        double turn = side * (side < 0d ? stone.LeftJamb : stone.RightJamb);
        Seq<DetailMark> back = square.DistanceTo(rear) <= 1d
            ? [Lettered(rear + (far - rear) / 2d + new Vector2d(0d, 12d), Readout.Of($"Back  {Readout.Length(State.Span + stone.Splay(depth))}"), 10.5d)]
            : [
                Measured(square, rear, double.CopySign(10d, offset), Readout.Length(double.Abs(offset))),
                new DetailMark.Path(toSeq(Generate.LinearSpacedMap(21, 0d, turn, angle => inside + new Vector2d(double.Sin(angle), double.Cos(angle)) * (0.34d * depth * scale))),
                    s_accent, 1.45d),
                new DetailMark.Dot(rear, 2.7d, s_accent),
            ];
        return Drawn(widget, State.Arch.Deep(depth) * State.Arch.Span.At((side + 1d) / 2d), Radius, "Plan", scale, [
            Grid(widget.Units, scale),
            new DetailMark.Path([inside, outside, far, rear], s_accent, 1.4d) { Fill = Faded(s_accent, 0.18d) },
            new DetailMark.Path([inside, square], s_ink, 1d) { Dash = (4d, 3d) },
            Measured(inside, square, side * (13d + double.Max(0d, -side * offset * scale)), Readout.Length(depth)),
            Noted(inside, outside, -side * 10d, Readout.Length(width)),
            .. back,
        ]);
    }

    private Widget Elevation(WidgetState<ArchState> widget, Point3d source, int bays, Option<int> selected) {
        double height = State.Arch.Shape.Profile.Rise * State.Span + State.Arch.Stilt;
        double extension = (bays - 1) * (State.Span + State.Pier);
        double half = State.Span / 2d;
        double scale = 2d * Radius / (1.48d * double.Max(State.Span + extension + 2d * State.Arch.Ring.Map(static ring => ring.Foot).IfNone(0d), height + 2d * State.Ring));
        Point2d At(double x, double y) => new((x - extension / 2d) * scale, (y - height / 2d) * scale);
        Seq<DetailMark> bayMarks = State.Arch.Stood.Take(bays).Map((bay, index) => {
            Point2d Front(Complex point) => At(point.Real * State.Span + index * (State.Span + State.Pier), point.Imaginary * State.Span + bay.Stilt);
            return bay.Section.ToSeq().Bind(section => ArchGeometry.Faces(bay, section).Map(DetailMark (face, at) => index is 0 && selected == Some(at)
                    ? new DetailMark.Path(face.Map(Front), s_accent, 1.5d) { Fill = Faded(s_accent, 0.18d) }
                    : new DetailMark.Path(face.Map(Front), s_ink, 0.9d) { Fill = Faded(s_ink, 0.07d) }))
                .Add(new DetailMark.Path(bay.Shape.Profile.Line.Sampled().Map(Front), s_accent, 1.6d));
        }).Flatten();
        Seq<DetailMark> heights = bays > 1
            ? [Measured(At(half, height + State.Ring), At(half + State.Pier, height + State.Ring), 7d, Readout.Of($"Pier  {Readout.Length(State.Pier)}"))]
            : [
                .. State.Arch.Stilt > 0d ? Seq<DetailMark>(new DetailMark.Path([At(-half, State.Arch.Stilt), At(half, State.Arch.Stilt)], s_ink, 0.85d) { Dash = (4d, 3d) }) : [],
                .. selected.Map(index => Lettered(At(-0.19d * State.Span, (State.Arch.Stilt + height) / 2d), string.Create(CultureInfo.CurrentCulture, $"№ {index + 1}"))).ToSeq(),
                Measured(At(0d, State.Arch.Stilt), At(0d, height), 0d, Readout.Length(State.Arch.Shape.Profile.Rise * State.Span)),
                Measured(At(0d, 0d), At(0d, State.Arch.Stilt), 0d, Readout.Length(State.Arch.Stilt)),
                new DetailMark.Dot(At(0d, height), 2.7d, s_accent),
            ];
        return Drawn(widget, source, Radius, "Elevation", scale, [
            Grid(widget.Units, scale), .. bayMarks, Measured(At(-half, 0d), At(half + extension, 0d), -10d, Readout.Length(State.Span + extension)), .. heights,
        ]);
    }

    // --- [STONEWORK]

    private int Selected(WidgetState<ArchState> widget, RingSection section, Point2d cursor) {
        int last = section.Ring.Count - 1;
        double Distance(double t) => Viewport.WorldToClient(State.Arch.At(section.Across(t).Middle)).DistanceTo(cursor);
        Option<int> Reached(Func<Key, bool> matches)
            => widget.Hovered.Filter(matches)
                .Bind(static key => key is Key.Path { Segments: [.., Key.Ordinal { Index: <= int.MaxValue and var index }] } ? Some((int)index) : None)
                .Filter(index => index <= last);
        Option<int> face = Reached(static key => key.Within(ArchGuides.Ring.Key) || key.Within(ArchGuides.Foot.Key));
        Option<int> bed = Reached(static key => key.Within(ArchGuides.Count.Key)).Filter(static index => index > 0);
        bool resized = widget.Holds(ArchGuides.Count) && State.Placed.Ring.Exists(ring => ring.Count != section.Ring.Count);
        return (Key: Active(widget, ArchGuides.KeyProjection) || Active(widget, ArchGuides.KeyWidth), Foot: Active(widget, ArchGuides.Foot),
            Joint: Active(widget, ArchGuides.Joint) && last > 0) switch {
                (true, _, _) => last / 2,
                (_, true, _) => face.IfNone(() => cursor.DistanceTo(Viewport.WorldToClient(State.Arch.Span.Start)) < cursor.DistanceTo(Viewport.WorldToClient(State.Arch.Span.End)) ? 0 : last),
                (_, _, true) => bed.IfNone(() => Range(1, last).MinBy(index => Distance(section.Beds[index]))),
                _ => (face | bed.Filter(_ => !resized)).IfNone(() => Range(0, last + 1).MinBy(index => Distance((section.Beds[index] + section.Beds[index + 1]) / 2d))),
            };
    }

    private Widget Magnified(WidgetState<ArchState> widget, RingSection section, Point2d cursor) {
        bool key = Active(widget, ArchGuides.KeyProjection);
        bool wide = Active(widget, ArchGuides.KeyWidth);
        bool joint = Active(widget, ArchGuides.Joint);
        bool foot = Active(widget, ArchGuides.Foot);
        bool ring = widget.Inspecting && Active(widget, ArchGuides.Ring);
        bool block = ring || wide || Active(widget, ArchGuides.Count);
        Point2d Project(Complex point) => Viewport.WorldToClient(State.Arch.At(point));
        int k = Selected(widget, section, cursor);
        (Seq<Complex> inner, Seq<Complex> outer) = section.StoneOutline(k);
        Complex tip = outer.MaxBy(static point => point.Imaginary);
        (Complex first, Complex second) = (key, joint && k > 0, block, foot) switch {
            (true, _, _, _) => new Joint(section.Outer(1d), tip),
            (_, true, _, _) => new Joint(section.StoneEnds(k - 1).End.Intrados, inner[0]),
            (_, _, true, _) => new Joint(inner[0], inner[^1]),
            (_, _, _, true) => k is 0 ? section.Sections[0] : section.Sections[^1],
            _ => section.Across((section.Stones[k].From + section.Stones[k].To) / 2d),
        };
        double gap = Project(first).DistanceTo(Project(second)) / Dpi;
        if (!widget.Held && !widget.Inspecting && gap is not (< 26d and >= 0.25d))
            return Widget.Empty;

        double radius = double.Clamp(0.128d * Short, 65d, 104d);
        Seq<Complex> subject = block ? inner + outer.Rev()
            : joint && k > 0 && gap < 0.25d ? [first, second, section.StoneEnds(k - 1).End.Extrados, outer[0]]
            : [first, second];
        Complex middle = (first + second) / 2d;
        Complex center = block ? Load.Region(subject, 1d).Map(static load => load.At).IfFail(middle) : middle;
        return DetailProjection.Fit(Viewport, State.Arch.At(center), subject.Map(State.Arch.At), radius * (block ? 0.78d : 0.59d),
            new Interval(block ? 1d : 1.25d, joint ? 36d : 12d), State.Arch.At(inner[0])).Map(projection => {
                Point2d Face(Complex point) => projection.Project(State.Arch.At(point));
                Option<Primitive.Inset.Model> model = State.Owner != Guid.Empty && State.Arch == State.Placed
                    ? Some(projection.Model(radius) with { Objects = [State.Owner] })
                    : None;
                Seq<DetailMark> stones = toSeq(Range(0, section.Ring.Count)).Map(index =>
                    (DetailMark)new DetailMark.Path(section.Face(index).Map(Face), Faded(s_ink, 0.59d), 0.9d) { Fill = Faded(s_ink, model.IsSome ? 0.07d : 0.34d) });
                Seq<DetailMark> marks = (key, joint && k > 0, block) switch {
                    (true, _, _) => Keyed(widget.Units, section, k, Face, first, tip, radius),
                    (_, true, _) => Opened(section, k, Face, first, second, radius),
                    (_, _, true) => Blocked(section, k, Face, wide ? None : Some(ring)),
                    _ => Bearing(Face, first, second, foot ? "Foot" : "Ring"),
                };
                return Drawn(widget, State.Arch.At(second), radius, string.Create(CultureInfo.CurrentCulture, $"× {projection.Zoom:0.#}"),
                    projection.PointsPerUnit, stones + marks, model);
            }).IfNone(Widget.Empty);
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
            new DetailMark.Path(top + flush.Rev(), s_accent, 0d) { Fill = Faded(s_accent, 0.11d), Hatch = s_hatch },
            new DetailMark.Path(flush, s_ink, 1.15d) { Dash = (5d, 3d) },
            new DetailMark.Path(top, s_accent, 1.75d),
        ];
        if (!(delta.Length > 2d && added > 0d))
            return drawn.Add(Lettered(Point2d.Origin, "Flush with ring"));

        double step = Graduation.Linear(units, 9d * added / delta.Length).Step;
        Vector2d normal = new Vector2d(delta.Y, -delta.X) / delta.Length;
        double projection = State.Stone.KeyProjection;
        bool pointed = double.Abs(projection - added) * State.Metres >= 0.0005d;
        static Seq<DetailMark> Metric(double x, Readout label, double value) => [Lettered(new Point2d(x, 7d), label, 10.5d), Lettered(new Point2d(x, -7d), Readout.Length(value))];
        return drawn.Add(new DetailMark.Dimension(a, b, 0d, s_ink, s_accent))
            + toSeq(Range(1, (int)double.Floor(added / step))).Map(index => a + delta * (index * step / added))
                .Map((at, index) => (DetailMark)new DetailMark.Path([at, at + normal * ((index + 1) % 5 is 0 ? 6d : 3d)], s_ink, 0.95d))
            + Metric(-0.47d * radius, pointed ? "Projection" : "At tip", pointed ? projection : added)
            + Metric(0.47d * radius, pointed ? "At tip" : "Height", pointed ? added : height);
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
            new DetailMark.Path([a, b, next, previous], s_accent, 0d) { Fill = Faded(s_accent, 0.18d), Hatch = s_hatch },
            new DetailMark.Path([a, previous], s_accent, 1.6d),
            new DetailMark.Path([b, next], s_accent, 1.6d),
        ];
        Readout insideWidth = Readout.Of($"Inside  {Readout.Length(inside * State.Span)}");
        Readout outsideWidth = Readout.Of($"Outside  {Readout.Length(outside * State.Span)}");
        Seq<DetailMark> dimensions = (double.Max(inside, outside), along.Length) switch {
            ( <= ArchProfile.Tolerance, _) => [new DetailMark.Path([Point2d.Origin, middle], s_accent, 1.45d), Lettered(new Point2d(0d, -20d), "Closed joint")],
            (_, < 1d) => [
                Lettered(new Point2d(0d, 10d), insideWidth),
                Lettered(new Point2d(0d, -10d), outsideWidth),
            ],
            _ => [
                new DetailMark.Path([Point2d.Origin, middle], Faded(s_ink, 0.75d), 1d) { Dash = (4d, 3d) },
                Measured(a, b, -side * 12d, insideWidth),
                new DetailMark.Label(Point2d.Origin + normal * (0.58d * side * radius), outsideWidth, s_ink, 11d) {
                    Angle = double.Atan2(along.Y, along.X),
                },
            ],
        };
        return drawn + dimensions;
    }

    private Seq<DetailMark> Blocked(RingSection section, int k, Func<Complex, Point2d> face, Option<bool> ring) {
        double middle = (section.Beds[k] + section.Beds[k + 1]) / 2d;
        (Seq<Complex> inner, Seq<Complex> outer) = section.StoneOutline(k);
        (Seq<Point2d> within, Seq<Point2d> without) = (inner.Map(face).Strict(), outer.Map(face).Strict());
        Complex tip = outer.MaxBy(static point => point.Imaginary);
        return [
            new DetailMark.Path(within + without.Rev(), s_accent, 0d) { Fill = Faded(s_accent, 0.09d) },
            new DetailMark.Path([within[0], without[0]], s_accent, 1.55d),
            new DetailMark.Path([within[^1], without[^1]], s_accent, 1.55d),
            new DetailMark.Path(within, Faded(s_ink, 0.8d), 1d),
            new DetailMark.Path(without, Faded(s_ink, 0.8d), 1d),
            Noted(without[0], without[^1], 5d, Readout.Of($"Outside  {Readout.Length(Complex.Abs(outer[^1] - outer[0]) * State.Span)}")),
            Measured(within[0], within[^1], -5d, Readout.Of($"Inside  {Readout.Length(Complex.Abs(inner[^1] - inner[0]) * State.Span)}")),
            .. ring.Match(
                Some: thick => Seq(
                    Lettered(new Point2d(0d, 7d), string.Create(CultureInfo.CurrentCulture, $"Stone {k + 1}")),
                    Lettered(new Point2d(0d, -7d), thick
                        ? Readout.Of($"Ring  {Readout.Length(Complex.Abs(section.Outer(middle) - section.Inner(middle)) * State.Span)}")
                        : Readout.Of($"Joint  {Readout.Length(State.Stone.Joint)}"), 10.5d)),
                None: () => Seq(Lettered(Point2d.Origin, Readout.Of($"Height  {Readout.Length((tip.Imaginary - State.Arch.Shape.Profile.Rise) * State.Span)}")))),
        ];
    }

    private Seq<DetailMark> Bearing(Func<Complex, Point2d> face, Complex first, Complex second, string label) {
        (Point2d a, Point2d b) = (face(first), face(second));
        Vector2d d = b - a;
        Line axis = new(State.Arch.At(first), State.Arch.At(second));
        double tolerance = Viewport.ParentView?.Document.ModelAbsoluteTolerance ?? RhinoMath.ZeroTolerance;
        Point2d Project(Point3d at) => face(new Complex((at - State.Arch.Facing.Origin) * State.Arch.Facing.XAxis, (at - State.Arch.Facing.Origin) * State.Arch.Facing.YAxis) / State.Span);
        Seq<DetailMark> Traced(Standing standing) {
            Seq<(Seq<Point2d> Path, ColorBinding Paint, Seq<double> Hits)> segments = GuideDrawing.TracedThrust(standing, State.Arch).Map(segment => {
                using Curve line = segment.Line;
                using CurveIntersections? hits = Intersection.CurveLine(line, axis, tolerance, tolerance);
                return (toSeq(Generate.LinearSpacedMap(8 * line.SpanCount + 1, line.Domain.T0, line.Domain.T1, t => Project(line.PointAt(t)))),
                    (ColorBinding)segment.Paint, hits is null ? Seq<double>() : toSeq(hits.Select(hit => axis.ClosestParameter(hit.PointA))).Strict());
            }).Strict();
            Seq<DetailMark> lines = segments.Bind(segment => Seq<DetailMark>(
                new DetailMark.Path(segment.Path, Faded(s_paper, 0.86d), 4.1d), new DetailMark.Path(segment.Path, segment.Paint, 2.05d)));
            return Seq<DetailMark>(new DetailMark.Path(standing.Band.Map(face), s_accent, 0.95d) { Fill = Faded(s_accent, 0.2d), Dash = (3d, 2d), Hatch = s_hatch })
                + lines
                + toSeq(segments.Bind(static segment => segment.Hits).OrderBy(static at => double.Abs(at - 0.5d))).Head.ToSeq().Bind(at => {
                    Point2d hit = face(first + (second - first) * at);
                    double clearance = double.Min(at, 1d - at) * Complex.Abs(first - second) * State.Span;
                    string where = clearance < 0d ? "outside" : at < 0.5d ? "to inside" : "to outside";
                    return Seq<DetailMark>(
                        new DetailMark.Dot(hit, 4d, s_ink),
                        new DetailMark.Dot(hit, 3.4d, GuideDrawing.Strained(double.Abs(2d * at - 1d)).Paint),
                        new DetailMark.Label(a + d / 2d + new Vector2d(d.Y, -d.X) * (30d / d.Length), Readout.Of($"{Readout.Length(double.Abs(clearance))} {where}"), s_ink, 11d) {
                            Angle = double.Atan2(d.Y, d.X),
                        });
                });
        }

        return a.DistanceTo(b) < 1d
            ? []
            : Standing.Of(State.Arch).ToSeq().Bind(Traced)
                .Add(Measured(a, b, 14d, Readout.Of($"{label}  {Readout.Length(Complex.Abs(first - second) * State.Span)}")));
    }

    // --- [MOVEMENT]

    public Widget Moved(Arch before, WidgetState<ArchState> widget)
        => Short >= 250d && (widget.Inspecting || !Viewport.GetWorldToScreenScale(State.Arch.Span.Frame.Origin, out double pixels) || Foreshortened(pixels))
            ? Sectioned(widget, before)
            : Widget.Empty;

    private Widget Sectioned(WidgetState<ArchState> widget, Arch before) {
        bool turn = double.Abs(double.Ieee754Remainder(State.Heading - before.Span.Heading, double.Tau)) > RhinoMath.SqrtEpsilon;
        bool upright = before.Span.Tilt != State.Arch.Span.Tilt || double.Abs(before.Span.Start.Z - State.Arch.Span.Start.Z) > RhinoMath.SqrtEpsilon;
        Vector3d across = State.Arch.Span.Turning.Map(static plane => plane.XAxis).IfNone(Vector3d.XAxis);
        Point2d Project(Point3d point) => upright ? new Point2d((point - Point3d.Origin) * across, point.Z) : new Point2d(point.X, point.Y);
        Seq<Point2d> Outline(Arch arch)
            => (upright
                ? Seq(arch.Span.Frame.Origin, arch.Top, arch.Top + arch.Inward * arch.Ring.Map(static ring => ring.Depth).IfNone(0d),
                    arch.Span.Frame.Origin + arch.Inward * arch.Ring.Map(static ring => ring.Depth).IfNone(0d))
                : SettingOut.Footprint(arch).Map(static plan => Seq(plan.Front.From, plan.Front.To, plan.Back.To, plan.Back.From))
                    .IfNone(() => Seq(arch.Span.Start, arch.Span.End))).Map(Project).Strict();
        (Seq<Point2d> previous, Seq<Point2d> live) = (Outline(before), Outline(State.Arch));
        Seq<Point2d> points = previous + live;
        Point2d center = new((points.Min(static p => p.X) + points.Max(static p => p.X)) / 2d, (points.Min(static p => p.Y) + points.Max(static p => p.Y)) / 2d);
        double extent = points.Max(point => point.DistanceTo(center));
        if (!(extent > RhinoMath.ZeroTolerance))
            return Widget.Empty;

        double scale = 2d * Radius / (2.85d * extent);
        Point2d Place(Point2d point) => Point2d.Origin + (point - center) * scale;
        (Seq<Point2d> from, Seq<Point2d> to) = (previous.Map(Place).Strict(), live.Map(Place).Strict());
        int index = upright ? 1 : 0;
        Vector2d delta = live[index] - previous[index];
        (Readout shift, Readout basis) = (turn, upright) switch {
            (true, _) => (Readout.Of($"Chord  {Readout.Length(delta.Length)}"), Readout.Of($"From X  {Readout.Angle(Euclid.Modulus(State.Heading, double.Tau), places: 1)}")),
            (_, true) => (Readout.Of($"Crown  {Readout.Length(live[1].Y)}"), Readout.Of($"Reach  {Readout.Length(double.Abs(live[1].X - live[0].X))}")),
            _ => (Readout.Of($"X  {Readout.Length(delta.X)}"), Readout.Of($"Y  {Readout.Length(delta.Y)}")),
        };
        return Drawn(widget, upright ? State.Arch.Top : State.Arch.Span.Start, Radius, upright ? "Section" : "Plan", scale, [
            Grid(widget.Units, scale),
            new DetailMark.Path(from.Add(from[0]), Faded(s_ink, 0.7d), 1d) { Dash = (4d, 3d) },
            new DetailMark.Path(to, s_accent, 1.25d) { Fill = Faded(s_accent, 0.16d) },
            new DetailMark.Path([to[0], to[1]], s_accent, 1.9d),
            new DetailMark.Path([from[index], to[index]], s_ink, 1.1d),
            new DetailMark.Dot(to[index], 2.6d, s_accent),
            Lettered(new Point2d(0d, 0.78d * Radius), shift),
            Lettered(new Point2d(0d, -0.78d * Radius), basis),
        ]);
    }
}
