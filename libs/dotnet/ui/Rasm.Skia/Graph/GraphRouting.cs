using System.Numerics;
using System.Runtime.CompilerServices;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;
using NetTopologySuite.LinearReferencing;
using QuikGraph;
using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using Rasm.Traversals;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Graph;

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
        Key WireId, Socket From, Socket To, Seq<Vector2> Points, Vector2 StartTangent, Vector2 EndTangent,
        bool IsCubic, SKRect Bounds, float HitWidth, Option<Vector2> LabelAt) : RoutedWire(WireId, From, To) {
        private sealed class Trace(Seq<Vector2> points) {
            internal Seq<Vector2> Points { get; } = points;
            internal Coordinate[] Coordinates { get; } = [.. points.Map(static at => new Coordinate(at.X, at.Y))];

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

        internal float Clearance { get; init; }

        private Trace Geometry => s_traces.GetValue(this, static path => new Trace(path.IsCubic ? Sample(path.Points, SamplesPerSpan) : path.Points));

        internal float HitRadius => float.Max(0f, HitWidth) * 0.5f;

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

        internal static Routed TracePath(
            Key id, Socket from, Socket to, Seq<Vector2> points, Vector2 startTangent, Vector2 endTangent, bool cubic, float hitWidth, float clearance) {
            Trace trace = new(cubic ? Sample(points, SamplesPerSpan) : points);
            SKRect bounds = GraphBounds.Enclosing(trace.Points.Map(static point => SKRect.Create(point, SKSize.Empty))).IfNone(SKRect.Empty);
            Routed route = new(id, from, to, points, startTangent, endTangent, cubic, bounds, hitWidth, trace.Midpoint) { Clearance = clearance };
            s_traces.Add(route, trace);
            return route;
        }

        internal Routed Through(Seq<Vector2> points) => TracePath(WireId, From, To, points, StartTangent, EndTangent, IsCubic, HitWidth, Clearance);
    }

    public sealed record NoRoute(Key WireId, Socket From, Socket To, SkiaReason Reason) : RoutedWire(WireId, From, To);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GraphRouter {
    private readonly record struct GridState(int X, int Y, PhysicalAxis Along);

    private sealed record LaneRun(RoutedWire.Routed Line, int Index, PhysicalAxis Along, float At, (float At, float Side) Enter, (float At, float Side) Leave) {
        internal float Start => float.Min(Enter.At, Leave.At);
        internal float End => float.Max(Enter.At, Leave.At);
    }

    // --- [ROUTES]

    public static HashMap<Key, RoutedWire> RouteAll(
        Seq<Wire> wires, HashMap<Socket, PortAnchor> anchors, SpatialIndex<ObstacleBox> obstacles,
        RouteMode defaultMode, float defaultClearance, float defaultHitWidth,
        Option<Interpolation> curve = default, CancellationToken cancellationToken = default)
        => Separated(wires, wires.Fold(HashMap<Key, RoutedWire>(), (map, wire) => {
            cancellationToken.ThrowIfCancellationRequested();
            Option<RoutedWire> route =
                from start in anchors.Find(wire.From)
                from end in anchors.Find(wire.To)
                select RouteOne(wire, start, end, obstacles, defaultMode, defaultClearance, defaultHitWidth, curve, cancellationToken);
            return map.TryAdd(wire.Identity, route.IfNone(() => new RoutedWire.NoRoute(wire.Identity, wire.From, wire.To, SkiaReason.Missing)));
        }));

    public static RoutedWire RouteOne(
        Wire wire, PortAnchor start, PortAnchor end, SpatialIndex<ObstacleBox> obstacles,
        RouteMode defaultMode, float defaultClearance, float defaultHitWidth,
        Option<Interpolation> curve = default, CancellationToken cancellationToken = default)
        => Route(wire.Identity, start, end, wire.Relays, obstacles, wire.Routing.IfNone(defaultMode),
            Extent(wire.Clearance, defaultClearance), Extent(wire.HitWidth, defaultHitWidth), curve, freeEnd: false, cancellationToken);

    public static RoutedWire RoutePreview(
        Key previewId, PortAnchor start, Vector2 pointer, Option<PortAnchor> snapTarget,
        SpatialIndex<ObstacleBox> obstacles, RouteMode mode, float clearance, float hitWidth,
        Option<Interpolation> curve = default, CancellationToken cancellationToken = default)
        => Route(previewId, start, snapTarget.IfNone(() => start with {
            Anchor = pointer,
            OutwardTangent = Normalized(start.Anchor - pointer, -start.OutwardTangent),
        }), [], obstacles, mode, Extent(clearance, 1f), Extent(hitWidth, 1f), curve, snapTarget.IsNone, cancellationToken);

    private static float Extent(float value, float fallback)
        => value is > 0f and < float.PositiveInfinity ? value : fallback is > 0f and < float.PositiveInfinity ? fallback : 1f;

    private static RoutedWire Route(
        Key id, PortAnchor start, PortAnchor end, Seq<Vector2> relays, SpatialIndex<ObstacleBox> obstacles,
        RouteMode mode, float clearance, float hitWidth, Option<Interpolation> curve, bool freeEnd, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        if (!Figure.Placeable(start.Anchor) || !Figure.Placeable(end.Anchor))
            return new RoutedWire.NoRoute(id, start.Socket, end.Socket, SkiaReason.Range);

        Seq<Vector2> stops = relays.Filter(Figure.Placeable).Strict();
        Option<SpatialIndex<ObstacleBox>> blocking = mode == RouteMode.ObstacleAvoiding ? Some(obstacles) : None;
        Option<(Seq<Vector2> Points, bool Cubic, float Clearance)> route = mode == RouteMode.Cubic
            ? Curved(start, end, stops, clearance, curve) switch { var (points, cubic) => (points, cubic, clearance) }
            : toSeq(SuperEnumerable.Generate(clearance, static room => room * 0.5f).TakeWhile(room => room == clearance || room >= hitWidth * 0.5f))
                .Choose(room => RightAngles(start, end, stops, room, freeEnd, blocking, token).Map(points => (points, false, room))).Head;
        return route.Map<RoutedWire>(path => RoutedWire.Routed.TracePath(
                id, start.Socket, end.Socket, path.Points, start.OutwardTangent, end.OutwardTangent, path.Cubic, hitWidth, path.Clearance))
            .IfNone(() => new RoutedWire.NoRoute(id, start.Socket, end.Socket, SkiaReason.Unfit));
    }

    // --- [LANES]

    private static HashMap<Key, RoutedWire> Separated(Seq<Wire> wires, HashMap<Key, RoutedWire> routes) {
        Seq<RoutedWire.Routed> lines = toSeq(wires.AsEnumerable().DistinctBy(static wire => wire.Identity)).Filter(static wire => wire.Relays.IsEmpty)
            .Choose(wire => routes.Find(wire.Identity).Bind(static route => route is RoutedWire.Routed { IsCubic: false } line ? Some(line) : None)).Strict();
        ILookup<Key, (int Index, Vector2 Offset)> moves = (
            from row in lines.Bind(Runs).GroupBy(static run => (run.Along, run.At))
            from cluster in Overlapping(toSeq(row))
            let lanes = toSeq(cluster.GroupBy(static run => run.Line.From).Select(static lane => toSeq(lane).Strict())).Strict()
            where lanes.Count > 1
            let pitch = float.Min(cluster.Max(static run => run.Line.HitWidth), cluster.Min(static run => run.Line.Clearance) / lanes.Count)
            from lane in lanes.OrderBy(lane => lanes.Sum(other => CrossingOrder(lane, other)))
                .Select((runs, index) => (Runs: runs, Offset: (index - (lanes.Count - 1) * 0.5f) * pitch))
            from run in lane.Runs
            select (run.Line.WireId, Move: (run.Index, run.Along.Cross.With(Vector2.Zero, lane.Offset))))
            .ToLookup(static item => item.WireId, static item => item.Move);
        return routes.AddOrUpdateRange(lines.Filter(line => moves.Contains(line.WireId)).Map(line => (line.WireId, (RoutedWire)line.Through(
            line.Points.Map((point, index) => moves[line.WireId].Where(move => index == move.Index || index == move.Index + 1)
                .Aggregate(point, static (at, move) => at + move.Offset)).Strict()))));

        static Seq<LaneRun> Runs(RoutedWire.Routed line)
            => toSeq(Enumerable.Range(1, int.Max(0, line.Points.Count - 3))).Choose(index => {
                (Vector2 before, Vector2 from, Vector2 to, Vector2 after) = (line.Points[index - 1], line.Points[index], line.Points[index + 1], line.Points[index + 2]);
                PhysicalAxis along = Dominant(to - from);
                float at = along.Cross.Of(from);
                LaneRun run = new(line, index, along, at, (along.Of(from), along.Cross.Of(before) - at), (along.Of(to), along.Cross.Of(after) - at));
                return run.Enter.Side is not 0f && run.Leave.Side is not 0f ? Some(run) : None;
            });

        static Seq<Seq<LaneRun>> Overlapping(Seq<LaneRun> row)
            => toSeq(row.OrderBy(static run => run.Start)).Fold((Clusters: Seq<Seq<LaneRun>>(), End: float.NegativeInfinity), static (state, run) => (
                state.Clusters switch {
                    [.., var last] when run.Start < state.End => state.Clusters.Init.Add(last.Add(run)),
                    _ => state.Clusters.Add([run]),
                }, float.Max(state.End, run.End))).Clusters;

        static int CrossingOrder(Seq<LaneRun> lower, Seq<LaneRun> upper)
            => lower.Fold(0, (total, low) => checked(total + upper.Fold(0, (sum, high) => checked(sum +
                (Vote(low.Enter, high) + Vote(low.Leave, high) - Vote(high.Enter, low) - Vote(high.Leave, low))))));

        static int Vote((float At, float Side) end, LaneRun across)
            => across.Start < end.At && end.At < across.End ? end.Side switch { < 0f => -1, > 0f => 1, _ => 0 } : 0;
    }

    // --- [PATHS]

    private static (Seq<Vector2> Points, bool Cubic) Curved(PortAnchor start, PortAnchor end, Seq<Vector2> relays, float clearance, Option<Interpolation> curve) {
        Seq<Vector2> raw = [start.Anchor, .. relays, end.Anchor];
        Seq<Vector2> knots = toSeq(raw.AsEnumerable().DistinctUntilChanged()).Strict();
        if (knots.Count is 1) {
            Vector2 outward = Normalized(start.OutwardTangent, Vector2.UnitX);
            Vector2 cross = new(-outward.Y, outward.X);
            return ([start.Anchor, start.Anchor + (outward + cross) * clearance, end.Anchor + (outward - cross) * clearance, end.Anchor], true);
        }

        return curve.Match<(Seq<Vector2> Points, bool Cubic)>(Some: interpolation => {
            using SKPathBuilder builder = new();
            interpolation.Edges(builder, [.. knots.Map(static point => (SKPoint)point)], Interpolation.Chords, closed: false);
            using SKPath path = builder.Detach();
            return (toSeq(path.Points.Select(static point => (Vector2)point)).Strict(), path.SegmentMasks is SKPathSegmentMask.Cubic);
        }, None: () => ([
            knots[0],
            .. knots.Zip(knots.Tail).Map((pair, index) => {
                (Vector2 a, Vector2 b) = pair;
                float reach = float.Max(clearance, Vector2.Distance(a, b) / 3f);
                Vector2 outward = index is 0 ? start.OutwardTangent : b - knots[index - 1];
                Vector2 inward = index == knots.Count - 2 ? end.OutwardTangent : a - knots[index + 2];
                return Seq(a + Normalized(outward, b - a) * reach, b + Normalized(inward, a - b) * reach, b);
            }).Flatten(),
        ], true));
    }

    private static Option<Seq<Vector2>> RightAngles(
        PortAnchor start, PortAnchor end, Seq<Vector2> relays, float clearance, bool freeEnd, Option<SpatialIndex<ObstacleBox>> obstacles, CancellationToken token) {
        Vector2 along = Cardinal(start.OutwardTangent, end.Anchor - start.Anchor);
        Vector2 back = Cardinal(end.OutwardTangent, -along);
        Vector2 a = Exit(start, along);
        Vector2 b = freeEnd ? end.Anchor : Exit(end, back);
        if (!OpenStub(start, a) || (!freeEnd && !OpenStub(end, b)))
            return None;

        if (a == b && start.Anchor == end.Anchor && relays.ForAll(relay => relay == start.Anchor)) {
            Vector2 cross = new(-along.Y, along.X);
            return Seq(cross, -cross).Map(side => Seq(start.Anchor, a, a + along * clearance, a + (along + side) * clearance, a + side * clearance, a, end.Anchor))
                .Find(line => Blockers(line.Tail.Init).IsEmpty);
        }

        Seq<Vector2> stops = [a, .. relays, b];
        return stops.Zip(stops.Tail).Map(static (leg, index) => (leg.First, leg.Second, index))
            .FoldM(Seq(start.Anchor, a), (line, leg) => Leg(leg.First, leg.Second, Dominant(leg.index is 0 ? along : leg.Second - leg.First))
                .Map(points => line + points.Tail)).As().Map(line => Clean(line.Add(end.Anchor)));

        Vector2 Exit(PortAnchor port, Vector2 outward) {
            PhysicalAxis axis = Dominant(outward);
            float sign = axis.Of(outward);
            SKRect point = SKRect.Create(port.Anchor, SKSize.Empty);
            float target = axis.Of(port.Anchor) + sign * clearance;
            float coordinate = obstacles.Map(index => index.Query(SKRect.Inflate(point, clearance, clearance))
                .Filter(box => box.Owner == port.Obstacle && Padded(box).Contains(point))
                .Fold(target, (reach, box) => {
                    SKRect padded = Padded(box);
                    return sign > 0f ? float.Max(reach, axis.End(padded)) : float.Min(reach, axis.Of(padded.Location));
                })).IfNone(target);
            return axis.With(port.Anchor, coordinate);
        }

        bool OpenStub(PortAnchor port, Vector2 exit)
            => Obstructions(Span(port.Anchor, exit)).ForAll(box =>
                box.Owner == port.Obstacle && box.Bounds.Standardized.Contains(SKRect.Create(port.Anchor, SKSize.Empty)));

        SKRect Padded(ObstacleBox obstacle) => SKRect.Inflate(obstacle.Bounds.Standardized, clearance, clearance);

        Seq<ObstacleBox> Obstructions(SKRect region) => obstacles.Map(index =>
            index.Query(SKRect.Inflate(region, clearance, clearance)).Filter(box => Padded(box) is var padded
                && padded.IntersectsWith(region) && !(freeEnd && padded.Contains(end.Anchor)))).IfNone([]);

        HashSet<SKRect> Blockers(Seq<Vector2> line)
            => toHashSet(line.Zip(line.Tail).Bind(segment => Obstructions(Span(segment.First, segment.Second))).Map(Padded));

        Option<Seq<Vector2>> Leg(Vector2 from, Vector2 to, PhysicalAxis axis) {
            float middle = float.Lerp(axis.Of(from), axis.Of(to), 0.5f);
            Seq<Vector2> direct = [from, axis.With(from, middle), axis.With(to, middle), to];
            if (obstacles.IsSome && from.X != to.X && from.Y != to.Y) {
                Option<Seq<Vector2>> corner = Seq(axis, axis.Cross).Map(along => Seq(from, along.With(from, along.Of(to)), to))
                    .Find(line => Blockers(line).IsEmpty);
                if (corner.IsSome)
                    return corner;
            }

            HashSet<SKRect> walls = Blockers(direct);
            while (!walls.IsEmpty) {
                token.ThrowIfCancellationRequested();
                Option<Seq<Vector2>> searched = Around(from, to, axis, walls, clearance, token);
                if (searched.IsNone)
                    return None;
                HashSet<SKRect> more = Blockers(searched.IfNone([])) - walls;
                if (more.IsEmpty)
                    return searched;
                walls = walls.Union(more);
            }

            return direct;
        }
    }

    private static Option<Seq<Vector2>> Around(
        Vector2 from, Vector2 to, PhysicalAxis first, HashSet<SKRect> walls, float bendCost, CancellationToken token) {
        Seq<SKRect> solids = toSeq(walls);
        float[] xs = [.. solids.Bind(static box => Seq(box.Left, box.Right)).Add(from.X).Add(to.X).Distinct().Order()];
        float[] ys = [.. solids.Bind(static box => Seq(box.Top, box.Bottom)).Add(from.Y).Add(to.Y).Distinct().Order()];
        SpatialIndex<SKRect> index = SpatialIndex.Of(solids.Map(static box => (box, box)));
        bool Clear(SKRect region) => !index.Query(region).Exists(region.IntersectsWith);
        Vector2 At(GridState state) => new(xs[state.X], ys[state.Y]);
        GridState start = new(System.Array.BinarySearch(xs, from.X), System.Array.BinarySearch(ys, from.Y), first);
        GridState goal = new(System.Array.BinarySearch(xs, to.X), System.Array.BinarySearch(ys, to.Y), Dominant(to - from));
        AdjacencyGraph<GridState, SEquatableEdge<GridState>> graph = (
            from x in Enumerable.Range(0, xs.Length)
            from y in Enumerable.Range(0, ys.Length)
            where Clear(SKRect.Create(xs[x], ys[y], 0f, 0f))
            from axis in PhysicalAxis.Items
            select new GridState(x, y, axis)).ToAdjacencyGraph(state => Neighbors(state), allowParallelEdges: false);
        return graph.ShortestPath(start, goal,
            edge => edge.Source.Along == edge.Target.Along ? Distance(At(edge.Source), At(edge.Target)) : bendCost,
            state => Distance(At(state), to), token).Map<Seq<Vector2>>(found => [from, .. found.Path.Map(edge => At(edge.Target))]);

        Seq<SEquatableEdge<GridState>> Neighbors(GridState state) {
            token.ThrowIfCancellationRequested();
            return [
                new(state, state with { Along = state.Along.Cross }),
                .. from offset in Seq(-1, 1)
                   let target = state.Along == PhysicalAxis.Horizontal ? state with { X = state.X + offset } : state with { Y = state.Y + offset }
                   where target.X >= 0 && target.X < xs.Length && target.Y >= 0 && target.Y < ys.Length && Clear(Span(At(state), At(target)))
                   select new SEquatableEdge<GridState>(state, target),
            ];
        }

        static double Distance(Vector2 a, Vector2 b) => double.Abs((double)a.X - b.X) + double.Abs((double)a.Y - b.Y);
    }

    private static Seq<Vector2> Clean(Seq<Vector2> points)
        => points.Fold(Seq<Vector2>(), static (line, point) => line switch {
            [.., var last] when last == point => line,
            [.., var before, var last] when ((before.X == last.X && last.X == point.X) || (before.Y == last.Y && last.Y == point.Y))
                && Vector2.Dot(last - before, point - last) > 0f => line.Init.Add(point),
            _ => line.Add(point),
        });

    // --- [GEOMETRY]

    private static SKRect Span(Vector2 a, Vector2 b) => new SKRect(a.X, a.Y, b.X, b.Y).Standardized;

    private static PhysicalAxis Dominant(Vector2 direction)
        => float.Abs(direction.X) >= float.Abs(direction.Y) ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;

    private static Vector2 Cardinal(Vector2 candidate, Vector2 fallback) {
        Vector2 direction = Normalized(candidate, fallback);
        PhysicalAxis axis = Dominant(direction);
        return axis.With(Vector2.Zero, float.CopySign(1f, axis.Of(direction)));
    }

    private static Vector2 Normalized(Vector2 candidate, Vector2 fallback)
        => Vector2.Normalize(candidate.LengthSquared() is > 0f and < float.PositiveInfinity ? candidate
            : fallback.LengthSquared() is > 0f and < float.PositiveInfinity ? fallback : Vector2.UnitX);
}
