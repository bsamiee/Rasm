using System.Drawing;
using System.Globalization;
using System.Numerics;
using Arches.Masonry;
using Arches.Profiles;
using MathNet.Numerics;
using Rasm.Geometry;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino.Display;
using Rhino.Geometry.Intersect;
using Rhino.Runtime;
using Rhino.UI;
using Wacton.Unicolour;

namespace Arches.Widgets;

// --- [DRAWING] -------------------------------------------------------------------------

internal sealed class ArchDetail(ArchState state, RhinoViewport viewport) {
    private readonly Arch _arch = state.Arch;
    private readonly double _dpi = viewport.ParentView.DisplayPipeline.DpiScale;
    private readonly Color _ink = HostUtils.RunningInDarkMode ? Color.FromArgb(241, 243, 246) : Color.FromArgb(25, 32, 41);
    private readonly Color _silver = HostUtils.RunningInDarkMode ? Color.FromArgb(140, 225, 211) : Color.FromArgb(0, 103, 97);
    private readonly Color _paper = HostUtils.RunningInDarkMode ? Color.FromArgb(31, 34, 38) : Color.FromArgb(240, 243, 245);

    private double Short => int.Min(viewport.Size.Width, viewport.Size.Height) / _dpi;
    private double Radius => double.Clamp(Short * 0.142d, 68d, 114d);

    private string Millimetres(double value)
        => string.Create(CultureInfo.CurrentCulture,
            $"{double.Round(1000d * value * state.Metres, double.Abs(value * state.Metres) < 0.05d ? 1 : 0, MidpointRounding.AwayFromZero):0.#} mm");

    private string Metres(double value) => string.Create(CultureInfo.CurrentCulture, $"{value * state.Metres:0.00#} m");

    private static double Step(double pixels, double scale)
        => Graduation.Number(9, Scale.Length.Notation).Find(tick => tick.Step * scale >= pixels).Map(static tick => tick.Step).IfNone(pixels / scale);

    private Widget Draw(Point3d source, double radius, string title, double scale, Action<Detail> draw) {
        double step = Step(double.Min(19d, radius / 4d), scale);
        Seq<Vector2d> sites = Seq(60d, 101d, 142d).Bind(gap => toSeq(Range(0, 16)).Map(i => {
            double angle = double.Tau * i / 16d;
            return new Vector2d(double.Cos(angle), double.Sin(angle)) * (radius + gap);
        }));
        return Detail.Draw(viewport, source, radius, Color.FromArgb(40, _paper), title,
            (step * scale, step * state.Metres >= 1d ? Metres(step) : Millimetres(step)), _arch.Contour, sites, draw).ThrowIfFail();
    }

    private static bool Active(WidgetState<ArchState> widget, Property<ArchState> property)
        => widget.Held ? widget.Holds(property) : widget.Hovered.Exists(key => key.Within(property.Key));

    private bool Foreshortened(double pixels) {
        double span = state.Span * pixels / _dpi;
        double width = viewport.WorldToClient(_arch.Span.Start).DistanceTo(viewport.WorldToClient(_arch.Span.End)) / _dpi;
        return span < 130d || width < double.Min(68d, span * 0.24d) || double.Abs(_arch.Facing.ZAxis * viewport.CameraDirection) < 0.24d;
    }

    public Widget Inspect(WidgetState<ArchState> widget) {
        if (Short < 250d || !viewport.GetWorldToScreenScale(_arch.Span.Frame.Origin, out double pixels))
            return Widget.Empty;

        bool front = Foreshortened(pixels);
        bool left = Active(widget, ArchParts.Left.Value);
        bool right = Active(widget, ArchParts.Right.Value);
        bool depth = Active(widget, ArchGuides.Depth);
        Point2d cursor = viewport.ParentView.ScreenToClient(MouseCursor.Location);
        bool start = cursor.DistanceTo(viewport.WorldToClient(_arch.Span.Start)) < cursor.DistanceTo(viewport.WorldToClient(_arch.Span.End));
        Point3d anchor = Active(widget, ArchGuides.Span) ? start ? _arch.Span.Start : _arch.Span.End : _arch.Top;
        bool full = widget.Inspecting || front;
        bool plan = left || right || depth;
        bool stone = Active(widget, ArchGuides.KeyProjection) || Active(widget, ArchGuides.KeyWidth) || Active(widget, ArchGuides.Count)
            || Active(widget, ArchGuides.Joint) || Active(widget, ArchGuides.Ring) || Active(widget, ArchGuides.Foot);
        return (plan, full) switch {
            (true, _) => widget.Held || widget.Inspecting ? Plan(left || (depth && start) ? -1d : 1d) : Widget.Empty,
            (_, true) when Active(widget, ArchGuides.Tilt) => Moved(state.Placed, widget),
            _ when stone && !front => _arch.Section.Map(section => Magnified(widget, section, cursor, pixels / _dpi)).IfNone(Widget.Empty),
            (_, true) => Elevation(anchor, Active(widget, ArchGuides.Bays) || Active(widget, ArchGuides.Pier) ? state.Bays : 1,
                stone ? _arch.Section.Map(section => Selected(widget, section, cursor)) : None),
            _ => Widget.Empty,
        };
    }

