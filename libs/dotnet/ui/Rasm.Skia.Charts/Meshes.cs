using System.Numerics;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.OverlayNG;
using NetTopologySuite.Triangulate;
using Rasm.Editing;
using Rasm.Skia.Figures;
using SkiaSharp;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class TriangulationPart {
    public static readonly TriangulationPart Triangles = new(static mesh => mesh.GetTriangles(GeometryFactory.Default));
    public static readonly TriangulationPart Edges = new(static mesh => mesh.GetEdges(GeometryFactory.Default));
    public static readonly TriangulationPart Hull = new(static mesh => new ConvexHull(mesh.GetEdges(GeometryFactory.Default)).GetConvexHull());

    internal Seq<Observation> Placed(PlotFrame frame, Seq<Vector2> sites) {
        Coordinate[] placed = [.. Meshes.Sited(frame, sites).Map(static site => site.At)];
        DelaunayTriangulationBuilder mesh = new();
        mesh.SetSites(placed);
        return placed.Length < 2 ? [] : Of(mesh) switch {
            GeometryCollection cells => toSeq(cells.Geometries).Choose((index, cell) => Meshes.Celled(frame, (uint)index, cell)).Strict(),
            var hull => Meshes.Celled(frame, 0u, hull).ToSeq(),
        };
    }

    [UseDelegateFromConstructor]
    private partial NetTopologySuite.Geometries.Geometry Of(DelaunayTriangulationBuilder mesh);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Meshes {
    internal static Seq<Observation> Voronoi(PlotFrame frame, Seq<Vector2> sites) {
        SKRect box = frame.Box;
        return (box is { Width: > 0f, Height: > 0f } ? Sited(frame, sites) : []) switch {
            [] => [],
            [var sole] => Observation.Rectangle(frame, new Key.Ordinal((uint)sole.Index), box.Width * box.Height, box).ToSeq(),
            var sited => Clipped(sited),
        };

        Seq<Observation> Clipped(Seq<(Coordinate At, int Index)> sited) {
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

    internal static Seq<(Coordinate At, int Index)> Sited(PlotFrame frame, Seq<Vector2> sites)
        => toSeq(frame.Placed(sites).Select(static (at, index) => (At: at, Index: index)).Where(static site => Figure.Placeable(site.At))
            .DistinctBy(static site => site.At).Select(static site => (At: new Coordinate(site.At.X, site.At.Y), site.Index))).Strict();

    internal static Option<Observation> Celled(PlotFrame frame, uint key, NetTopologySuite.Geometries.Geometry cell)
        => Figure.Path.Of(cell).Head.Bind(path => {
            Point center = cell.Centroid;
            return Observation.Outlined(frame, new Key.Ordinal(key), (float)(cell is Polygon ? cell.Area : cell.Length), new SKPoint((float)center.X, (float)center.Y), path);
        });
}
