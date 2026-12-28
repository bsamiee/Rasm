using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using Microsoft.Msagl.Core.Geometry;
using Microsoft.Msagl.Core.Geometry.Curves;
using Microsoft.Msagl.Core.Layout;
using Microsoft.Msagl.Routing;
using Microsoft.Msagl.Routing.Rectilinear;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;
using NetTopologySuite.LinearReferencing;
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
    [Description("At right angles around the nodes")]
    public static readonly RouteMode ObstacleAvoiding = new();
}

[Description("The way a wire runs, from port to port. A cubic one holds the control points of its spans, others their corners")]
public sealed record WireRoute(Seq<Vector2> Points, bool IsCubic, float HitWidth) {
    private sealed class Trace(Seq<Vector2> points) {
        internal Seq<Vector2> Points { get; } = points;
        internal Coordinate[] Coordinates { get; } = [.. points.Map(static at => new Coordinate(at.X, at.Y))];
        internal SKRect Bounds { get; } = GraphBounds.Enclosing(points.Map(static point => SKRect.Create(point, SKSize.Empty))).IfNone(SKRect.Empty);

        internal Option<Vector2> Midpoint {
            get {
                if (Coordinates.Length < 2)
                    return Points.Head;

                LineString line = GeometryFactory.Default.CreateLineString(Coordinates);
                Coordinate at = new LengthIndexedLine(line).ExtractPoint(line.Length * 0.5d);
                return new Vector2((float)at.X, (float)at.Y);
            }
        }
    }

    private const int SamplesPerSpan = 16;

    private static readonly ConditionalWeakTable<WireRoute, Trace> s_traces = [];

    private Trace Traced => s_traces.GetValue(this, static route => new Trace(route.Sampled(SamplesPerSpan)));

    public SKRect Bounds => Traced.Bounds;

    [Description("Halfway along, where its label goes")]
    public Option<Vector2> Middle => Traced.Midpoint;

    public Seq<Vector2> Polyline(int samplesPerSpan = SamplesPerSpan) => samplesPerSpan is SamplesPerSpan ? Traced.Points : Sampled(samplesPerSpan);

    private Seq<Vector2> Sampled(int samplesPerSpan) {
        int samples = int.Max(2, samplesPerSpan);
        return !IsCubic || Points.Count < 4 ? Points : [
            Points[0],
            .. from span in Enumerable.Range(0, (Points.Count - 1) / 3)
               let start = span * 3
               let control = (A: Points[start], B: Points[start + 1], C: Points[start + 2], D: Points[start + 3])
               from step in Enumerable.Range(1, samples)
               let t = step / (float)samples
               let u = 1f - t
               select u * u * u * control.A + 3f * u * u * t * control.B + 3f * u * t * t * control.C + t * t * t * control.D,
        ];
    }

    public float DistanceTo(Vector2 point)
        => !Figure.Placeable(point) ? float.PositiveInfinity : Traced.Coordinates switch {
            [] => float.PositiveInfinity,
            [var vertex] => (float)vertex.Distance(new Coordinate(point.X, point.Y)),
            var line => (float)DistanceComputer.PointToSegmentString(new Coordinate(point.X, point.Y), line),
        };
}

internal sealed class WireRouter(Seq<PlacedPort> ports, Seq<(Key Owner, SKRect Bounds)> obstacles, GraphLayout layout) {
    private sealed record Course(Wire Wire, RouteMode Mode, PlacedPort Start, PlacedPort End, Option<Vector2> Pointer, float Clearance, float HitWidth) {
        internal Seq<Vector2> Stops {
            get {
                Seq<Vector2> stated = [.. Wire.Waypoints.Filter(Figure.Placeable), End.At];
                return stated.Fold(Seq(Start.At), (stops, at) => stops.Last.Exists(last => Vector2.Distance(last, at) <= Clearance / 1024f) ? stops : stops.Add(at));
            }
        }

        internal (Key Wire, Fin<WireRoute> Route) Drawn(Seq<Vector2> points, bool cubic) => (Wire.Identity, new WireRoute(points, cubic, HitWidth));

        internal (Key Wire, Fin<WireRoute> Route) Refused(GraphReason reason) => (Wire.Identity, Fault.Of(reason, End.Port.Title));
    }

