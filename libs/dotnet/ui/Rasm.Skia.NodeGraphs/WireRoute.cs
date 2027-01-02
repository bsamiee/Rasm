using System.Collections.Generic;
using System.Numerics;
using Microsoft.Msagl.Core.Geometry;
using Microsoft.Msagl.Core.Geometry.Curves;
using Microsoft.Msagl.Core.Layout;
using Microsoft.Msagl.Routing;
using Microsoft.Msagl.Routing.Rectilinear;
using Rasm.Editing;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using SkiaSharp;

namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class RouteMode {
    public static readonly RouteMode Cubic = new();
    public static readonly RouteMode Orthogonal = new();
    public static readonly RouteMode ObstacleAvoiding = new();
}

public sealed class WireRoute {
    private readonly Curve _curve;
    private readonly Lazy<Vector2> _middle;

    public Figure.Path Path { get; }
    public float HitWidth { get; }
    public SKRect Bounds { get; }
    public Vector2 Middle => _middle.Value;

    internal WireRoute(Seq<Vector2> points, bool isCubic, float hitWidth) {
        Path = new(points) { Interpolation = isCubic ? Interpolation.Bezier : Interpolation.Linear };
        HitWidth = hitWidth;
        int stride = isCubic ? 3 : 1;
        _curve = new Curve((points.Count - 1) / stride);
        for (int start = 0; start < points.Count - 1; start += stride)
            _ = _curve.AddSegment(isCubic ? new CubicBezierSegment(At(start), At(start + 1), At(start + 2), At(start + 3)) : new LineSegment(At(start), At(start + 1)));
        Rectangle box = _curve.BoundingBox;
        Bounds = new((float)box.Left, (float)box.Bottom, (float)box.Right, (float)box.Top);
        _middle = new(() => {
            Point middle = _curve.Length is > 0d and var length ? _curve[_curve.GetParameterAtLength(length * 0.5d)] : _curve.Start;
            return new((float)middle.X, (float)middle.Y);
        });

        Point At(int index) => new(points[index].X, points[index].Y);
    }

    public float DistanceTo(Vector2 point) {
        Point at = new(point.X, point.Y);
        return Figure.Placeable(point) ? (float)(_curve[_curve.ClosestParameter(at)] - at).Length : float.PositiveInfinity;
    }

    public Seq<Vector2> Polyline(Option<int> samplesPerSpan = default) {
        return Path.Interpolation == Interpolation.Linear ? Path.Vertices : [
            Path.Vertices[0],
            .. from curve in _curve.Segments
               let samples = int.Max(2, samplesPerSpan.IfNone(() => Segments(curve)))
               from step in Enumerable.Range(1, samples)
               let point = step == samples ? curve.End : curve[step / (double)samples]
               select new Vector2((float)point.X, (float)point.Y),
        ];

        int Segments(ICurve curve) {
            double acceleration = double.Max(curve.SecondDerivative(0d).Length, curve.SecondDerivative(1d).Length);
            double tolerance = double.Max(double.Min(HitWidth, 1d) * 0.5d, acceleration * (float.BitIncrement(1f) - 1f));
            return int.CreateSaturating(double.Ceiling(double.Sqrt(acceleration / (8d * tolerance))));
        }
    }
}

internal sealed class WireRouter(Seq<PlacedPort> ports, Seq<(Key Owner, SKRect Bounds)> obstacles, GraphLayout layout, bool preview) {
    private sealed record Course(Wire Wire, RouteMode Mode, PlacedPort Start, PlacedPort End, Option<Vector2> Pointer, float Clearance, float HitWidth) {
        internal Seq<Vector2> Points => [Start.At, .. Wire.Waypoints.Filter(Figure.Placeable), End.At];
        internal Seq<Vector2> Stops => Points.Tail.Fold(Seq(Start.At), static (stops, at) => stops[^1] == at ? stops : stops.Add(at));

        internal (Key Wire, Fin<WireRoute> Route) Drawn(Seq<Vector2> points, bool cubic) => (Wire.Identity, new WireRoute(points, cubic, HitWidth));
        internal (Key Wire, Fin<WireRoute> Route) Refused(GraphReason reason) => (Wire.Identity, Fault.Of(reason, End.Port.Title));
    }

    private readonly Lock _gate = new();
    private readonly Lazy<SpatialIndex<Key>> _obstacles = new(() => SpatialIndex.Of(obstacles.Map(static box => (box.Bounds, box.Owner))));
    private readonly Dictionary<(bool Avoids, float Clearance), (RectilinearEdgeRouter Router, HashMap<PortKey, FloatingPort> Ends)> _routers = [];

    internal HashMap<PortKey, PlacedPort> Ports { get; } = toHashMap(ports.Map(static port => (port.Key, port)));

