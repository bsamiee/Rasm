using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets.Callouts;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PictureHandles {
    private static readonly Seq<UnitPoint> s_corners = [UnitPoint.Start, UnitPoint.TopTrailing, UnitPoint.BottomTrailing, UnitPoint.BottomLeading];
    private static readonly Seq<Fraction> s_divisions = toSeq(Fraction.Partition(4).Add(Fraction.Half).OrderBy(static at => (float)at)).Strict();
    private static readonly Seq<UnitPoint> s_grid = s_divisions.Bind(static across => s_divisions.Map(down => new UnitPoint(across, down))).Strict();
    private static readonly WidgetPaint s_ink = new Unicolour(ColourSpace.Rgb, 1d);

    extension(Rectangle3d sheet) {
        private Interval Down => new(sheet.Y.T1, sheet.Y.T0);
        private bool HasArea => sheet.IsValid && sheet.Width > 0d && sheet.Height > 0d;

        public Point3d PointAt(UnitPoint point) => sheet.PointAt((float)point.X, 1d - (float)point.Y);

        private ScalarPoint Placed(Bound<UnitPoint> across, Bound<UnitPoint> down)
            => ScalarPoint.On(sheet.Plane, sheet.X.T0 + across.Number() * sheet.Width, sheet.Y.T1 - down.Number(1) * sheet.Height);

        public Option<UnitPoint> CoordinatesAt(Point3d point)
            => sheet.HasArea && sheet.Plane.ClosestParameter(point, out double x, out double y)
                ? (Fraction.Validated((float)sheet.X.NormalizedParameterAt(x)), Fraction.Validated((float)sheet.Down.NormalizedParameterAt(y)))
                    .Apply(static (across, down) => new UnitPoint(across, down)).As().ToOption()
                : None;

        public Rectangle3d Cropped(UnitRect region)
            => new(sheet.Plane, sheet.X.ParameterIntervalAt(new Interval((float)region.Low.X, (float)region.High.X)),
                sheet.Y.ParameterIntervalAt(new Interval(1d - (float)region.High.Y, 1d - (float)region.Low.Y)));

        public Option<Line> CrossSection(UnitPoint point, Vector3d direction, Option<UnitRect> clip = default) {
            Rectangle3d region = clip.Map(area => sheet.Cropped(area)).IfNone(sheet);
            Vector2d origin = new(sheet.X.ParameterAt((float)point.X), sheet.Down.ParameterAt((float)point.Y));
            Vector2d run = new(direction * sheet.Plane.XAxis, direction * sheet.Plane.YAxis);
            return region.HasArea && run.Unitize()
                ? new Box2d(region.X, region.Y).Clip(origin, run, new Interval(double.NegativeInfinity, double.PositiveInfinity))
                    .Bind(span => Conversions.Present(new Line(At(span.T0), At(span.T1))))
                : None;

            Point3d At(double at) => sheet.Plane.PointAt(origin.X + at * run.X, origin.Y + at * run.Y);
        }

        internal Seq<Point3d> CornerPoints => s_corners.Map(point => sheet.PointAt(point));

        public Primitive.Path Slider(double height = 0.2d, double inset = 0.22d) => new(sheet.PointAt(inset, height), sheet.PointAt(1d - inset, height));

        public Primitive.Path Outline() => new(sheet.CornerPoints.Map(static point => (ScalarPoint)point)) { Closed = true };

        public Widget Brackets(double points, WidgetStyle style)
            => new(s_corners.Map(corner => new WidgetPart(new Primitive.Path(
                new ScalarPoint(points * (1d - 2d * (float)corner.X), 0d, 0d), ScalarPoint.Origin, new ScalarPoint(0d, points * (2d * (float)corner.Y - 1d), 0d))) {
                Frame = new PartFrame.Sized(sheet.Plane with { Origin = sheet.PointAt(corner) }), Style = style,
            }));

        public WidgetPart Pick(StateEdit edit, Option<Key> key = default)
            => new(sheet.Outline()) {
                Input = sheet.HasArea ? new PartInput.Press(edit) { Key = key } : new PartInput.Passive(),
                Style = new WidgetStyle { Fill = Some(WidgetPaint.Transparent), Stroke = Some(WidgetPaint.Transparent) },
            };

        public Handle Point(Bound<UnitPoint> at, Option<Seq<UnitPoint>> snaps = default) => Handles.Of(sheet.Dragged(at, sheet.SnapsAt(snaps)));

        public Handle Point(Bound<Vector2> at, Option<Seq<UnitPoint>> snaps = default) => Handles.Of(sheet.Dragged(at, sheet.SnapsAt(snaps)));

        public Widget Line(Bound<UnitLine> line, Option<Seq<UnitPoint>> snaps = default)
            => sheet.Edited(line,
                (nameof(UnitLine.From), static held => held.From, static (held, from) => from == held.To ? held : held with { From = from }),
                (nameof(UnitLine.To), static held => held.To, static (held, to) => to == held.From ? held : held with { To = to }), closed: false, snaps);

        public Widget Area(Bound<UnitRect> area, Option<Seq<UnitPoint>> snaps = default)
            => sheet.Edited(area,
                (nameof(UnitRect.Low), static held => held.Low, static (held, low) => held with { Low = low }),
                (nameof(UnitRect.High), static held => held.High, static (held, high) => held with { High = high }), closed: true, snaps);

        private Widget Edited<T>(Bound<T> edited, (string Name, Func<T, UnitPoint> Read, Func<T, UnitPoint, Fin<T>> Write) start,
            (string Name, Func<T, UnitPoint> Read, Func<T, UnitPoint, Fin<T>> Write) end, bool closed, Option<Seq<UnitPoint>> snaps) where T : notnull {
            Bound<UnitPoint> from = edited.Part(new Key.Named(start.Name), start.Read, start.Write);
            Bound<UnitPoint> to = edited.Part(new Key.Named(end.Name), end.Read, end.Write);
            ScalarPoint first = sheet.Placed(from, from);
            ScalarPoint last = sheet.Placed(to, to);
            Seq<ScalarPoint> vertices = closed ? [first, sheet.Placed(to, from), last, sheet.Placed(from, to)] : [first, last];
            return new WidgetPart(new Primitive.Path(vertices) { Closed = closed }) { Role = WidgetRole.Line }
                + Monoid.combine(sheet.HandlesFor([from, to], snaps).Map(static handle => (Widget)handle));
        }

        public Seq<Handle> Corners(Bound<UnitRect> area, Func<UnitRect, UnitPoint, UnitPoint, UnitRect> resize, Option<Seq<UnitPoint>> snaps = default)
            => sheet.HandlesFor(s_corners.Map((corner, index) => area.Part(new Key.Ordinal((uint)index),
                held => held.At(corner), (held, moved) => resize(held, held.At(new UnitPoint(corner.X.Complement, corner.Y.Complement)), moved))), snaps);

        private Seq<Handle> HandlesFor(Seq<Bound<UnitPoint>> points, Option<Seq<UnitPoint>> grid) {
            Seq<Point3d> snaps = sheet.SnapsAt(grid);
            return points.Map(point => Handles.Of(sheet.Dragged(point, snaps)));
        }

        public Widget Sized(Bound<UnitPoint> center, (Bound Width, Bound Height) size, Option<Seq<UnitPoint>> snaps = default) {
            PartFrame.Facing origin = new(sheet.Placed(center, center));
            Guide guide = sheet.Planar;
            return (Widget)sheet.Point(center, snaps) + Monoid.combine(Seq(
                (Value: size.Width, Axis: Axes.X, Extent: sheet.Width), (Value: size.Height, Axis: Axes.Y, Extent: sheet.Height))
                .Bind(row => Seq(-0.5d, 0.5d).Map(side => (Widget)Handles.Of(new Drag(new PartMotion.Translate(row.Value, sheet.Plane, row.Axis).Times(side * row.Extent)) {
                    Guide = guide,
                }).Gripped(grip => grip with { Frame = origin, Primitives = [new Primitive.Grip(ScalarPoint.Origin)] })))
                .Map(static (handle, index) => handle.In(new Key.Ordinal((uint)index))));
        }

        public Widget Crop(Bound<UnitRect> area, Vector2 pixels, Option<Factor> proportion = default, Seq<UnitRect> guides = default, int divisions = 3,
            WidgetPaint? ink = null, WidgetPaint? shade = null)
            => area.Value.Map(held => {
                Rectangle3d kept = sheet.Cropped(held);
                WidgetStyle clear = new() { Fill = Some(WidgetPaint.Transparent), Stroke = Some(WidgetPaint.Transparent) };
                Widget lines = new(Fraction.Partition(divisions + 1).Tail.Init.Map(step => new WidgetPart(
                        new Primitive.Path(kept.PointAt(new UnitPoint(step, Fraction.MinValue)), kept.PointAt(new UnitPoint(step, Fraction.MaxValue))),
                        new Primitive.Path(kept.PointAt(new UnitPoint(Fraction.MinValue, step)), kept.PointAt(new UnitPoint(Fraction.MaxValue, step)))) {
                    Style = new WidgetStyle { Opacity = Some<Scalar>(0.28d), Stroke = Some(ink ?? s_ink) },
                }) + guides.Map(guide => new WidgetPart(kept.Cropped(guide).Outline()) { Role = WidgetRole.Guide }));
                Seq<UnitRect> outside = [
                    new(UnitPoint.Start, new UnitPoint(Fraction.MaxValue, held.Low.Y)), new(new UnitPoint(Fraction.MinValue, held.High.Y), UnitPoint.BottomTrailing),
                    new(new UnitPoint(Fraction.MinValue, held.Low.Y), new UnitPoint(held.Low.X, held.High.Y)), new(new UnitPoint(held.High.X, held.Low.Y), new UnitPoint(Fraction.MaxValue, held.High.Y)),
                ];
                return !area.Settable ? lines
                    : new WidgetPart(outside.Map<Primitive>(part => sheet.Cropped(part).Outline())) { Style = clear with { Fill = Some(shade ?? new WidgetPaint.Hsv(0d, 0d, 0d, 0.58d)) } }
                        + lines
                        + new WidgetPart(kept.Outline()) { Style = clear, Input = sheet.Point(area.Focused(static crop => Some(crop.Center), static (crop, at) => crop.Centered(at))).Grip.Input }
                        + kept.Brackets(24d, new WidgetStyle { Width = Some<Scalar>(2d), Stroke = Some(ink ?? s_ink) })
                        + new Widget(sheet.Corners(area, (crop, anchor, pointer) => crop.Resized(anchor, pointer, pixels, proportion))
                            .Map(static hand => hand.Grip with { Style = hand.Grip.Style with { PickboxRadius = 10d, Reveal = WidgetReveal.Always } }));
            }).IfNone(Widget.Empty);

        [Description("Draws and moves the seam between two pictures, naming the picture left of its direction first")]
        public Widget Divider<TState>(WidgetState<TState> state, Bound<UnitLine> seam, (string First, string Second) names, WidgetPaint? ink = null, WidgetPaint? shade = null)
            where TState : notnull
            => seam.Value.Map(held => {
                (Vector2 axis, Vector2 run) = (held.IsUpright ? Vector2.UnitX : Vector2.UnitY, held.To.Vector - held.From.Vector);
                double margin = float.Abs(Vector2.Dot(run, axis)) / 2f;
                Bound<double> middle = seam.Focused(line => Some((double)Along(line)), (line, to) => line.Shifted(((float)to - Along(line)) * axis)).Within(margin, 1d - margin);
                Vector2d toward = new(run.X * sheet.Width, -run.Y * sheet.Height);
                Vector2 center = held.At(Fraction.Half).Vector;
                return toward.Unitize()
                    ? sheet.Seam(state, held.IsUpright ? (middle.Number(), center.Y) : (center.X, middle.Number()), (toward.X, toward.Y),
                        Handles.Along(middle, new Track(new Primitive.Path(Station(margin), Station(1d - margin)), margin, 1d - margin)).Grip.Input, None, names, ink, shade)
                    : Widget.Empty;

                float Along(UnitLine line) => Vector2.Dot(line.At(Fraction.Half).Vector, axis);

                Point3d Station(double at) => held.IsUpright ? sheet.PointAt(at, 0.5d) : sheet.PointAt(0.5d, 1d - at);
            }).IfNone(Widget.Empty);

        [Description("Draws, moves and turns a line across a view, naming the side a look draws on first. It catches on the middle of the view and where it stands upright or level")]
        public Widget Divider<TState>(WidgetState<TState> state, Bound<ViewLine> line, (string First, string Second) names, WidgetPaint? ink = null, WidgetPaint? shade = null)
            where TState : notnull {
            Bound<UnitPoint> through = line.Focused(
                static held => Some(UnitPoint.Clamped(new Vector2((float)held.Through.X, (float)held.Through.Y))),
                static (held, at) => held with { Through = new Point2d((float)at.X, (float)at.Y) }) with { Key = new Key.Named(nameof(ViewLine.Through)).Under(line.Key) };
            Bound<double> turn = line.Focused(
                static held => Some(held.Turn.Radians.ToDouble()),
                static (held, radians) => held with { Turn = UnitsNet.Angle.FromRadians(Quantities.Exact(radians)) },
                Some<Domain<double>>(new Domain<double>.Measured(Scale.Angle.Above(-double.Pi) with {
                    Curve = new ScaleCurve.Periodic(double.Tau),
                    Detents = Seq(-2d, -1d, 0d, 1d).Map(static quarter => new Detent(quarter * double.Pi / 2d, string.Empty)).Strict(),
                }))) with { Key = new Key.Named(nameof(ViewLine.Turn)).Under(line.Key) };
            Scalar unit = 1d;
            PartInput moved = new PartInput.Hold(sheet.Dragged(through, [sheet.Center]) with {
                SnapCurves = Seq(sheet.Plane.XAxis, sheet.Plane.YAxis)
                    .Map(axis => new SnapCurve(new Track(new Primitive.Path(sheet.Center, sheet.Center + axis), 0d, 1d)) { Extent = CurveExtent.Infinite }).Strict(),
            });
            return sheet.HasArea && line.Value.IsSome
                ? sheet.Seam(state, (through.Number(), through.Number(1)), (unit.Sine(turn.Number()), -unit.Cosine(turn.Number())), moved, turn, names, ink, shade)
                : Widget.Empty;
        }

        private Widget Seam<TState>(WidgetState<TState> state, (Scalar X, Scalar Y) at, (Scalar X, Scalar Y) toward, PartInput moved, Option<Bound<double>> turn,
            (string First, string Second) names, WidgetPaint? ink, WidgetPaint? shade) where TState : notnull {
            double control = state.Theme.Map(static theme => theme.Control).IfNone(28f);
            double inset = state.Theme.Map(static theme => theme.Points(Gap.Cell)).IfNone(5f);
            double text = state.Theme.Map(static theme => theme.Typed(TypeRole.Label).Size).IfNone(12f);
            WidgetStyle strokes = new() {
                Stroke = Some(ink ?? s_ink), Halo = Some(shade ?? new WidgetPaint.Hsv(0d, 0d, 0d, 0.72d)), HaloWidth = 1.5d, Width = Some<Scalar>(1.25d), OccludedOpacity = 1d, Reveal = WidgetReveal.Always,
            };
            (Scalar x, Scalar y) = (at.X * sheet.Width, (1d - at.Y) * sheet.Height);
            WidgetPart grip = Gripped(Place(0d, 0d), moved, control);
            Scalar point = new Scalar.PointAt(grip);
            Scalar clear = (control + inset) * point;
            (Scalar behind, Scalar ahead) = (Leaves(-1d), Leaves(1d));
            return new WidgetPart(new Primitive.Path(Place(-behind, 0d), Place(ahead, 0d))) { Input = moved, Style = strokes with { PickboxRadius = control / 4d } }
                + grip + new WidgetPart(Arrow(inset * point), Arrow(-inset * point)) { Style = strokes with { HaloWidth = 0d } }
                + turn.Map(angle => (Widget)(Gripped(Place(ahead - clear, 0d), new PartInput.Hold(new PartMotion.Rotate(angle, sheet.Plane) { Origin = Place(0d, 0d), Ruled = false }), control / 2d) with {
                    Readout = Some<Readout>(angle),
                })).IfNone(Widget.Empty)
                + Named(names.First, 1d) + Named(names.Second, -1d);

            WidgetPart Gripped(ScalarPoint place, PartInput input, double size)
                => new(new Primitive.Grip(ScalarPoint.Origin)) {
                    Frame = new PartFrame.Facing(place), Input = input, Role = WidgetRole.Handle,
                    Style = strokes with {
                        Fill = strokes.Halo,
                        Extent = Some<Scalar>(size),
                        PickboxRadius = size / 2d,
                        States = HashMap(
                            (WidgetStyleState.Hover, new WidgetStyle { Extent = Some<Scalar>(size), Width = Some<Scalar>(1.8d) }),
                            (WidgetStyleState.Pressed, new WidgetStyle { Extent = Some<Scalar>(size), Stroke = strokes.Stroke, Fill = strokes.Halo })),
                    },
                };

            (Scalar X, Scalar Y) Local(Scalar along, Scalar left) => (x + along * toward.X - left * toward.Y, y + along * toward.Y + left * toward.X);

            ScalarPoint Place(Scalar along, Scalar left) {
                (Scalar across, Scalar up) = Local(along, left);
                return ScalarPoint.On(sheet.Plane, sheet.X.T0 + across, sheet.Y.T0 + up);
            }

            Scalar Leaves(double way) => Leaving(x, way * toward.X, sheet.Width).Min(Leaving(y, way * toward.Y, sheet.Height));

            Primitive.Path Arrow(Scalar by) => new(Place(by, by), Place(0d, 2d * by), Place(-by, by));

            WidgetPart Named(string name, double side) {
                WidgetStyle style = new() {
                    Fill = Some(WidgetPaint.Transparent), Ink = strokes.Stroke, Halo = strokes.Halo, HaloWidth = 1.5d,
                    FontSize = Some<Scalar>(text), Weight = Font.FontWeight.Semibold, OccludedOpacity = 1d,
                };
                (Scalar wide, Scalar high) = (state.Width(name, text, style) * point / 2d, text * point / 2d);
                (Scalar level, Scalar upright) = (toward.X.Max(-toward.X), toward.Y.Max(-toward.Y));
                Scalar along = clear + level * wide + upright * high - behind;
                Scalar left = side * (inset * point + upright * wide + level * high);
                (Scalar across, Scalar up) = Local(along, left);
                return new WidgetPart(new Primitive.Label(name, Place(along, left))) {
                    Role = WidgetRole.Label, Style = style,
                    Shown = Some((across > wide) * (across < sheet.Width - wide) * (up > high) * (up < sheet.Height - high)),
                };
            }

            static Scalar Leaving(Scalar from, Scalar run, double end) => (-from / run).Max((end - from) / run);
        }

        public Widget Each(Seq<Bound> values, Option<Seq<UnitPoint>> snaps = default)
            => Monoid.combine(values.Map(value => value switch {
                Bound<UnitPoint> at => (Widget)sheet.Point(at, snaps),
                Bound<Vector2> share => sheet.Point(share, snaps),
                Bound<UnitLine> line => sheet.Line(line, snaps),
                Bound<UnitRect> area => sheet.Area(area, snaps),
                _ => Widget.Empty,
            }));

        private Guide Planar => new() { Constraint = Some<GuideConstraint>(sheet.Plane) };

        private Seq<Point3d> SnapsAt(Option<Seq<UnitPoint>> grid)
            => grid.Map(static points => points.Distinct()).IfNone(s_grid).Map(at => sheet.PointAt(at)).Strict();

        private Drag Dragged(Bound at, Seq<Point3d> snaps)
            => new(new PartMotion.Translate(at, sheet.Plane, Axes.XY) {
                Spans = at.Rows.Map(rows => rows.Map((row, index) => Span(index is 0 ? sheet.X : sheet.Down, row.Finite))).IfFail([]),
            }) { Guide = sheet.Planar, SnapPoints = snaps };
    }

    extension(CameraView camera) {
        [Description("Moves two distances from the camera, along the floor where it is in view. Equal distances move as one")]
        public Widget Depths(Bound<(UnitsNet.Length Near, UnitsNet.Length Far)> span, (string Near, string Far) names, Func<UnitsNet.Length, bool, string> label, Option<UnitsNet.Length> farthest = default) {
            double reached = span.Value.Map(ends => Quantities.As(ends.Near > ends.Far ? ends.Near : ends.Far, camera.Unit)).Filter(double.IsFinite).IfNone(0d);
            double most = double.Max(reached + Quantities.As(UnitsNet.Length.FromMeters(1d), camera.Unit), farthest.Map(far => Quantities.As(far, camera.Unit)).IfNone(camera.Window.Far));
            return Monoid.combine((span.Value.Exists(static ends => ends.Near != ends.Far) ? Seq(a: true, b: false) : Seq(value: true)).Map(near => (Widget)camera.DepthHandle(
                span.Focused(ends => Optional(near ? ends.Near : ends.Far).Filter(static at => double.IsFinite(at.Meters.ToDouble())), (ends, value) => ends.Near == ends.Far ? (value, value) : near ? (value, ends.Far) : (ends.Near, value)) with {
                    Key = new Key.Named(near ? nameof(names.Near) : nameof(names.Far)).Under(span.Key),
                    Name = near ? names.Near : names.Far,
                    Domain = new Domain<UnitsNet.Length>.Measured(Scale.Length.Within(0d, Quantities.From(most, camera.Unit).Meters.ToDouble())),
                }, most, at => label(at, near))));
        }

        private Handle DepthHandle(Bound<UnitsNet.Length> distance, double most, Func<UnitsNet.Length, string> label) {
            Rhino.Geometry.Plane eye = camera.Frame;
            Rectangle3d sheet = camera.Sheet;
            double at = distance.Value.Map(length => Quantities.As(length, camera.Unit)).IfNone(0d);
            Vector3d sight = -eye.ZAxis;
            Vector3d along = new(sight.X, sight.Y, 0d);
            Vector3d vertical = sheet.Plane.YAxis;
            bool floor = !along.IsTiny() && double.Abs(vertical.Z) > RhinoMath.ZeroTolerance && camera.TargetDepth > 0d;
            Point3d origin = new(eye.Origin.X, eye.Origin.Y, 0d);
            (double start, double scale) = floor ? (Vector3d.Multiply(origin - eye.Origin, sight), along.Length) : (0d, 1d);
            Bound<double> traveled = distance.Focused(length => Some((Quantities.As(length, camera.Unit) - start) / scale), (_, moved) => Quantities.From(moved * scale + start, camera.Unit)) with {
                Domain = new Domain<double>.Measured(Scale.Free.Within(-start / scale, (most - start) / scale)),
            };
            Primitive.Path line = floor ? new Primitive.Path(OnFloor(0d), OnFloor(1d)) : sheet.Slider();
            Handle handle = floor ? Handles.Along(traveled, new Ray3d(origin, along / scale)) : Handles.Along(traveled, new Track(line, 0d, most));
            return handle.Gripped(grip => grip with { Readout = Some<Readout>(label(Quantities.From(at, camera.Unit))) }) with {
                Beside = [new WidgetPart(line) { Role = WidgetRole.Line, Style = new WidgetStyle { Width = Some<Scalar>(4d), Cover = 1.5d } }],
            };

            Point3d OnFloor(double edge) {
                Point3d point = sheet.PointAt(edge, 0.5d);
                Point3d section = camera.Lens is CameraLens.Parallel ? point + sight * (at - camera.TargetDepth) : eye.Origin + (point - eye.Origin) * (at / camera.TargetDepth);
                return section - vertical * (section.Z / vertical.Z);
            }
        }
    }

    internal static Seq<UnitPoint> CornersOf(UnitRect area) => s_corners.Map(area.At);

    private static (Scalar, Scalar) Span(Interval basis, Interval range) => (basis.ParameterAt(range.T0), basis.ParameterAt(range.T1));
}