    private readonly Lock _gate = new();
    private readonly Seq<PlacedPort> _ports = ports;
    private readonly HashMap<PortKey, PlacedPort> _byKey = toHashMap(ports.Map(static port => (port.Key, port)));
    private readonly Seq<(Key Owner, SKRect Bounds)> _boxes = obstacles;
    private readonly SpatialIndex<Key> _obstacles = SpatialIndex.Of(obstacles.Map(static box => (box.Bounds, box.Owner)));
    private readonly AtomHashMap<(bool Avoids, float Clearance), (RectilinearEdgeRouter Router, HashMap<PortKey, FloatingPort> Ends)> _routers =
        AtomHashMap<(bool Avoids, float Clearance), (RectilinearEdgeRouter Router, HashMap<PortKey, FloatingPort> Ends)>();

    // --- [ROUTES]

    internal HashMap<Key, Fin<WireRoute>> Route(Seq<Wire> wires, Option<Vector2> pointer = default, CancellationToken token = default) {
        token.ThrowIfCancellationRequested();
        Seq<(Wire Wire, Option<Course> Course)> plotted = toSeq(wires.AsEnumerable().DistinctBy(static wire => wire.Identity)).Map(wire => (wire, Plotted(wire))).Strict();
        (Seq<Course> found, Seq<Course> lost) = plotted.Choose(static item => item.Course)
            .Partition(static course => Figure.Placeable(course.Start.At) && Figure.Placeable(course.End.At));
        (Seq<Course> curved, Seq<Course> squared) = found.Partition(static course => course.Mode == RouteMode.Cubic);
        return toHashMap(curved.Map(Curved) + Squared(squared, token) + lost.Map(static course => course.Refused(GraphReason.Range))
            + plotted.Filter(static item => item.Course.IsNone).Map(static item =>
                (Wire: item.Wire.Identity, Route: Fin.Fail<WireRoute>(Fault.Of(GraphReason.Missing, item.Wire.To.Port.Identifier)))));

        Option<Course> Plotted(Wire wire) {
            (float clearance, float hitWidth) = layout.WireSize(wire);
            return from start in _byKey.Find(wire.From)
                   from end in pointer.Map(at => start with { At = at, Outward = Normalized(start.At - at, -start.Outward) }) || _byKey.Find(wire.To)
                   select new Course(wire, wire.Routing.IfNone(layout.Routing), start, end, pointer, clearance, hitWidth);
        }
    }

    // --- [CURVES]