    // --- [ORTHOGRAPHIC]

    private void Grid(Detail pen, double scale) {
        double step = Step(18d, scale) * scale;
        int count = (int)double.Floor(pen.Radius / step);
        Color grid = Color.FromArgb(27, _ink);
        toSeq(Range(-count, 2 * count + 1)).Iter(index => {
            double at = step * index;
            pen.Path([new(at, -pen.Radius), new(at, pen.Radius)], grid, 0.8f);
            pen.Path([new(-pen.Radius, at), new(pen.Radius, at)], grid, 0.8f);
        });
    }

    private Widget Plan(double side) {
        ArchRing stone = state.Stone;
        double depth = stone.Depth;
        double width = stone.Foot;
        double angle = side < 0d ? stone.LeftJamb : stone.RightJamb;
        double offset = side * depth * double.Tan(angle);
        double scale = 2d * (Radius / double.Sqrt(2d) - 20d) / double.Max(depth, (double.Abs(offset) + width) * 1.08d);
        Point2d inside = new(-scale * (offset + side * width) / 2d, -depth * scale / 2d);
        Point2d outside = inside + new Vector2d(side * width * scale, 0d);
        Point2d square = inside + new Vector2d(0d, depth * scale);
        Point2d rear = square + new Vector2d(offset * scale, 0d);
        Point2d far = rear + new Vector2d(side * width * scale * _arch.Widened(depth), 0d);
        Point3d source = _arch.Deep(depth) * _arch.Span.At((side + 1d) / 2d);
        return Draw(source, Radius, "Plan", scale, pen => {
            Grid(pen, scale);
            pen.Path([inside, outside, far, rear], _silver, 1.4f, Color.FromArgb(46, _silver));
            pen.Path([inside, square], _ink, 1f, dash: (4f, 3f));
            pen.Dimension(inside, square, side * 13d + double.Max(0d, -side * offset * scale) * side, Millimetres(depth), _ink, _silver, 11f);
            pen.Dimension(inside, outside, -side * 10d, Millimetres(width), _ink, _ink, 10.5f);
            if (square.DistanceTo(rear) <= 1d) {
                pen.Label(rear + (far - rear) / 2d + new Vector2d(0d, 12d), $"Back  {Metres(state.Span + stone.Splay(depth))}", _ink, 10.5f);
                return;
            }

            pen.Dimension(square, rear, double.CopySign(10d, offset), Millimetres(double.Abs(offset)), _ink, _silver, 11f);
            pen.Path(toSeq(Generate.LinearSpacedMap(21, 0d, side * angle, turn => inside +
                new Vector2d(double.Sin(turn), double.Cos(turn)) * (depth * scale * 0.34d))), _silver, 1.45f);
            pen.Dot(rear, 2.7d, _silver);
        });
    }

