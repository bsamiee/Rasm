using System.Numerics;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.OverlayNG;
using NetTopologySuite.Triangulate;
using Rasm.UI.Editing;
using SkiaSharp;

namespace Rasm.UI.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Meshes {
    public static Network Triangulated(PlotFrame frame, Seq<Vector2> sites) {
        Coordinate[] sited = [.. Sited(frame, sites).Map(static site => site.At)];
        DelaunayTriangulationBuilder mesh = new();
        mesh.SetSites(sited);
        return new Network(Meshed(frame, sited, mesh.GetTriangles), Meshed(frame, sited, mesh.GetEdges)) {
            Hull = new ConvexHull(sited, GeometryFactory.Default).GetConvexHull().Paths.Head.Bind(path => Valued(frame, path)),
        };
    }

    public static Seq<Arranged> Voronoi(PlotFrame frame, Seq<Vector2> sites) {
        Seq<(Coordinate At, int Index)> sited = Sited(frame, sites);
        SKRect box = frame.Box;
        RingClipper clipper = new(new Envelope(box.Left, box.Right, box.Top, box.Bottom));
        HashMap<Coordinate, int> owners = toHashMap(sited);
        VoronoiDiagramBuilder diagram = new() {
            ClipEnvelope = GeometryFactory.Default.CreateMultiPointFromCoords([.. sited.Map(static site => site.At), new(box.Left, box.Top), new(box.Right, box.Bottom)]).EnvelopeInternal,
        };
        diagram.SetSites([.. sited.Map(static site => site.At)]);
        return toSeq(diagram.GetDiagram(GeometryFactory.Default).Geometries.OfType<Polygon>())
            .Map(cell => (Owner: owners.Find((Coordinate)cell.UserData), Ring: clipper.Clip(cell.Shell.Coordinates)))
            .Filter(static cell => cell.Ring.Length > 3)
            .Choose(cell => cell.Owner.Bind(owner => Celled(frame, (uint)owner, GeometryFactory.Default.CreatePolygon(cell.Ring)))).Strict();
    }

    private static Seq<(Coordinate At, int Index)> Sited(PlotFrame frame, Seq<Vector2> sites)
        => toSeq(frame.Placed(sites).Select(static (at, index) => (At: at, Index: index)).Where(static site => float.IsFinite(site.At.X) && float.IsFinite(site.At.Y))
            .DistinctBy(static site => site.At).Select(static site => (At: site.At.Coordinate, site.Index))).Strict();

    private static Seq<Arranged> Meshed(PlotFrame frame, Coordinate[] sites, Func<GeometryFactory, GeometryCollection> mesh)
        => sites switch {
            [_, _, ..] => toSeq(mesh(GeometryFactory.Default).Geometries).Choose((index, cell) => Celled(frame, (uint)index, cell)).Strict(),
            _ => [],
        };

    private static Option<Arranged> Celled(PlotFrame frame, uint key, Geometry cell)
        => from center in frame.Valued(new SKPoint((float)cell.Centroid.X, (float)cell.Centroid.Y))
           from path in cell.Paths.Head.Bind(path => Valued(frame, path))
           select new Arranged(new Key.Ordinal(key), center, (float)(cell switch { Polygon => cell.Area, _ => cell.Length }), path);

    private static Option<Figure.Path> Valued(PlotFrame frame, Figure.Path path)
        => frame.Valued([.. path.Vertices.Map(static at => (SKPoint)at)]).Map(values => path with { Vertices = toSeq(values) });
}