    private (Key Wire, Fin<WireRoute> Route) Curved(Course course) {
        Seq<Vector2> knots = course.Stops;
        if (knots.Count is 1) {
            Vector2 along = course.Start.Outward * course.Clearance;
            Vector2 across = new(-along.Y, along.X);
            return course.Drawn([knots[0], knots[0] + along + across, knots[0] + along - across, knots[0]], cubic: true);
        }

        return layout.Curve.Match(Some: interpolation => {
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

    private static Vector2 Normalized(Vector2 candidate, Vector2 fallback)
        => Vector2.Normalize(candidate.LengthSquared() is > 0f and < float.PositiveInfinity ? candidate
            : fallback.LengthSquared() is > 0f and < float.PositiveInfinity ? fallback : Vector2.UnitX);

    // --- [RIGHT_ANGLES]

    private Seq<(Key Wire, Fin<WireRoute> Route)> Squared(Seq<Course> courses, CancellationToken token)
        => toSeq(courses.GroupBy(static course => (Avoids: course.Mode == RouteMode.ObstacleAvoiding, course.Clearance))).Bind(group => {
            (Seq<(Course Course, Seq<Vector2> Points)> clear, Seq<(Course Course, Seq<Vector2> Points)> blocked) =
                Cornered(group.Key.Avoids, group.Key.Clearance, toSeq(group).Strict(), token)
                    .Partition(path => !group.Key.Avoids || IsClear(path.Points, path.Course.Pointer));
            (Seq<Course> narrower, Seq<Course> refused) = blocked.Map(static path => path.Course with { Clearance = path.Course.Clearance * 0.5f })
                .Partition(static course => course.Clearance >= course.HitWidth * 0.5f);
            return clear.Map(static path => path.Course.Drawn(path.Points, cubic: false)) + Squared(narrower, token)
                + refused.Map(static course => course.Refused(GraphReason.Blocked));
        }).Strict();

    private Seq<(Course Course, Seq<Vector2> Points)> Cornered(bool avoids, float clearance, Seq<Course> courses, CancellationToken token) {
        lock (_gate) {
            (RectilinearEdgeRouter router, HashMap<PortKey, FloatingPort> ends) = _routers.FindOrAdd((avoids, clearance), () => Built(avoids, clearance));
            Seq<(Course Course, Seq<(Vector2 To, EdgeGeometry Edge)> Legs)> plans = courses.Map(course => (course, Legs(course))).Strict();
            Seq<EdgeGeometry> edges = plans.Bind(static plan => plan.Legs.Map(static leg => leg.Edge)).Strict();
            router.EdgeSeparation = courses.Fold(0f, static (widest, course) => float.Max(widest, course.HitWidth));
            edges.Iter(router.AddEdgeGeometryToRoute);
            try {
                if (!edges.IsEmpty)
                    router.Complete(token);
                return plans.Map(plan => (plan.Course, plan.Legs.IsEmpty ? Loop(plan.Course)
                    : plan.Course.Start.At.Cons(plan.Legs.Bind(static leg => Corners(leg.Edge.Curve).Add(leg.To))))).Strict();
            } finally {
                edges.Iter(router.RemoveEdgeGeometryToRoute);
            }

            Seq<(Vector2 To, EdgeGeometry Edge)> Legs(Course course) {
                Seq<Vector2> stops = course.Stops;
                return stops.Zip(stops.Tail).Map((leg, index) => {
                    bool last = index == stops.Count - 2;
                    return (last ? course.End.At : leg.Second, new EdgeGeometry {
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

        static FloatingPort Free(Vector2 at) => new(null, new(at.X, at.Y));
    }

    private bool IsClear(Seq<Vector2> line, Option<Vector2> pointer)
        => line.Zip(line.Tail).ForAll(leg => {
            SKRect span = new SKRect(leg.First.X, leg.First.Y, leg.Second.X, leg.Second.Y).Standardized;
            return !_obstacles.QueryEntries(span).Exists(entry => entry.Bounds.IntersectsWith(span) && !pointer.Exists(at => entry.Bounds.Contains(at)));
        });

    private (RectilinearEdgeRouter Router, HashMap<PortKey, FloatingPort> Ends) Built(bool avoids, float clearance) {
        (_, float hitWidth) = layout.WireSize();
        Seq<(Key Owner, Shape Shape)> boxes = _boxes.Map(static box => (box.Owner, new Shape(CurveFactory.CreateRectangle(
            new Rectangle(box.Bounds.Left, box.Bounds.Top, box.Bounds.Right, box.Bounds.Bottom))))).Strict();
        HashMap<Key, Shape> owned = boxes.Fold(HashMap<Key, Shape>(), static (map, box) => map.TryAdd(box.Owner, box.Shape));
        Seq<(PortKey Key, Shape Shape, FloatingPort End)> ends = _ports.Map(port => {
            Shape shape = avoids ? owned[port.Owner] : new Shape(Inward(port, hitWidth));
            FloatingPort end = new(Inward(port, hitWidth / 256f), new(port.At.X, port.At.Y));
            shape.Ports.Insert(end);
            return (port.Key, shape, end);
        }).Strict();
        return (new RectilinearEdgeRouter([.. avoids ? boxes.Map(static box => box.Shape) : ends.Map(static end => end.Shape)],
                clearance, cornerFitRadius: 0d, useSparseVisibilityGraph: false, hitWidth),
            toHashMap(ends.Map(static end => (end.Key, end.End))));

        ICurve Inward(PlacedPort port, float breadth) {
            (double x, double y, double outX, double outY) = (port.At.X, port.At.Y, port.Outward.X, port.Outward.Y);
            double half = breadth * 0.5d;
            return CurveFactory.CreateRectangle(new Rectangle(
                new(x - outX * hitWidth - outY * half, y - outY * hitWidth - outX * half), new(x + outY * half, y + outX * half)));
        }
    }
}
