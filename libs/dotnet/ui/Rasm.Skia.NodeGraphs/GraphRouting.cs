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
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using SkiaSharp;

namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PortAnchor(Socket Socket, Port Port, PortDirection Direction, Vector2 Anchor, Vector2 OutwardTangent, Vector2 Unit) {
    internal Option<Key> CollapsedFrame { get; init; }
    internal Key Obstacle => CollapsedFrame.IfNone(Socket.Node);
}

public sealed record ObstacleBox(Key Owner, SKRect Bounds);

[SmartEnum]
public sealed partial class RouteMode {
    public static readonly RouteMode Cubic = new();
    public static readonly RouteMode Orthogonal = new();
    public static readonly RouteMode ObstacleAvoiding = new();
}

public closed record RoutedWire(Key WireId, Socket From, Socket To) {
    public sealed record Routed(
        Key WireId, Socket From, Socket To, Seq<Vector2> Points, Vector2 StartTangent, Vector2 EndTangent, bool IsCubic, float HitWidth) : RoutedWire(WireId, From, To) {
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

        private static readonly ConditionalWeakTable<Routed, Trace> s_traces = [];

        private Trace Geometry => s_traces.GetValue(this, static path => new Trace(path.IsCubic ? Sample(path.Points, SamplesPerSpan) : path.Points));

        internal float HitRadius => float.Max(0f, HitWidth) * 0.5f;

        public SKRect Bounds => Geometry.Bounds;

        public Option<Vector2> LabelAt => Geometry.Midpoint;

        public Seq<Vector2> Polyline(int samplesPerSpan = SamplesPerSpan)
            => samplesPerSpan is SamplesPerSpan ? Geometry.Points : IsCubic ? Sample(Points, samplesPerSpan) : Points;

        private static Seq<Vector2> Sample(Seq<Vector2> points, int samplesPerSpan) {
            int samples = int.Max(2, samplesPerSpan);
            return points.Count < 4 ? points : [
                points[0],
                .. from span in Enumerable.Range(0, (points.Count - 1) / 3)
                   let start = span * 3
                   let control = (A: points[start], B: points[start + 1], C: points[start + 2], D: points[start + 3])
                   from step in Enumerable.Range(1, samples)
                   let t = step / (float)samples
                   let u = 1f - t
                   select u * u * u * control.A + 3f * u * u * t * control.B + 3f * u * t * t * control.C + t * t * t * control.D,
            ];
        }

        public float DistanceTo(Vector2 point)
            => !Figure.Placeable(point) ? float.PositiveInfinity : Geometry.Coordinates switch {
                [] => float.PositiveInfinity,
                [var vertex] => (float)vertex.Distance(new Coordinate(point.X, point.Y)),
                var line => (float)DistanceComputer.PointToSegmentString(new Coordinate(point.X, point.Y), line),
            };

        public bool Hits(Vector2 point, float slop)
            => slop is >= 0f and < float.PositiveInfinity
                && SKRect.Inflate(Bounds, HitRadius + slop, HitRadius + slop).Contains(SKRect.Create(point, SKSize.Empty))
                && DistanceTo(point) <= HitRadius + slop;

        public Figure.Path ToFigure(int samplesPerSpan = SamplesPerSpan) => new(Polyline(samplesPerSpan));
    }

    public sealed record NoRoute(Key WireId, Socket From, Socket To, GraphReason Reason) : RoutedWire(WireId, From, To);
}

internal sealed class WireRouter(Seq<PortAnchor> anchors, Seq<ObstacleBox> obstacles, GraphLayoutOptions options, Vector2 cell) {
    private sealed record Course(Wire Wire, RouteMode Mode, PortAnchor Start, PortAnchor End, Option<Vector2> Pointer, float Clearance, float HitWidth) {
        internal Seq<Vector2> Stops {
            get {
                Seq<Vector2> stated = [.. Wire.Relays.Filter(Figure.Placeable), End.Anchor];
                return stated.Fold(Seq(Start.Anchor), (stops, at) => stops.Last.Exists(last => Vector2.Distance(last, at) <= Clearance / 1024f) ? stops : stops.Add(at));
            }
        }

        internal RoutedWire Traced(Seq<Vector2> points, bool cubic)
            => new RoutedWire.Routed(Wire.Identity, Wire.From, Wire.To, points, Start.OutwardTangent, End.OutwardTangent, cubic, HitWidth);

        internal RoutedWire Refused(GraphReason reason) => new RoutedWire.NoRoute(Wire.Identity, Wire.From, Wire.To, reason);
    }