    private static Vector2 Normalized(Vector2 candidate, Vector2 fallback)
        => Vector2.Normalize(candidate.LengthSquared() is > 0f and < float.PositiveInfinity ? candidate
            : fallback.LengthSquared() is > 0f and < float.PositiveInfinity ? fallback : Vector2.UnitX);

    // --- [ROUTES]

    internal HashMap<Key, Fin<WireRoute>> Route(Seq<Wire> wires, Option<Vector2> pointer = default, CancellationToken token = default) {
        token.ThrowIfCancellationRequested();
        Seq<(Wire Wire, Option<Course> Course)> plotted = wires.Map(wire => (wire, Plotted(wire))).Strict();
        (Seq<Course> found, Seq<Course> lost) = plotted.Choose(static item => item.Course)
            .Partition(static course => Figure.Placeable(course.Start.At) && Figure.Placeable(course.End.At));
        (Seq<Course> curved, Seq<Course> squared) = found.Partition(course => preview || course.Mode == RouteMode.Cubic);
        return toHashMap(curved.Map(course => Curved(course, token)) + Squared(squared, token) + lost.Map(static course => course.Refused(GraphReason.Range))
            + plotted.Filter(static item => item.Course.IsNone).Map(item =>
                (Wire: item.Wire.Identity, Route: Fin.Fail<WireRoute>(Fault.Of(GraphReason.Missing,
                    Ports.ContainsKey(item.Wire.From) ? item.Wire.To.Port.Identifier : item.Wire.From.Port.Identifier)))));

        Option<Course> Plotted(Wire wire) {
            (float clearance, float hitWidth) = layout.WireSize(wire);
            return from start in Ports.Find(wire.From)
                   from end in pointer.Map(at => start with { At = at, Outward = Normalized(start.At - at, -start.Outward) }) || Ports.Find(wire.To)
                   select new Course(wire, wire.Routing.IfNone(layout.Routing), start, end, pointer, clearance, hitWidth);
        }
    }

    // --- [CURVES]

    private (Key Wire, Fin<WireRoute> Route) Curved(Course course, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        if (layout.Curve == Some(Interpolation.Bezier) && course.Mode == RouteMode.Cubic && course.Points is { Count: >= 4 } controls && controls.Count % 3 is 1)
            return course.Drawn(controls, cubic: true);

        Seq<Vector2> knots = course.Stops;
        if (knots.Count is 1) {
            Vector2 along = course.Start.Outward * course.Clearance;
            Vector2 across = new(-along.Y, along.X);
            return course.Drawn([knots[0], knots[0] + along + across, knots[0] + along - across, knots[0]], cubic: true);
        }

        return preview || layout.Curve == Some(Interpolation.Linear) ? course.Drawn(knots, cubic: false) : layout.Curve.Match(Some: interpolation => {
            using SKPath path = interpolation.Through(knots);
            return course.Drawn(toSeq(path.Points.Select(static point => (Vector2)point)).Strict(), path.SegmentMasks is SKPathSegmentMask.Cubic);
        }, None: () => course.Drawn([
            knots[0],
            .. knots.Zip(knots.Tail).Map((pair, index) => {
                (Vector2 a, Vector2 b) = pair;
                float reach = float.Max(course.Clearance, Vector2.Distance(a, b) / 3f);
                Vector2 outward = index is 0 ? course.Start.Outward : b - knots[index - 1];
                Vector2 inward = index == knots.Count - 2 ? course.End.Outward : a - knots[index + 2];
                return Seq(a + Normalized(outward, b - a) * reach, b + Normalized(inward, a - b) * reach, b);
            }).Flatten(),
        ], cubic: true));
    }

    // --- [RIGHT_ANGLES]

    private Seq<(Key Wire, Fin<WireRoute> Route)> Squared(Seq<Course> courses, CancellationToken token)
        => toSeq(courses.GroupBy(static course => (Avoids: course.Mode == RouteMode.ObstacleAvoiding, course.Clearance))).Bind(group => {
            (Seq<(Course Course, Seq<Vector2> Points)> clear, Seq<(Course Course, Seq<Vector2> Points)> blocked) =
                Cornered(group.Key.Avoids, group.Key.Clearance, toSeq(group).Strict(), token)
                    .Partition(path => !group.Key.Avoids || IsClear(path.Points, path.Course.Pointer));
            (Seq<Course> narrower, Seq<Course> refused) = blocked.Map(static path => path.Course with { Clearance = path.Course.Clearance * 0.5f })
                .Partition(course => course.Clearance > 0f && course.Clearance >= layout.Spacing * 0.5f);
            return clear.Map(static path => path.Course.Drawn(path.Points, cubic: false)) + Squared(narrower, token)
                + refused.Map(static course => course.Refused(GraphReason.Blocked));
        }).Strict();

