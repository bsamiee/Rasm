using System.Numerics;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.OverlayNG;
using NetTopologySuite.Triangulate;
using Rasm.Skia.Editing;
using SkiaSharp;

namespace Rasm.Skia.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Meshes {
    public static Network Triangulated(PlotFrame frame, Seq<Vector2> sites) {
        Coordinate[] sited = [.. Sited(frame, sites).Map(static site => site.At)];
        DelaunayTriangulationBuilder mesh = new();
        mesh.SetSites(sited);
        return new Network(Meshed(frame, sited, mesh.GetTriangles), Meshed(frame, sited, mesh.GetEdges)) {
            Hull = new ConvexHull(sited, GeometryFactory.Default).GetConvexHull().Paths.Head.Bind(frame.Valued),
        };
    }

    public static Seq<Arranged> Voronoi(PlotFrame frame, Seq<Vector2> sites) {
        SKRect box = frame.Box;
        return (box is { Width: > 0f, Height: > 0f } ? Sited(frame, sites) : []) switch {
            [] => [],
            [var sole] => Arranged.Rectangle(frame, new Key.Ordinal((uint)sole.Index), box.Width * box.Height, box).ToSeq(),
            var sited => Clipped(sited),
        };

        Seq<Arranged> Clipped(Seq<(Coordinate At, int Index)> sited) {
            Coordinate[] placed = [.. sited.Map(static site => site.At)];
            Envelope bounds = new(box.Left, box.Right, box.Top, box.Bottom);
            Envelope extent = DelaunayTriangulationBuilder.Envelope(placed);
            extent.ExpandToInclude(bounds);
            RingClipper clipper = new(bounds);
            HashMap<Coordinate, int> owners = toHashMap(sited);
            VoronoiDiagramBuilder diagram = new() { ClipEnvelope = extent };
            diagram.SetSites(placed);
            return toSeq(diagram.GetSubdivision().GetVoronoiDiagram(GeometryFactory.Default).Geometries.OfType<Polygon>())
                .Choose(cell => cell.UserData is Coordinate at
                    ? owners.Find(at).Bind(owner => clipper.Clip(cell.Shell.Coordinates) switch {
                        [_, _, _, _, ..] ring => Celled(frame, (uint)owner, cell.Factory.CreatePolygon(ring)),
                        _ => None,
                    })
                    : None).Strict();
        }
    }

    private static Seq<(Coordinate At, int Index)> Sited(PlotFrame frame, Seq<Vector2> sites)
        => toSeq(frame.Placed(sites).Select(static (at, index) => (At: at, Index: index)).Where(static site => Figure.Placeable(site.At))
            .DistinctBy(static site => site.At).Select(static site => (At: new Coordinate(site.At.X, site.At.Y), site.Index))).Strict();

    private static Seq<Arranged> Meshed(PlotFrame frame, Coordinate[] sites, Func<GeometryFactory, GeometryCollection> mesh)
        => sites switch {
            [_, _, ..] => toSeq(mesh(GeometryFactory.Default).Geometries).Choose((index, cell) => Celled(frame, (uint)index, cell)).Strict(),
            _ => [],
        };

    private static Option<Arranged> Celled(PlotFrame frame, uint key, Geometry cell)
        => cell.Paths.Head.Bind(path => {
            Point center = cell.Centroid;
            return Arranged.Outlined(frame, new Key.Ordinal(key), (float)(cell is Polygon ? cell.Area : cell.Length), new SKPoint((float)center.X, (float)center.Y), path);
        });
}