    private Widget Elevation(Point3d source, int bays, Option<int> selected) {
        double height = _arch.Shape.Profile.Rise * state.Span + _arch.Stilt;
        double extension = (bays - 1) * (state.Span + state.Pier);
        double scale = 2d * Radius / (1.48d * double.Max(state.Span + extension + 2d * _arch.Ring.Map(static stone => stone.Foot).IfNone(0d), height + 2d * state.Ring));
        Point2d At(double x, double y) => new((x - extension / 2d) * scale, (y - height / 2d) * scale);
        Point2d foot = At(0d, _arch.Stilt);
        Point2d apex = At(0d, height);
        return Draw(source, Radius, "Elevation", scale, pen => {
            Grid(pen, scale);
            _arch.Stood.Take(bays).ToIterable().Iter((bay, index) => {
                Point2d Front(Complex p) => At(p.Real * state.Span + index * (state.Span + state.Pier), p.Imaginary * state.Span + bay.Stilt);
                void Face(Seq<Complex> outline, int i) {
                    bool lit = index is 0 && selected == Some(i);
                    pen.Path(outline.Map(Front), lit ? _silver : _ink, lit ? 1.5f : 0.9f, lit ? Color.FromArgb(46, _silver) : Color.FromArgb(18, _ink));
                }

                bay.Section.Iter(section => ArchGeometry.Faces(bay, section).ToIterable().Iter(Face));
                pen.Path(bay.Shape.Profile.Line.Sampled().Map(Front), _silver, 1.6f);
            });
            double half = state.Span / 2d;
            pen.Dimension(At(-half, 0d), At(half + extension, 0d), -10d, Metres(state.Span + extension), _ink, _silver, 11f);
            if (bays > 1) {
                double top = height + state.Ring;
                pen.Dimension(At(half, top), At(half + state.Pier, top), 7d, $"Pier  {Millimetres(state.Pier)}", _ink, _silver, 11f);
                return;
            }

            if (_arch.Stilt > 0d)
                pen.Path([At(-half, _arch.Stilt), At(half, _arch.Stilt)], _ink, 0.85f, dash: (4f, 3f));
            selected.Iter(i => pen.Label(At(-state.Span * 0.19d, (_arch.Stilt + height) / 2d),
                string.Create(CultureInfo.CurrentCulture, $"№ {i + 1}"), _ink, 11f));
            pen.Dimension(foot, apex, 0d, Metres(_arch.Shape.Profile.Rise * state.Span), _ink, _silver, 11f);
            pen.Dimension(At(0d, 0d), foot, 0d, Metres(_arch.Stilt), _ink, _silver, 10.5f);
            pen.Dot(apex, 2.7d, _silver);
        });
    }

    // --- [STONEWORK]

    private int Selected(WidgetState<ArchState> widget, RingSection section, Point2d cursor) {
        int last = section.Ring.Count - 1;
        if (Active(widget, ArchGuides.KeyProjection) || Active(widget, ArchGuides.KeyWidth))
            return last / 2;
        if (Active(widget, ArchGuides.Foot))
            return cursor.DistanceTo(viewport.WorldToClient(_arch.Span.Start)) < cursor.DistanceTo(viewport.WorldToClient(_arch.Span.End)) ? 0 : last;

        double Distance(double t) => viewport.WorldToClient(_arch.At(section.Across(t).Middle)).DistanceTo(cursor);
        Seq<double> beds = section.Beds;
        return Active(widget, ArchGuides.Joint) && last > 0
            ? toSeq(Range(1, last)).MinBy(i => Distance(beds[i]))
            : toSeq(Range(0, last + 1)).MinBy(i => Distance((beds[i] + beds[i + 1]) / 2d));
    }