    private readonly Lock _gate = new();
    private readonly Seq<PortAnchor> _anchors = anchors;
    private readonly HashMap<Socket, PortAnchor> _ports = toHashMap(anchors.Map(static anchor => (anchor.Socket, anchor)));
    private readonly Seq<ObstacleBox> _boxes = obstacles;
    private readonly AtomHashMap<(bool Avoids, float Clearance), (RectilinearEdgeRouter Router, HashMap<Socket, FloatingPort> Ends)> _routers =
        AtomHashMap<(bool Avoids, float Clearance), (RectilinearEdgeRouter Router, HashMap<Socket, FloatingPort> Ends)>();

    internal SpatialIndex<ObstacleBox> Obstacles { get; } = SpatialIndex.Of(obstacles.Map(static box => (box.Bounds, box)));

    // --- [ROUTES]

    internal HashMap<Key, RoutedWire> Route(Seq<Wire> wires, Option<Vector2> pointer = default, CancellationToken token = default) {
        token.ThrowIfCancellationRequested();
        (float clearance, float hitWidth) = options.WireSize(cell);
        Seq<(Wire Wire, Option<Course> Course)> plotted = toSeq(wires.AsEnumerable().DistinctBy(static wire => wire.Identity)).Map(wire => (wire, Plotted(wire))).Strict();
        (Seq<Course> found, Seq<Course> lost) = plotted.Choose(static item => item.Course)
            .Partition(static course => Figure.Placeable(course.Start.Anchor) && Figure.Placeable(course.End.Anchor));
        (Seq<Course> curved, Seq<Course> squared) = found.Partition(static course => course.Mode == RouteMode.Cubic);
        Seq<RoutedWire> routes = curved.Map(Curved) + Squared(squared, token) + lost.Map(static course => course.Refused(GraphReason.Range))
            + plotted.Filter(static item => item.Course.IsNone).Map<RoutedWire>(static item => new RoutedWire.NoRoute(item.Wire.Identity, item.Wire.From, item.Wire.To, GraphReason.Missing));
        return toHashMap(routes.Map(static route => (route.WireId, route)));

        Option<Course> Plotted(Wire wire)
            => from start in _ports.Find(wire.From)
               from end in pointer.Map(at => start with { Anchor = at, OutwardTangent = Normalized(start.Anchor - at, -start.OutwardTangent) }) || _ports.Find(wire.To)
               select new Course(wire, wire.Routing.IfNone(options.Routing), start, end, pointer, Stated(wire.Clearance, clearance), Stated(wire.HitWidth, hitWidth));

        static float Stated(float value, float fallback) => value is > 0f and < float.PositiveInfinity ? value : fallback;
    }

    // --- [CURVES]

    private RoutedWire Curved(Course course) {
        Seq<Vector2> knots = course.Stops;
        if (knots.Count is 1) {
            Vector2 along = course.Start.OutwardTangent * course.Clearance;
            Vector2 across = new(-along.Y, along.X);
            return course.Traced([knots[0], knots[0] + along + across, knots[0] + along - across, knots[0]], cubic: true);
        }

        return options.Curve.Match(Some: interpolation => {
            using SKPath path = interpolation.Through(knots);
            return course.Traced(toSeq(path.Points.Select(static point => (Vector2)point)).Strict(), path.SegmentMasks is SKPathSegmentMask.Cubic);
        }, None: () => course.Traced([
            knots[0],
            .. knots.Zip(knots.Tail).Map((pair, index) => {
                (Vector2 a, Vector2 b) = pair;
                float reach = float.Max(course.Clearance, Vector2.Distance(a, b) / 3f);
                Vector2 outward = index is 0 ? course.Start.OutwardTangent : b - knots[index - 1];
                Vector2 inward = index == knots.Count - 2 ? course.End.OutwardTangent : a - knots[index + 2];
                return Seq(a + Normalized(outward, b - a) * reach, b + Normalized(inward, a - b) * reach, b);
            }).Flatten(),
        ], cubic: true));
    }

    private static Vector2 Normalized(Vector2 candidate, Vector2 fallback)
        => Vector2.Normalize(candidate.LengthSquared() is > 0f and < float.PositiveInfinity ? candidate
            : fallback.LengthSquared() is > 0f and < float.PositiveInfinity ? fallback : Vector2.UnitX);

    // --- [RIGHT_ANGLES]