    private Seq<(Course Course, Seq<Vector2> Points)> Cornered(bool avoids, float clearance, Seq<Course> courses, CancellationToken token) {
        lock (_gate) {
            token.ThrowIfCancellationRequested();
            (RectilinearEdgeRouter router, HashMap<PortKey, FloatingPort> ends) = _routers.Remove((avoids, clearance), out (RectilinearEdgeRouter, HashMap<PortKey, FloatingPort>) cached)
                ? cached : Built(avoids, clearance);
            Seq<(Course Course, Seq<(Vector2 To, EdgeGeometry Edge)> Legs)> plans = courses.Map(course => (course, Legs(course))).Strict();
            Seq<EdgeGeometry> edges = plans.Bind(static plan => plan.Legs.Map(static leg => leg.Edge)).Strict();
            edges.Iter(router.AddEdgeGeometryToRoute);
            if (!edges.IsEmpty)
                NodePlacement.Run(router, token);
            Seq<(Course Course, Seq<Vector2> Points)> routed = plans.Map(plan => (plan.Course, plan.Legs.IsEmpty ? Loop(plan.Course)
                : plan.Course.Start.At.Cons(plan.Legs.Bind(static leg => Corners(leg.Edge.Curve).Add(leg.To))).Strict())).Strict();
            edges.Iter(router.RemoveEdgeGeometryToRoute);
            if (clearance == layout.WireSize(None).Clearance) _routers.Add((avoids, clearance), (router, ends));
            return routed;

            Seq<(Vector2 To, EdgeGeometry Edge)> Legs(Course course) {
                Seq<Vector2> stops = course.Stops;
                return stops.Zip(stops.Tail).Map((leg, index) => {
                    bool last = index == stops.Count - 2;
                    return (leg.Second, new EdgeGeometry {
                        SourcePort = index is 0 ? ends[course.Start.Key] : Free(leg.First),
                        TargetPort = last && course.Pointer.IsNone ? ends[course.End.Key] : Free(leg.Second),
                    });
                }).Strict();
            }
        }

        Seq<Vector2> Loop(Course course) {
            Vector2 at = course.Start.At;
            Vector2 along = course.Start.Outward * clearance;
            Vector2 across = new(-along.Y, along.X);
            Seq<Seq<Vector2>> sides = Seq(across, -across).Map(side => Seq(at, at + along * 2f, at + along * 2f + side, at + along + side, at + along, at));
            return sides.Find(line => !avoids || IsClear(line, course.Pointer)).IfNone(sides[0]);
        }

        static Seq<Vector2> Corners(ICurve curve)
            => curve is Curve { Segments: { Count: > 1 } segments } ? toSeq(segments).Init.Map(static segment => new Vector2((float)segment.End.X, (float)segment.End.Y)) : [];

        static FloatingPort Free(Vector2 at) => new(curve: null, new(at.X, at.Y));
    }

    private bool IsClear(Seq<Vector2> line, Option<Vector2> pointer)
        => line.Zip(line.Tail).ForAll(leg => {
            SKRect span = new SKRect(leg.First.X, leg.First.Y, leg.Second.X, leg.Second.Y).Standardized;
            return !_obstacles.Value.QueryEntries(span).Exists(entry => entry.Bounds.IntersectsWith(span) && !pointer.Exists(at => entry.Bounds.Contains(at)));
        });

    private (RectilinearEdgeRouter Router, HashMap<PortKey, FloatingPort> Ends) Built(bool avoids, float clearance) {
        float spacing = layout.Spacing;
        Seq<(Key Owner, Shape Shape)> boxes = !avoids ? [] : obstacles.Map(static box => (box.Owner, new Shape(CurveFactory.CreateRectangle(
            new Rectangle(box.Bounds.Left, box.Bounds.Top, box.Bounds.Right, box.Bounds.Bottom))))).Strict();
        HashMap<Key, Shape> owned = toHashMap(boxes);
        Seq<(PortKey Key, Shape Shape, FloatingPort End)> ends = ports.Map(port => {
            Shape shape = avoids ? owned[port.Owner] : new Shape(Inward(port, spacing));
            FloatingPort end = new(Inward(port, spacing / 256f), new(port.At.X, port.At.Y));
            shape.Ports.Insert(end);
            return (port.Key, shape, end);
        }).Strict();
        return (new RectilinearEdgeRouter([.. avoids ? boxes.Map(static box => box.Shape) : ends.Map(static end => end.Shape)],
                clearance, cornerFitRadius: 0d, useSparseVisibilityGraph: false, spacing),
            toHashMap(ends.Map(static end => (end.Key, end.End))));

        ICurve Inward(PlacedPort port, float breadth) {
            (double x, double y, double outX, double outY) = (port.At.X, port.At.Y, port.Outward.X, port.Outward.Y);
            double half = breadth * 0.5d;
            return CurveFactory.CreateRectangle(new Rectangle(
                new Point(x - outX * spacing - outY * half, y - outY * spacing - outX * half), new(x + outY * half, y + outX * half)));
        }
    }
}