    private Widget Magnified(WidgetState<ArchState> widget, RingSection section, Point2d cursor, double pixels) {
        bool key = Active(widget, ArchGuides.KeyProjection);
        bool wide = Active(widget, ArchGuides.KeyWidth);
        bool joint = Active(widget, ArchGuides.Joint);
        bool foot = Active(widget, ArchGuides.Foot);
        bool stone = widget.Inspecting && !widget.Held && Active(widget, ArchGuides.Ring);
        bool block = stone || wide || Active(widget, ArchGuides.Count);
        Seq<double> beds = section.Beds;
        Point2d Project(Complex point) => viewport.WorldToClient(_arch.At(point));
        int last = section.Ring.Count - 1;
        int k = Selected(widget, section, cursor);
        (Seq<Complex> inner, Seq<Complex> outer) = section.StoneOutline(k);
        Complex tip = outer.MaxBy(static p => p.Imaginary);
        (Complex first, Complex second) = (key, joint && k > 0, block, foot) switch {
            (true, _, _, _) => new Joint(section.Outer(1d), tip),
            (_, true, _, _) => new Joint(section.StoneEnds(k - 1).End.Intrados, inner[0]),
            (_, _, true, _) => new Joint(inner[0], inner[^1]),
            (_, _, _, true) => k is 0 ? section.Sections[0] : section.Sections[^1],
            _ => section.Sections[toSeq(Range(0, section.Sections.Count)).MinBy(i => Project(section.Sections[i].Middle).DistanceTo(cursor))],
        };
        double gap = Project(first).DistanceTo(Project(second)) / _dpi;
        if (!widget.Held && !widget.Inspecting && gap is >= 26d or < 0.25d)
            return Widget.Empty;

        double radius = double.Clamp(Short * 0.128d, 65d, 104d);
        Seq<Complex> polygon = inner + outer.Rev();
        Complex center = block ? Load.Region(polygon, 1d).Map(static load => load.At).IfFail((first + second) / 2d) : (first + second) / 2d;
        Point2d focus = Project(center);
        double extent = block ? polygon.Max(p => Project(p).DistanceTo(focus)) : gap * _dpi / 2d;
        double zoom = double.Clamp(radius * (block ? 0.78d : 0.59d) / double.Max(0.5d, extent / _dpi), block ? 1d : 1.25d, joint ? 36d : 12d);
        Point2d Face(Complex point) {
            Vector2d d = (Project(point) - focus) * (zoom / _dpi);
            return new Point2d(d.X, -d.Y);
        }

        Point2d a = Face(first);
        Point2d b = Face(second);
        return Draw(_arch.At(second), radius, string.Create(CultureInfo.CurrentCulture, $"× {zoom:0.#}"), pixels * zoom, pen => {
            toSeq(Range(0, last + 1)).Iter(i => pen.Path(section.Face(i).Map(Face), Color.FromArgb(150, _ink), 0.9f, Color.FromArgb(87, _ink)));
            if (key) {
                (double from, double to) = section.Stones[k];
                Seq<Point2d> flush = section.Extrados(from, to).Map(Face);
                pen.Path(outer.Map(Face) + flush.Rev(), _silver, 0f, Color.FromArgb(30, _silver));
                pen.Path(flush, _ink, 1.15f, dash: (5f, 3f));
                pen.Path(outer.Map(Face), _silver, 1.75f);
                Projection(pen, a, b, (tip.Imaginary - first.Imaginary) * state.Span, (tip.Imaginary - _arch.Shape.Profile.Rise) * state.Span);
                return;
            }

            if (joint && k > 0) {
                Complex other = section.StoneEnds(k - 1).End.Extrados;
                pen.Path([a, b, Face(outer[0]), Face(other)], _silver, 1.6f, Color.FromArgb(46, _silver));
                Point2d outside = Face(other) + (Face(outer[0]) - Face(other)) / 2d;
                if (a.DistanceTo(b) < 1d) {
                    pen.Path([Point2d.Origin, outside], _silver, 1.45f);
                    pen.Label(new Point2d(0d, -20d), "Closed joint", _ink, 11f);
                    return;
                }

                pen.Path([Point2d.Origin, outside], _ink, 1f, dash: (4f, 3f));
                Vector2d along = b - a;
                Vector2d normal = new Vector2d(-along.Y, along.X) / along.Length;
                double side = double.CopySign(1d, normal * (outside - Point2d.Origin));
                pen.Dimension(a, b, -side * 12d, $"Inside  {Millimetres(Complex.Abs(first - second) * state.Span)}", _ink, _silver, 11f);
                pen.Label(Point2d.Origin + normal * (side * radius * 0.58d), $"Outside  {Millimetres(Complex.Abs(other - outer[0]) * state.Span)}",
                    _ink, 11f, double.Atan2(along.Y, along.X));
                return;
            }

            if (block) {
                pen.Path(polygon.Map(Face), _silver, 1.55f, Color.FromArgb(24, _silver));
                pen.Dimension(Face(outer[0]), Face(outer[^1]), 5d, $"Outside  {Millimetres(Complex.Abs(outer[^1] - outer[0]) * state.Span)}", _ink, _ink, 10.5f);
                pen.Dimension(a, b, -5d, $"Inside  {Millimetres(Complex.Abs(first - second) * state.Span)}", _ink, _silver, 11f);
                if (wide) {
                    pen.Label(Point2d.Origin, $"Height  {Millimetres((tip.Imaginary - _arch.Shape.Profile.Rise) * state.Span)}", _ink, 11f);
                    return;
                }

                double mid = (beds[k] + beds[k + 1]) / 2d;
                double thickness = Complex.Abs(section.Outer(mid) - section.Inner(mid)) * state.Span;
                pen.Label(new Point2d(0d, 7d), string.Create(CultureInfo.CurrentCulture, $"Stone {k + 1}"), _ink, 11f);
                pen.Label(new Point2d(0d, -7d), stone ? $"Ring  {Millimetres(thickness)}" : $"Joint  {Millimetres(state.Stone.Joint)}", _ink, 10.5f);
                return;
            }

            Bearing(pen, Face, first, second, foot ? "Foot" : "Ring");
        });
    }