    private Seq<RoutedWire> Squared(Seq<Course> courses, CancellationToken token)
        => toSeq(courses.GroupBy(static course => (Avoids: course.Mode == RouteMode.ObstacleAvoiding, course.Clearance))).Bind(group => {
            (Seq<(Course Course, Seq<Vector2> Points)> clear, Seq<(Course Course, Seq<Vector2> Points)> blocked) =
                Drawn(group.Key.Avoids, group.Key.Clearance, toSeq(group).Strict(), token)
                    .Partition(path => !group.Key.Avoids || IsClear(path.Points, path.Course.Pointer));
            (Seq<Course> narrower, Seq<Course> refused) = blocked.Map(static path => path.Course with { Clearance = path.Course.Clearance * 0.5f })
                .Partition(static course => course.Clearance >= course.HitWidth * 0.5f);
            return clear.Map(static path => path.Course.Traced(path.Points, cubic: false)) + Squared(narrower, token)
                + refused.Map(static course => course.Refused(GraphReason.Unfit));
        }).Strict();

    private Seq<(Course Course, Seq<Vector2> Points)> Drawn(bool avoids, float clearance, Seq<Course> courses, CancellationToken token) {
        lock (_gate) {
            (RectilinearEdgeRouter router, HashMap<Socket, FloatingPort> ends) = _routers.FindOrAdd((avoids, clearance), () => Built(avoids, clearance));
            Seq<(Course Course, Seq<(Vector2 To, EdgeGeometry Edge)> Legs)> plans = courses.Map(course => (course, Legs(course))).Strict();
            Seq<EdgeGeometry> edges = plans.Bind(static plan => plan.Legs.Map(static leg => leg.Edge)).Strict();
            router.EdgeSeparation = courses.Fold(0f, static (widest, course) => float.Max(widest, course.HitWidth));
            edges.Iter(router.AddEdgeGeometryToRoute);
            try {
                if (!edges.IsEmpty)
                    router.Complete(token);
                return plans.Map(plan => (plan.Course, plan.Legs.IsEmpty ? Loop(plan.Course)
                    : plan.Course.Start.Anchor.Cons(plan.Legs.Bind(static leg => Corners(leg.Edge.Curve).Add(leg.To))))).Strict();
            } finally {
                edges.Iter(router.RemoveEdgeGeometryToRoute);
            }

            Seq<(Vector2 To, EdgeGeometry Edge)> Legs(Course course) {
                Seq<Vector2> stops = course.Stops;
                return stops.Zip(stops.Tail).Map((leg, index) => {
                    bool last = index == stops.Count - 2;
                    return (last ? course.End.Anchor : leg.Second, new EdgeGeometry {
                        SourcePort = index is 0 ? ends[course.Start.Socket] : Free(leg.First),
                        TargetPort = last && course.Pointer.IsNone ? ends[course.End.Socket] : Free(leg.Second),
                    });
                }).Strict();
            }
        }

        Seq<Vector2> Loop(Course course) {
            Vector2 at = course.Start.Anchor;
            Vector2 along = course.Start.OutwardTangent * clearance;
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
            return !Obstacles.QueryEntries(span).Exists(entry => entry.Bounds.IntersectsWith(span) && !pointer.Exists(at => entry.Bounds.Contains(at)));
        });

    private (RectilinearEdgeRouter Router, HashMap<Socket, FloatingPort> Ends) Built(bool avoids, float clearance) {
        (_, float hitWidth) = options.WireSize(cell);
        Seq<(Key Owner, Shape Shape)> boxes = _boxes.Map(static box => (box.Owner, new Shape(CurveFactory.CreateRectangle(
            new Rectangle(box.Bounds.Left, box.Bounds.Top, box.Bounds.Right, box.Bounds.Bottom))))).Strict();
        HashMap<Key, Shape> owned = boxes.Fold(HashMap<Key, Shape>(), static (map, box) => map.TryAdd(box.Owner, box.Shape));
        Seq<(Socket Socket, Shape Shape, FloatingPort Port)> ends = _anchors.Map(anchor => {
            Shape shape = avoids ? owned[anchor.Obstacle] : new Shape(Inward(anchor, hitWidth));
            FloatingPort port = new(Inward(anchor, hitWidth / 256f), new(anchor.Anchor.X, anchor.Anchor.Y));
            shape.Ports.Insert(port);
            return (anchor.Socket, shape, port);
        }).Strict();
        return (new RectilinearEdgeRouter([.. avoids ? boxes.Map(static box => box.Shape) : ends.Map(static end => end.Shape)],
                clearance, cornerFitRadius: 0d, useSparseVisibilityGraph: false, hitWidth),
            toHashMap(ends.Map(static end => (end.Socket, end.Port))));

        ICurve Inward(PortAnchor anchor, float breadth) {
            (double x, double y, double outX, double outY) = (anchor.Anchor.X, anchor.Anchor.Y, anchor.OutwardTangent.X, anchor.OutwardTangent.Y);
            double half = breadth * 0.5d;
            return CurveFactory.CreateRectangle(new Rectangle(
                new(x - outX * hitWidth - outY * half, y - outY * hitWidth - outX * half), new(x + outY * half, y + outX * half)));
        }
    }
}
