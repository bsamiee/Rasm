using System.Numerics;
using DelaunatorSharp;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.OverlayNG;
using Rasm.UI.Editing;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Meshes {
    private const double Enclosure = 2d;

    public static Network Triangulated(PlotFrame frame, Seq<Vector2> sites) {
        SKPoint[] framed = [.. Sited(frame, sites).Select(static site => site.At).OrderBy(static at => at.X).ThenBy(static at => at.Y)];
        Option<Delaunator> mesh = Some(framed).Filter(static corners => System.Array.Exists(corners, at => Orientation.Index(corners[0].Coordinate, corners[^1].Coordinate, at.Coordinate) is not OrientationIndex.Collinear))
            .Map(static corners => new Delaunator(System.Array.ConvertAll(corners, static IPoint (at) => new DelaunatorSharp.Point(at.X, at.Y))));
        Seq<SKPoint[]> edges = mesh.Match(
            Some: held => toSeq(held.Halfedges.Index()).Filter(static half => half.Item < half.Index).Map(half => (SKPoint[])[framed[held.Triangles[half.Index]], framed[held.Triangles[half.Index % 3 is 2 ? half.Index - 2 : half.Index + 1]]]),
            None: () => toSeq(framed.Window(2)).Map(static pair => pair.ToArray()));
        return new Network(
            toSeq(mesh.Map(static held => held.Triangles).IfNone([]).Chunk(3)).Map(corners => System.Array.ConvertAll(corners, corner => (Vector2)framed[corner])).Choose((index, ring) =>
                Celled(frame, (uint)index, System.Array.ConvertAll(ring, static at => (SKPoint)at), (ring[0] + ring[1] + ring[2]) / 3f, MathF.Abs(Vector2.Cross(ring[1] - ring[0], ring[2] - ring[0])) / 2f)).Strict(),
            edges.Choose((index, edge) => frame.Valued(edge).Map(static values => toSeq(values)).Map(line => new Arranged(new Key.Ordinal((uint)index), Vector2.Lerp(line[0], line[1], 0.5f), SKPoint.Distance(edge[0], edge[1]), new Figure.Path(line)))).Strict()) {
            Hull = from outline in Some(mesh.Match(Some: held => System.Array.ConvertAll(held.Hull, corner => framed[corner]), None: () => [.. framed.Take(1), .. framed.Skip(1).TakeLast(1)]))
                   where outline.Length > 1
                   from corners in frame.Valued(outline).Map(static values => toSeq(values))
                   select new Figure.Path(corners) { Closed = mesh.IsSome },
        };
    }

    public static Seq<Arranged> Voronoi(PlotFrame frame, Seq<Vector2> sites) {
        (SKPoint At, int Index)[] framed = Sited(frame, sites);
        SKRect box = frame.Box;
        SKRect around = framed.Aggregate(box, static (held, site) => SKRect.Union(held, new SKRect(site.At.X, site.At.Y, site.At.X, site.At.Y)));
        double apart = Enclosure * Math.Max(1d, double.Hypot(around.Width, around.Height));
        Delaunator mesh = new([
            .. framed.Select(static IPoint (site) => new DelaunatorSharp.Point(site.At.X, site.At.Y)),
            .. from x in Seq(around.MidX - apart, around.MidX + apart) from y in Seq(around.MidY - apart, around.MidY + apart) select (IPoint)new DelaunatorSharp.Point(x, y),
        ]);
        RingClipper clipper = new(new Envelope(box.Left, box.Right, box.Top, box.Bottom));
        return toSeq(mesh.GetVoronoiCellsBasedOnCircumcenters()).Filter(cell => cell.Index < framed.Length)
            .Map(cell => (framed[cell.Index].Index, Ring: clipper.Clip([.. cell.Points.Append(cell.Points[0]).Select(static at => new Coordinate(at.X, at.Y))])))
            .Filter(static cell => cell.Ring.Length > 3)
            .Choose(cell => {
                Polygon polygon = GeometryFactory.Default.CreatePolygon(cell.Ring);
                return Celled(frame, (uint)cell.Index, [.. polygon.ExteriorRing.Vertices], new Vector2((float)polygon.Centroid.X, (float)polygon.Centroid.Y), (float)polygon.Area);
            }).Strict();
    }

    private static (SKPoint At, int Index)[] Sited(PlotFrame frame, Seq<Vector2> sites)
        => [.. frame.Placed(sites).Select(static (at, index) => (At: at, Index: index)).Where(static site => float.IsFinite(site.At.X) && float.IsFinite(site.At.Y)).DistinctBy(static site => site.At)];

    private static Option<Arranged> Celled(PlotFrame frame, uint key, SKPoint[] ring, Vector2 centroid, float area)
        => from center in frame.Valued((SKPoint)centroid) from corners in frame.Valued(ring).Map(static values => toSeq(values)) select new Arranged(new Key.Ordinal(key), center, area, new Figure.Path(corners) { Closed = true });
}