    private void Projection(Detail pen, Point2d a, Point2d b, double added, double height) {
        Vector2d delta = b - a;
        if (delta.Length <= 2d || added <= 0d) {
            pen.Label(Point2d.Origin, "Flush with ring", _ink, 11f);
            return;
        }

        void Metric(double x, string label, double value) {
            pen.Label(new Point2d(x, 7d), label, _ink, 11f);
            pen.Label(new Point2d(x, -7d), Millimetres(value), _ink, 11f);
        }

        double step = Step(9d, delta.Length / added);
        Vector2d normal = new Vector2d(delta.Y, -delta.X) / delta.Length;
        pen.Dimension(a, b, 0d, "", _ink, _silver, 11f);
        toSeq(Range(1, (int)double.Floor(added / step))).Iter(i => {
            Point2d at = a + delta * (i * step / added);
            pen.Path([at, at + normal * (i % 5 is 0 ? 6d : 3d)], _ink, 0.95f);
        });
        double projection = state.Stone.KeyProjection;
        bool pointed = double.Abs(projection - added) * state.Metres >= 0.0005d;
        Metric(-pen.Radius * 0.47d, pointed ? "Projection" : "At tip", pointed ? projection : added);
        Metric(pen.Radius * 0.47d, pointed ? "At tip" : "Height", pointed ? added : height);
    }

    private void Bearing(Detail pen, Func<Complex, Point2d> face, Complex first, Complex second, string label) {
        Point2d a = face(first);
        Point2d b = face(second);
        double length = Complex.Abs(first - second) * state.Span;
        static Color Pressure(ColorBinding.Set paint) {
            Rgb255 rgb = paint.Value.Rgb.Byte255;
            return Color.FromArgb(rgb.R, rgb.G, rgb.B);
        }

        if (a.DistanceTo(b) < 1d)
            return;

        Standing.Of(_arch).Iter(standing => {
            Seq<Point2d> band = standing.Band.Map(face).Strict();
            pen.Path(band, _silver, 0.95f, Color.FromArgb(51, _silver), (3f, 2f));
            Line axis = new(_arch.At(first), _arch.At(second));
            double tolerance = viewport.ParentView.Document.ModelAbsoluteTolerance;
            Point2d Project(Point3d at) {
                Vector3d delta = at - _arch.Facing.Origin;
                return face(new Complex(delta * _arch.Facing.XAxis, delta * _arch.Facing.YAxis) / state.Span);
            }

            Seq<double> intersections = GuideDrawing.TracedThrust(standing.Line.Joints.Map(joint => (double.Abs(joint.Eccentricity), _arch.At(joint.At)))).Bind(segment => {
                using Curve line = segment.Line;
                Seq<Point2d> path = toSeq(Generate.LinearSpacedMap(8 * line.SpanCount + 1, line.Domain.T0, line.Domain.T1, t => Project(line.PointAt(t))));
                pen.Path(path, Color.FromArgb(220, Color.White), 4.1f);
                pen.Path(path, Pressure(segment.Paint), 2.05f);
                using CurveIntersections? hits = Intersection.CurveLine(line, axis, tolerance, tolerance);
                return hits is null ? Seq<double>() : toSeq(hits.Select(hit => axis.ClosestParameter(hit.PointA))).Strict();
            });
            toSeq(intersections.OrderBy(static u => double.Abs(u - 0.5d))).Head.Iter(u => {
                Point2d hit = face(first + (second - first) * u);
                double clearance = double.Min(u, 1d - u) * length;
                Vector2d d = b - a;
                string where = clearance < 0d ? "outside" : u < 0.5d ? "to inside" : "to outside";
                pen.Dot(hit, 4d, _ink);
                pen.Dot(hit, 3.4d, Pressure(GuideDrawing.Strained(double.Abs(2d * u - 1d)).Paint));
                pen.Label(a + d / 2d + new Vector2d(d.Y, -d.X) * (30d / d.Length), $"{Millimetres(double.Abs(clearance))} {where}", _ink, 11f, double.Atan2(d.Y, d.X));
            });
        });
        pen.Dimension(a, b, 14d, $"{label}  {Millimetres(length)}", _ink, _silver, 11f);
    }

