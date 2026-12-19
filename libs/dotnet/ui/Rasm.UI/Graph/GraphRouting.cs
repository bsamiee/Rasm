using System.Collections.Generic;
using System.Numerics;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using SkiaSharp;

namespace Rasm.UI.Graph;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PortAnchor(Socket Socket, Port Port, PortDirection Direction, Vector2 Anchor, Vector2 OutwardTangent, Vector2 Unit);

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

        public Seq<Vector2> Polyline(int samplesPerSpan = 16) {
            if (!IsCubic || Points.Count < 4)
                return Points;
            int samples = int.Max(2, samplesPerSpan);
            int spans = (Points.Count - 1) / 3;
            Seq<Vector2> result = [Points[0]];
            for (int span = 0; span < spans; span++) {
                Vector2 p0 = Points[span * 3];
                Vector2 c1 = Points[span * 3 + 1];
                Vector2 c2 = Points[span * 3 + 2];
                Vector2 p3 = Points[span * 3 + 3];
                for (int step = 1; step <= samples; step++) {
                    float t = step / (float)samples;
                    float u = 1f - t;
                    result = result.Add(u * u * u * p0 + 3f * u * u * t * c1 + 3f * u * t * t * c2 + t * t * t * p3);
                }
            }

            return result.Strict();
        }

        public float DistanceTo(Vector2 point) {
            if (!Figure.Placeable(point))
                return float.PositiveInfinity;
            Seq<Vector2> sampled = Polyline(12);
            if (sampled.Count is 0)
                return float.PositiveInfinity;
            if (sampled.Count is 1)
                return Vector2.Distance(sampled[0], point);

            float bestSq = float.PositiveInfinity;
            for (int index = 1; index < sampled.Count; index++)
                bestSq = float.Min(bestSq, GraphRouter.SegmentDistanceSquared(sampled[index - 1], sampled[index], point));

            return MathF.Sqrt(bestSq);
        }

        public bool Hits(Vector2 point, float slop) {
            if (!Figure.Placeable(point) || !float.IsFinite(slop) || slop < 0f)
                return false;
            float reach = float.Max(0f, HitWidth) * 0.5f + slop;
            return SKRect.Inflate(Bounds, reach, reach).Contains(point.X, point.Y) && DistanceTo(point) <= reach;
        }

        public Figure.Path ToFigure(int samplesPerSpan = 16) => new(Polyline(samplesPerSpan));
    }

    public sealed record NoRoute(Key WireId, Socket From, Socket To, UIReason Reason) : RoutedWire(WireId, From, To);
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
            .IfNone(() => new RoutedWire.NoRoute(wire.Identity, wire.From, wire.To, UIReason.Missing))));

    public static RoutedWire RouteOne(
        Wire wire,
        PortAnchor start,
        PortAnchor end,
        SpatialIndex<ObstacleBox> obstacles,
        RouteMode defaultMode,
        float defaultClearance,
        float defaultHitWidth) {
        RouteMode mode = wire.Routing.IfNone(defaultMode);
        float clearance = float.IsFinite(wire.Clearance) && wire.Clearance > 0f ? wire.Clearance : float.Max(1f, defaultClearance);
        float hitWidth = float.IsFinite(wire.HitWidth) && wire.HitWidth > 0f ? wire.HitWidth : float.Max(1f, defaultHitWidth);
        return RouteWaypoints(wire.Identity, start.Socket, end.Socket, start.Anchor, start.OutwardTangent, end.Anchor, end.OutwardTangent,
            wire.Relays, obstacles, mode, clearance, hitWidth);
    }

    public static RoutedWire RoutePreview(
        Key previewId,
        PortAnchor start,
        Vector2 pointer,
        Option<PortAnchor> snapTarget,
        SpatialIndex<ObstacleBox> obstacles,
        RouteMode mode,
        float clearance,
        float hitWidth) {
        if (!Figure.Placeable(pointer))
            return new RoutedWire.NoRoute(previewId, start.Socket, snapTarget.Map(static target => target.Socket).IfNone(start.Socket), UIReason.Range);

        Vector2 endPoint = snapTarget.Map(static target => target.Anchor).IfNone(pointer);
        Vector2 endTangent = snapTarget.Map(static target => target.OutwardTangent).IfNone(() => {
            Vector2 delta = start.Anchor - pointer;
            return delta.LengthSquared() > 1e-6f ? Vector2.Normalize(delta) : -start.OutwardTangent;
        });
        Socket targetSocket = snapTarget.Map(static target => target.Socket).IfNone(start.Socket);
        return RouteWaypoints(previewId, start.Socket, targetSocket, start.Anchor, start.OutwardTangent, endPoint, endTangent,
            [], obstacles, mode, float.Max(1f, clearance), float.Max(1f, hitWidth));
    }

    public static RoutedWire.Routed Cubic(
        Key wireId,
        Socket from,
        Socket to,
        Vector2 start,
        Vector2 startTangent,
        Vector2 end,
        Vector2 endTangent,
        Seq<Vector2> relays,
        float clearance,
        float hitWidth) {
        Seq<Vector2> waypoints = start.Cons(relays.Filter(Figure.Placeable)).Add(end).Strict();
        Seq<Vector2> controls = [waypoints[0]];
        for (int index = 0; index < waypoints.Count - 1; index++) {
            Vector2 a = waypoints[index];
            Vector2 b = waypoints[index + 1];
            float span = Vector2.Distance(a, b);
            float handle = float.Max(clearance, span * 0.42f);
            Vector2 tA = index is 0
                ? Normalized(startTangent, b - a)
                : Normalized(waypoints[index + 1] - waypoints[index - 1], b - a);
            Vector2 tB = index == waypoints.Count - 2
                ? Normalized(endTangent, a - b)
                : Normalized(waypoints[index] - waypoints[index + 2], a - b);
            controls = controls.Add(a + tA * handle).Add(b + tB * handle).Add(b);
        }

        Seq<Vector2> strictControls = controls.Strict();
        SKRect bounds = BoundsOf(strictControls);
        Option<Vector2> labelAt = MidpointOf(strictControls, isCubic: true);
        return new RoutedWire.Routed(wireId, from, to, strictControls, startTangent, endTangent, IsCubic: true, bounds, hitWidth, labelAt);
    }

    public static RoutedWire.Routed Orthogonal(
        Key wireId,
        Socket from,
        Socket to,
        Vector2 start,
        Vector2 startTangent,
        Vector2 end,
        Vector2 endTangent,
        Seq<Vector2> relays,
        float clearance,
        float hitWidth) {
        Vector2 startStub = start + Normalized(startTangent, end - start) * clearance;
        Vector2 endStub = end + Normalized(endTangent, start - end) * clearance;
        Seq<Vector2> inner = startStub.Cons(relays.Filter(Figure.Placeable)).Add(endStub).Strict();
        Seq<Vector2> raw = [start, startStub];
        for (int index = 0; index < inner.Count - 1; index++) {
            Vector2 a = inner[index];
            Vector2 b = inner[index + 1];
            bool horizontalFirst = index is 0
                ? MathF.Abs(startTangent.X) >= MathF.Abs(startTangent.Y)
                : MathF.Abs(b.X - a.X) >= MathF.Abs(b.Y - a.Y);
            if (horizontalFirst) {
                float midX = (a.X + b.X) * 0.5f;
                raw = raw.Add(new Vector2(midX, a.Y)).Add(new Vector2(midX, b.Y)).Add(b);
            } else {
                float midY = (a.Y + b.Y) * 0.5f;
                raw = raw.Add(new Vector2(a.X, midY)).Add(new Vector2(b.X, midY)).Add(b);
            }
        }

        Seq<Vector2> simplified = Simplify(raw.Add(end));
        return new RoutedWire.Routed(wireId, from, to, simplified, startTangent, endTangent, IsCubic: false, BoundsOf(simplified), hitWidth, MidpointOf(simplified, isCubic: false));
    }

    public static RoutedWire ObstacleAvoiding(
        Key wireId,
        Socket from,
        Socket to,
        Vector2 start,
        Vector2 startTangent,
        Vector2 end,
        Vector2 endTangent,
        Seq<Vector2> relays,
        SpatialIndex<ObstacleBox> obstacles,
        float clearance,
        float hitWidth) {
        Vector2 startStub = start + Normalized(startTangent, end - start) * clearance;
        Vector2 endStub = end + Normalized(endTangent, start - end) * clearance;
        Seq<Vector2> stops = startStub.Cons(relays.Filter(Figure.Placeable)).Add(endStub).Strict();
        Seq<Vector2> path = [start];
        for (int index = 0; index < stops.Count - 1; index++) {
            Option<Seq<Vector2>> leg = RouteLeg(stops[index], stops[index + 1]);
            if (leg.IsNone)
                return new RoutedWire.NoRoute(wireId, from, to, UIReason.Unfit);
            path = leg.Match(Some: points => path + points, None: () => path);
        }

        Seq<Vector2> simplified = Simplify(path.Add(end));
        return new RoutedWire.Routed(wireId, from, to, simplified, startTangent, endTangent, IsCubic: false, BoundsOf(simplified), hitWidth, MidpointOf(simplified, isCubic: false));

        Option<Seq<Vector2>> RouteLeg(Vector2 legStart, Vector2 legEnd) {
            float margin = float.Max(clearance * 3f, Vector2.Distance(legStart, legEnd) * 0.5f);
            SKRect corridor = SKRect.Inflate(new SKRect(legStart.X, legStart.Y, legEnd.X, legEnd.Y).Standardized, margin, margin);
            float inset = clearance * 0.25f;
            Seq<SKRect> solids = obstacles.Query(corridor)
                .Choose(held => {
                    SKRect inflated = SKRect.Inflate(held.Bounds.Standardized, inset, inset);
                    bool hostEndpoint = (held.Owner == from.Node || held.Owner == to.Node)
                        && (inflated.Contains(legStart.X, legStart.Y) || inflated.Contains(legEnd.X, legEnd.Y));
                    return hostEndpoint ? Option<SKRect>.None : inflated;
                }).Strict();

            if (solids.Exists(box => box.Contains(legStart.X, legStart.Y) || box.Contains(legEnd.X, legEnd.Y)))
                return None;

            float[] xs = Deduplicated([legStart.X, legEnd.X, (legStart.X + legEnd.X) * 0.5f,
                .. solids.Bind(box => Seq(box.Left - clearance, box.Right + clearance))]);
            float[] ys = Deduplicated([legStart.Y, legEnd.Y, (legStart.Y + legEnd.Y) * 0.5f,
                .. solids.Bind(box => Seq(box.Top - clearance, box.Bottom + clearance))]);

            int sx = NearestCoordinate(xs, legStart.X);
            int sy = NearestCoordinate(ys, legStart.Y);
            int ex = NearestCoordinate(xs, legEnd.X);
            int ey = NearestCoordinate(ys, legEnd.Y);

            AdjacencyGraph<GridState, SEquatableEdge<GridState>> graph = new(allowParallelEdges: false);
            for (int ix = 0; ix < xs.Length; ix++) {
                for (int iy = 0; iy < ys.Length; iy++) {
                    SKPoint pt = new(xs[ix], ys[iy]);
                    if (solids.Exists(box => box.Contains(pt)))
                        continue;

                    GridState h = new(ix, iy, 0);
                    GridState v = new(ix, iy, 1);
                    _ = graph.AddVertex(h);
                    _ = graph.AddVertex(v);
                    _ = graph.AddEdge(new SEquatableEdge<GridState>(h, v));
                    _ = graph.AddEdge(new SEquatableEdge<GridState>(v, h));
                }
            }

            for (int ix = 0; ix < xs.Length; ix++) {
                for (int iy = 0; iy < ys.Length; iy++) {
                    if (ix + 1 < xs.Length && SegmentClear(xs[ix], ys[iy], xs[ix + 1], ys[iy], solids)) {
                        GridState a = new(ix, iy, 0);
                        GridState b = new(ix + 1, iy, 0);
                        if (graph.ContainsVertex(a) && graph.ContainsVertex(b)) {
                            _ = graph.AddEdge(new SEquatableEdge<GridState>(a, b));
                            _ = graph.AddEdge(new SEquatableEdge<GridState>(b, a));
                        }
                    }

                    if (iy + 1 < ys.Length && SegmentClear(xs[ix], ys[iy], xs[ix], ys[iy + 1], solids)) {
                        GridState a = new(ix, iy, 1);
                        GridState b = new(ix, iy + 1, 1);
                        if (graph.ContainsVertex(a) && graph.ContainsVertex(b)) {
                            _ = graph.AddEdge(new SEquatableEdge<GridState>(a, b));
                            _ = graph.AddEdge(new SEquatableEdge<GridState>(b, a));
                        }
                    }
                }
            }

            GridState root = new(sx, sy, MathF.Abs(legEnd.X - legStart.X) >= MathF.Abs(legEnd.Y - legStart.Y) ? 0 : 1);
            if (!graph.ContainsVertex(root))
                return None;

            double EdgeWeight(SEquatableEdge<GridState> edge)
                => edge.Source.Dir != edge.Target.Dir
                    ? BendPenalty + TieScale * (edge.Target.X + 0.001d * edge.Target.Y + 0.0001d * edge.Target.Dir)
                    : Math.Abs(xs[edge.Target.X] - xs[edge.Source.X]) + Math.Abs(ys[edge.Target.Y] - ys[edge.Source.Y])
                        + TieScale * (edge.Target.X + 0.001d * edge.Target.Y);

            double Heuristic(GridState state) => Math.Abs(xs[state.X] - legEnd.X) + Math.Abs(ys[state.Y] - legEnd.Y);

            TryFunc<GridState, IEnumerable<SEquatableEdge<GridState>>> search = graph.ShortestPathsAStar(EdgeWeight, Heuristic, root);
            GridState goalH = new(ex, ey, 0);
            GridState goalV = new(ex, ey, 1);
            Option<(double Cost, Seq<Vector2> Points)> best = None;

            foreach (GridState goal in Seq(goalH, goalV)) {
                if (graph.ContainsVertex(goal) && search(goal, out IEnumerable<SEquatableEdge<GridState>>? edges) && edges is not null) {
                    Seq<SEquatableEdge<GridState>> list = toSeq(edges).Strict();
                    double cost = list.Sum(EdgeWeight);
                    Seq<Vector2> pts = new Vector2(xs[root.X], ys[root.Y]).Cons(list.Map(edge => new Vector2(xs[edge.Target.X], ys[edge.Target.Y]))).Strict();
                    if (best.ForAll(held => cost < held.Cost))
                        best = (cost, pts);
                }
            }

            return best.Map(static held => held.Points);
        }
    }

    internal static float SegmentDistanceSquared(Vector2 a, Vector2 b, Vector2 p) {
        Vector2 ab = b - a;
        float lenSq = ab.LengthSquared();
        float t = lenSq > 0f ? float.Clamp(Vector2.Dot(p - a, ab) / lenSq, 0f, 1f) : 0f;
        return Vector2.DistanceSquared(a + t * ab, p);
    }

    private static RoutedWire RouteWaypoints(
        Key wireId,
        Socket from,
        Socket to,
        Vector2 start,
        Vector2 startTangent,
        Vector2 end,
        Vector2 endTangent,
        Seq<Vector2> relays,
        SpatialIndex<ObstacleBox> obstacles,
        RouteMode mode,
        float clearance,
        float hitWidth)
        => !Figure.Placeable(start) || !Figure.Placeable(end)
            ? new RoutedWire.NoRoute(wireId, from, to, UIReason.Range)
            : mode.Switch(
                (WireId: wireId, From: from, To: to, Start: start, StartT: startTangent, End: end, EndT: endTangent, Relays: relays, Obstacles: obstacles, Clearance: clearance, HitWidth: hitWidth),
                cubic: static held => Cubic(held.WireId, held.From, held.To, held.Start, held.StartT, held.End, held.EndT, held.Relays, held.Clearance, held.HitWidth),
                orthogonal: static held => Orthogonal(held.WireId, held.From, held.To, held.Start, held.StartT, held.End, held.EndT, held.Relays, held.Clearance, held.HitWidth),
                obstacleAvoiding: static held => ObstacleAvoiding(
                    held.WireId, held.From, held.To, held.Start, held.StartT, held.End, held.EndT,
                    held.Relays, held.Obstacles, held.Clearance, held.HitWidth));

    private static bool SegmentClear(float x0, float y0, float x1, float y1, Seq<SKRect> solids) {
        SKRect seg = new SKRect(x0, y0, x1, y1).Standardized;
        return !solids.Exists(box => seg.Right > box.Left && seg.Left < box.Right && seg.Bottom > box.Top && seg.Top < box.Bottom);
    }

    private static float[] Deduplicated(IEnumerable<float> raw) {
        float[] sorted = [.. raw.Where(float.IsFinite).Select(Samples.Canonical).Order()];
        if (sorted.Length is 0)
            return [];
        Seq<float> kept = [sorted[0]];
        for (int index = 1; index < sorted.Length; index++) {
            if (sorted[index] - kept[^1] > CoordinateTolerance)
                kept = kept.Add(sorted[index]);
        }

        return [.. kept];
    }

    private static int NearestCoordinate(float[] sorted, float target) {
        int rank = System.Array.BinarySearch(sorted, Samples.Canonical(target)) switch { < 0 and var past => ~past, var exact => exact };
        return rank switch {
            0 => 0,
            var at when at >= sorted.Length => sorted.Length - 1,
            var at => MathF.Abs(sorted[at - 1] - target) <= MathF.Abs(sorted[at] - target) ? at - 1 : at,
        };
    }

    private static Vector2 Normalized(Vector2 candidate, Vector2 fallback) {
        if (Figure.Placeable(candidate) && candidate.LengthSquared() > 1e-6f)
            return Vector2.Normalize(candidate);
        if (Figure.Placeable(fallback) && fallback.LengthSquared() > 1e-6f)
            return Vector2.Normalize(fallback);
        return Vector2.UnitX;
    }

    private static Seq<Vector2> Simplify(Seq<Vector2> points) {
        Seq<Vector2> deduped = [];
        foreach (Vector2 pt in points) {
            if (deduped.IsEmpty || Vector2.DistanceSquared(deduped[^1], pt) > CoordinateTolerance * CoordinateTolerance)
                deduped = deduped.Add(pt);
        }

        if (deduped.Count <= 2)
            return deduped.Strict();

        Seq<Vector2> simplified = [deduped[0]];
        for (int index = 1; index < deduped.Count - 1; index++) {
            Vector2 prev = simplified[^1];
            Vector2 curr = deduped[index];
            Vector2 next = deduped[index + 1];
            float cross = MathF.Abs((curr.X - prev.X) * (next.Y - curr.Y) - (curr.Y - prev.Y) * (next.X - curr.X));
            if (cross > CoordinateTolerance)
                simplified = simplified.Add(curr);
        }

        return simplified.Add(deduped[^1]).Strict();
    }

    private static SKRect BoundsOf(Seq<Vector2> points)
        => points.Head.Map(first => points.Tail.Fold(
            new SKRect(first.X, first.Y, first.X, first.Y),
            static (acc, pt) => new SKRect(float.Min(acc.Left, pt.X), float.Min(acc.Top, pt.Y), float.Max(acc.Right, pt.X), float.Max(acc.Bottom, pt.Y)))).IfNone(SKRect.Empty);

    private static Option<Vector2> MidpointOf(Seq<Vector2> points, bool isCubic) {
        if (points.IsEmpty)
            return None;
        if (isCubic && points.Count >= 4) {
            int spans = (points.Count - 1) / 3;
            int midSpan = spans / 2;
            Vector2 p0 = points[midSpan * 3];
            Vector2 c1 = points[midSpan * 3 + 1];
            Vector2 c2 = points[midSpan * 3 + 2];
            Vector2 p3 = points[midSpan * 3 + 3];
            return 0.125f * p0 + 0.375f * c1 + 0.375f * c2 + 0.125f * p3;
        }

        if (points.Count is 1)
            return points[0];
        float total = 0f;
        for (int index = 1; index < points.Count; index++)
            total += Vector2.Distance(points[index - 1], points[index]);
        float half = total * 0.5f;
        float walked = 0f;
        for (int index = 1; index < points.Count; index++) {
            float seg = Vector2.Distance(points[index - 1], points[index]);
            if (walked + seg >= half && seg > 0f)
                return Vector2.Lerp(points[index - 1], points[index], (half - walked) / seg);
            walked += seg;
        }

        return points[points.Count / 2];
    }

    private readonly record struct GridState(int X, int Y, int Dir);
}
