using System.Collections.Generic;
using System.Numerics;
using System.Runtime.CompilerServices;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;
using NetTopologySuite.LinearReferencing;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using SkiaSharp;

namespace Rasm.Skia.Graph;

// --- [MODELS] --------------------------------------------------------------------------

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
        Key WireId,
        Socket From,
        Socket To,
        Seq<Vector2> Points,
        Vector2 StartTangent,
        Vector2 EndTangent,
        bool IsCubic,
        SKRect Bounds,
        float HitWidth,
        Option<Vector2> LabelAt) : RoutedWire(WireId, From, To) {

        private static readonly ConditionalWeakTable<Routed, Coordinate[]> s_probes = [];

        internal float HitRadius => float.Max(0f, HitWidth) * 0.5f;

        public Seq<Vector2> Polyline(int samplesPerSpan = 16) {
            int samples = int.Max(2, samplesPerSpan);
            return !IsCubic || Points.Count < 4 ? Points : [
                Points[0],
                .. from span in Enumerable.Range(0, (Points.Count - 1) / 3)
                   from step in Enumerable.Range(1, samples)
                   select CubicAt(Points, span, step / (float)samples),
            ];
        }

        internal static Vector2 CubicAt(Seq<Vector2> points, int span, float t) {
            int start = span * 3;
            float u = 1f - t;
            return u * u * u * points[start] + 3f * u * u * t * points[start + 1]
                + 3f * u * t * t * points[start + 2] + t * t * t * points[start + 3];
        }

        public float DistanceTo(Vector2 point)
            => !Figure.Placeable(point) ? float.PositiveInfinity : s_probes.GetValue(this,
                static path => [.. path.Polyline().Map(static at => new Coordinate(at.X, at.Y))]) switch {
                    [] => float.PositiveInfinity,
                    [var vertex] => (float)vertex.Distance(new Coordinate(point.X, point.Y)),
                    var line => (float)DistanceComputer.PointToSegmentString(new Coordinate(point.X, point.Y), line),
                };

        public bool Hits(Vector2 point, float slop) {
            float reach = HitRadius + slop;
            return slop is >= 0f and < float.PositiveInfinity && SKRect.Inflate(Bounds, reach, reach).Contains(point) && DistanceTo(point) <= reach;
        }

        public Figure.Path ToFigure(int samplesPerSpan = 16) => new(Polyline(samplesPerSpan));
    }

    public sealed record NoRoute(Key WireId, Socket From, Socket To, SkiaReason Reason) : RoutedWire(WireId, From, To);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GraphRouter {
    private const double BendPenalty = 4d;
    private const double TieScale = 1e-5d;
    private const float CoordinateTolerance = 1e-3f;

    public static HashMap<Key, RoutedWire> RouteAll(
        Seq<Wire> wires,
        HashMap<Socket, PortAnchor> anchors,
        SpatialIndex<ObstacleBox> obstacles,
        RouteMode defaultMode,
        float defaultClearance,
        float defaultHitWidth)
        => wires.Fold(HashMap<Key, RoutedWire>(), (map, wire) => map.TryAdd(
            wire.Identity,
            (from start in anchors.Find(wire.From)
             from end in anchors.Find(wire.To)
             select RouteOne(wire, start, end, obstacles, defaultMode, defaultClearance, defaultHitWidth))
            .IfNone(() => new RoutedWire.NoRoute(wire.Identity, wire.From, wire.To, SkiaReason.Missing))));

    public static RoutedWire RouteOne(
        Wire wire, PortAnchor start, PortAnchor end, SpatialIndex<ObstacleBox> obstacles,
        RouteMode defaultMode, float defaultClearance, float defaultHitWidth)
        => RouteWaypoints(wire.Identity, start, end, wire.Relays, obstacles, wire.Routing.IfNone(defaultMode),
            Extent(wire.Clearance, defaultClearance), Extent(wire.HitWidth, defaultHitWidth));

    private static float Extent(float value, float fallback)
        => value is > 0f and < float.PositiveInfinity ? value : fallback is > 0f and < float.PositiveInfinity ? fallback : 1f;

    public static RoutedWire RoutePreview(
        Key previewId, PortAnchor start, Vector2 pointer, Option<PortAnchor> snapTarget,
        SpatialIndex<ObstacleBox> obstacles, RouteMode mode, float clearance, float hitWidth)
        => !Figure.Placeable(pointer)
            ? new RoutedWire.NoRoute(previewId, start.Socket, snapTarget.Map(static target => target.Socket).IfNone(start.Socket), SkiaReason.Range)
            : RouteWaypoints(previewId, start, snapTarget.IfNone(() => start with {
                Anchor = pointer,
                OutwardTangent = Normalized(start.Anchor - pointer, -start.OutwardTangent),
            }), [], obstacles, mode, Extent(clearance, 1f), Extent(hitWidth, 1f));

    private static RoutedWire RouteWaypoints(
        Key id, PortAnchor start, PortAnchor end, Seq<Vector2> relays, SpatialIndex<ObstacleBox> obstacles, RouteMode mode, float clearance, float hitWidth)
        => !Figure.Placeable(start.Anchor) || !Figure.Placeable(end.Anchor)
            ? new RoutedWire.NoRoute(id, start.Socket, end.Socket, SkiaReason.Range)
            : mode.Switch(
                (id, start, end, relays, obstacles, clearance, hitWidth),
                cubic: static s => Cubic(s.id, s.start, s.end, s.relays, s.clearance, s.hitWidth),
                orthogonal: static s => Polygon(s.id, s.start, s.end, Turns(s.start, s.end, s.relays, s.clearance), s.hitWidth),
                obstacleAvoiding: static s => Avoiding(s.start, s.end, s.relays, s.obstacles, s.clearance)
                    .Map<RoutedWire>(points => Polygon(s.id, s.start, s.end, points, s.hitWidth))
                    .IfNone(() => new RoutedWire.NoRoute(s.id, s.start.Socket, s.end.Socket, SkiaReason.Unfit)));

    private static RoutedWire.Routed Cubic(Key id, PortAnchor start, PortAnchor end, Seq<Vector2> relays, float clearance, float hitWidth) {
        Seq<Vector2> stops = [start.Anchor, .. relays.Filter(Figure.Placeable), end.Anchor];
        int spans = stops.Count - 1;
        Seq<Vector2> controls = [
            start.Anchor,
            .. Enumerable.Range(0, spans).SelectMany(index => {
                Vector2 a = stops[index];
                Vector2 b = stops[index + 1];
                float handle = float.Max(clearance, Vector2.Distance(a, b) * 0.42f);
                Vector2 outgoing = index is 0 ? start.OutwardTangent : b - stops[index - 1];
                Vector2 incoming = index + 1 == spans ? end.OutwardTangent : a - stops[index + 2];
                return Seq(a + Normalized(outgoing, b - a) * handle, b + Normalized(incoming, a - b) * handle, b);
            }),
        ];
        Vector2 middle = RoutedWire.Routed.CubicAt(controls, spans / 2, int.IsEvenInteger(spans) ? 0f : 0.5f);
        return new RoutedWire.Routed(id, start.Socket, end.Socket, controls, start.OutwardTangent, end.OutwardTangent, IsCubic: true, BoundsOf(controls), hitWidth, middle);
    }

    private static Seq<Vector2> Turns(PortAnchor start, PortAnchor end, Seq<Vector2> relays, float clearance) {
        Seq<Vector2> stops = Stops(start, end, relays, clearance);
        Seq<Vector2> bends = stops.Zip(stops.Tail).Map((pair, index) => {
            PhysicalAxis along = Dominant(index is 0 ? start.OutwardTangent : pair.Second - pair.First);
            float middle = along.Of((pair.First + pair.Second) * 0.5f);
            return Seq(along.With(pair.First, middle), along.With(pair.Second, middle), pair.Second);
        }).Flatten();
        return [start.Anchor, stops[0], .. bends, end.Anchor];
    }

    private static Option<Seq<Vector2>> Avoiding(PortAnchor start, PortAnchor end, Seq<Vector2> relays, SpatialIndex<ObstacleBox> obstacles, float clearance) {
        Seq<Vector2> stops = Stops(start, end, relays, clearance);
        return stops.Zip(stops.Tail)
            .FoldM(Seq(start.Anchor), (points, leg) => RouteLeg(leg.First, leg.Second).Map(segment => points + segment)).As()
            .Map(points => points.Add(end.Anchor));

        Option<Seq<Vector2>> RouteLeg(Vector2 a, Vector2 b) {
            float margin = float.Max(clearance * 3f, Vector2.Distance(a, b) * 0.5f);
            SKRect corridor = SKRect.Inflate(new SKRect(a.X, a.Y, b.X, b.Y).Standardized, margin, margin);
            float inset = clearance * 0.25f;
            bool CoversStop(SKRect box) => box.Contains(a) || box.Contains(b);
            Seq<SKRect> solids = obstacles.Query(corridor).Choose(obstacle => {
                SKRect box = SKRect.Inflate(obstacle.Bounds.Standardized, inset, inset);
                return (obstacle.Owner == start.Obstacle || obstacle.Owner == end.Obstacle) && CoversStop(box) ? None : Some(box);
            }).Strict();
            if (solids.Exists(CoversStop))
                return None;
            if (a == b)
                return Seq(a);

            float[] xs = Coordinates(a.X, b.X, solids.Bind(box => Seq(box.Left - clearance, box.Right + clearance)));
            float[] ys = Coordinates(a.Y, b.Y, solids.Bind(box => Seq(box.Top - clearance, box.Bottom + clearance)));
            Vector2 Point(GridState state) => new(xs[state.X], ys[state.Y]);
            GridState At(Vector2 point, PhysicalAxis along) => new(System.Array.BinarySearch(xs, point.X), System.Array.BinarySearch(ys, point.Y), along);

            FrozenSet<GridState> vertices = (from x in Enumerable.Range(0, xs.Length)
                                             from y in Enumerable.Range(0, ys.Length)
                                             where !solids.Exists(box => box.Contains(xs[x], ys[y]))
                                             from along in PhysicalAxis.Items
                                             select new GridState(x, y, along)).ToFrozenSet();
            IEnumerable<SEquatableEdge<GridState>> Neighbors(GridState state) => [
                new(state, state with { Along = state.Along.Cross }),
                .. from offset in Seq(-1, 1)
                   let neighbor = state.Along == PhysicalAxis.Horizontal
                       ? state with { X = state.X + offset }
                       : state with { Y = state.Y + offset }
                   where vertices.Contains(neighbor)
                   let segment = new SKRect(xs[state.X], ys[state.Y], xs[neighbor.X], ys[neighbor.Y]).Standardized
                   where !solids.Exists(segment.IntersectsWith)
                   select new SEquatableEdge<GridState>(state, neighbor),
            ];

            double Distance(GridState state, Vector2 target) {
                Vector2 delta = Vector2.Abs(Point(state) - target);
                return delta.X + delta.Y;
            }

            double Cost(SEquatableEdge<GridState> edge) {
                GridState target = edge.Target;
                bool turn = edge.Source.Along != target.Along;
                double tie = target.X + 0.001d * target.Y + (turn ? 0.0001d * target.Along.Key : 0d);
                return (turn ? BendPenalty : Distance(edge.Source, Point(target))) + TieScale * tie;
            }

            GridState root = At(a, Dominant(b - a));
            TryFunc<GridState, IEnumerable<SEquatableEdge<GridState>>> search = vertices
                .ToDelegateVertexAndEdgeListGraph(Neighbors)
                .ShortestPathsAStar(Cost, state => Distance(state, b), root);
            Seq<Seq<SEquatableEdge<GridState>>> routes = toSeq(PhysicalAxis.Items).Choose(along =>
                search(At(b, along), out IEnumerable<SEquatableEdge<GridState>>? edges) && edges is not null ? Some(toSeq(edges).Strict()) : None);
            return toSeq(routes.OrderBy(steps => steps.Sum(Cost))).Head.Map(steps => a.Cons(steps.Map(edge => Point(edge.Target))).Strict());
        }
    }

    private static Seq<Vector2> Stops(PortAnchor start, PortAnchor end, Seq<Vector2> relays, float clearance)
        => [
            start.Anchor + Normalized(start.OutwardTangent, end.Anchor - start.Anchor) * clearance,
            .. relays.Filter(Figure.Placeable),
            end.Anchor + Normalized(end.OutwardTangent, start.Anchor - end.Anchor) * clearance,
        ];

    private static PhysicalAxis Dominant(Vector2 direction)
        => float.Abs(direction.X) >= float.Abs(direction.Y) ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;

    private static float[] Coordinates(float start, float end, Seq<float> edges)
        => [.. edges.Add(start).Add(end).Add((start + end) * 0.5f).Filter(float.IsFinite).Map(Samples.Canonical).Distinct().Order()];

    private static Vector2 Normalized(Vector2 candidate, Vector2 fallback) {
        static bool Usable(Vector2 value) => value.LengthSquared() is > 1e-6f and < float.PositiveInfinity;
        return Usable(candidate) ? Vector2.Normalize(candidate) : Usable(fallback) ? Vector2.Normalize(fallback) : Vector2.UnitX;
    }

    private static SKRect BoundsOf(Seq<Vector2> points)
        => GraphBounds.Enclosing(points.Map(static point => SKRect.Create(point, SKSize.Empty))).IfNone(SKRect.Empty);

    private static RoutedWire.Routed Polygon(Key id, PortAnchor start, PortAnchor end, Seq<Vector2> points, float hitWidth) {
        Seq<Vector2> line = points.Fold(Seq<Vector2>(), static (kept, next) => kept switch {
            [] => Seq(next),
            [.., var last] when Vector2.DistanceSquared(last, next) <= CoordinateTolerance * CoordinateTolerance => kept,
            [.., var previous, var last] when Continues(last - previous, next - last) => kept.Init.Add(next),
            _ => kept.Add(next),
        });
        Option<Vector2> middle = line.Count <= 1 ? line.Head : Some(Midpoint(GeometryFactory.Default.CreateLineString(
            [.. line.Map(static point => new Coordinate(point.X, point.Y))])));
        return new RoutedWire.Routed(id, start.Socket, end.Socket, line, start.OutwardTangent, end.OutwardTangent, IsCubic: false, BoundsOf(line), hitWidth, middle);

        static Vector2 Midpoint(LineString lineString) {
            Coordinate middle = new LengthIndexedLine(lineString).ExtractPoint(lineString.Length / 2d);
            return new((float)middle.X, (float)middle.Y);
        }
    }

    private static bool Continues(Vector2 before, Vector2 after)
        => float.Abs(before.X * after.Y - before.Y * after.X) <= CoordinateTolerance && Vector2.Dot(before, after) > 0f;

    private readonly record struct GridState(int X, int Y, PhysicalAxis Along);
}