    // --- [MOVEMENT]

    public Widget Moved(Arch before, WidgetState<ArchState> widget) {
        if (!widget.Inspecting && viewport.GetWorldToScreenScale(_arch.Span.Frame.Origin, out double pixels) && !Foreshortened(pixels))
            return Widget.Empty;

        bool turn = double.Abs(before.Span.Heading - _arch.Span.Heading) > Rhino.RhinoMath.SqrtEpsilon;
        bool upright = before.Span.Tilt != _arch.Span.Tilt || double.Abs(before.Span.Start.Z - _arch.Span.Start.Z) > Rhino.RhinoMath.SqrtEpsilon;
        Vector3d across = _arch.Span.Turning.Map(static plane => plane.XAxis).IfNone(Vector3d.XAxis);
        Point2d Project(Point3d p) => upright ? new Point2d((p - Point3d.Origin) * across, p.Z) : new Point2d(p.X, p.Y);
        Seq<Point2d> Outline(Arch arch) {
            Point3d origin = arch.Span.Frame.Origin;
            Vector3d depth = arch.Inward * arch.Ring.Map(static stone => stone.Depth).IfNone(0d);
            Seq<Point3d> corners = upright
                ? [origin, arch.Top, arch.Top + depth, origin + depth]
                : SettingOut.Footprint(arch).Map(static plan => Seq(plan.Front.From, plan.Front.To, plan.Back.To, plan.Back.From))
                    .IfNone(() => [arch.Span.Start, arch.Span.End]);
            return corners.Map(Project).Strict();
        }

        Seq<Point2d> previous = Outline(before);
        Seq<Point2d> live = Outline(_arch);
        Seq<Point2d> points = previous + live;
        Point2d center = new((points.Min(static p => p.X) + points.Max(static p => p.X)) / 2d, (points.Min(static p => p.Y) + points.Max(static p => p.Y)) / 2d);
        double extent = points.Max(p => p.DistanceTo(center));
        if (extent <= Rhino.RhinoMath.ZeroTolerance || Short < 250d)
            return Widget.Empty;

        double scale = 2d * Radius / (2.85d * extent);
        Point2d Place(Point2d p) => Point2d.Origin + (p - center) * scale;
        int index = upright ? 1 : 0;
        Vector2d delta = live[index] - previous[index];
        return Draw(upright ? _arch.Top : _arch.Span.Start, Radius, upright ? "Section" : "Plan", scale, pen => {
            Grid(pen, scale);
            Seq<Point2d> from = previous.Map(Place).Strict();
            Seq<Point2d> to = live.Map(Place).Strict();
            pen.Path(from.Add(from[0]), Color.FromArgb(178, _ink), 1f, dash: (4f, 3f));
            pen.Path(to, _silver, 1.25f, Color.FromArgb(41, _silver));
            pen.Path([to[0], to[1]], _silver, 1.9f);
            pen.Path([from[index], to[index]], _ink, 1.1f);
            pen.Dot(to[index], 2.6d, _silver);
            string shift = turn ? $"Chord  {Metres(delta.Length)}" : upright ? $"Crown  {Metres(live[1].Y)}" : $"X  {Metres(delta.X)}";
            string basis = turn ? string.Create(CultureInfo.CurrentCulture, $"From X  {(double.RadiansToDegrees(state.Heading) + 360d) % 360d:0.#}°")
                : upright ? $"Reach  {Metres(double.Abs(live[1].X - live[0].X))}" : $"Y  {Metres(delta.Y)}";
            pen.Label(new Point2d(0d, Radius * 0.78d), shift, _ink, 11f);
            pen.Label(new Point2d(0d, -Radius * 0.78d), basis, _ink, 11f);
        });
    }
}
