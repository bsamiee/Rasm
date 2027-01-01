using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Units;
using RectangleBinPacking;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AtlasMesh(Mesh Mesh, Seq<int> Faces, Seq<int> Charts, (int Width, int Height) Texels) : Shapes {
    public override Seq<GeometryBase> Geometry => [Mesh];
}

public sealed record SurfaceAtlas([property: Range(double.Epsilon, double.MaxValue)] double Texel) : IOperation<Mesh, AtlasMesh> {
    public Option<Seq<int>> Faces { get; init; }
    public Vector3d Up { get; init; } = Vector3d.ZAxis;

    [Range(0d, double.Pi, MaximumIsExclusive = true)] public double Crease { get; init; } = double.Pi / 6d;

    [Range(0, int.MaxValue)] public int Gutter { get; init; } = 4;

    public MeshUnwrapMethod Method { get; init; } = MeshUnwrapMethod.ARAP;
    public FreeRectChoiceHeuristic Packing { get; init; } = FreeRectChoiceHeuristic.RectBottomLeftRule;

    public IO<AtlasMesh> Run(Conditions conditions, Mesh mesh)
        => Operations.Detached(Seq(mesh), held =>
            (from sized in IO.lift(Fault.Unless(Texel is > 0d and < double.PositiveInfinity && Gutter >= 0, RhinoReason.OutOfRange, (Texel, Gutter)))
             from chosen in IO.lift(() => Faces.Traverse(stated => held[0].Within(ComponentIndexType.MeshFace, stated)).As())
             let points = held[0].Vertices.ToPoint3dArray()
             let triangles = held[0].Faces.SelectMany((face, index) => Split(points, face).Select(corners => (Source: index, Corners: corners))).ToArray()
             let wanted = chosen.Map(static faces => faces.ToFrozenSet())
             let laid = Enumerable.Range(0, triangles.Length).Where(index => wanted.ForAll(faces => faces.Contains(triangles[index].Source))).ToArray()
             from part in Scopes.Acquired(Calls.Of(() => Meshed(laid.SelectMany(index => triangles[index].Corners), vertex => points[vertex]).Mesh))
             from sheet in Scopes.Acquired(new Unfolding { Up = Up, Crease = Crease, RoundCorners = false }.Run(conditions, part))
             let pieces = sheet.Pieces.Index().ToLookup(static row => row.Item, static row => row.Index)
             from corners in Flattened(conditions.Tolerances, part, sheet, pieces)
             from packed in IO.lift(() => Packed(pieces, corners))
             let places = laid.Index().ToFrozenDictionary(static row => row.Item, static row => row.Index)
             from atlas in Calls.Of(() => Laid(held[0], points, triangles.SelectMany((triangle, index) => triangle.Corners.Select((vertex, at) =>
                 (Vertex: vertex, At: places.TryGetValue(index, out int place) ? (Point2f)packed.Corners[3 * place + at] : new Point2f(-1f, -1f))))))
             select new AtlasMesh(atlas, toSeq(triangles).Map(static triangle => triangle.Source).Strict(),
                 toSeq(Enumerable.Range(0, triangles.Length).Select(index => places.TryGetValue(index, out int place) ? sheet.Pieces[place] : -1)).Strict(), packed.Texels)).Bracket());

    private static IEnumerable<int[]> Split(Point3d[] points, MeshFace face)
        => (face.IsTriangle, points[face.A].DistanceToSquared(points[face.C]) <= points[face.B].DistanceToSquared(points[face.D])) switch {
            (true, _) => [[face.A, face.B, face.C]],
            (false, true) => [[face.A, face.B, face.C], [face.A, face.C, face.D]],
            (false, false) => [[face.A, face.B, face.D], [face.B, face.C, face.D]],
        };

    private static (Mesh Mesh, T[] Vertices) Meshed<T>(IEnumerable<T> corners, Func<T, Point3d> place) where T : notnull {
        T[] stated = [.. corners];
        T[] vertices = [.. stated.Distinct()];
        FrozenDictionary<T, int> numbers = vertices.Index().ToFrozenDictionary(static row => row.Item, static row => row.Index);
        Mesh mesh = new();
        mesh.Vertices.UseDoublePrecisionVertices = true;
        mesh.Vertices.AddVertices(vertices.Select(place));
        _ = mesh.Faces.AddFaces(stated.Chunk(3).Select(face => new MeshFace(numbers[face[0]], numbers[face[1]], numbers[face[2]])));
        return (mesh, vertices);
    }

    // --- [CHARTS]

    private IO<Point2d[]> Flattened(Tolerances tolerances, Mesh part, UnfoldedMesh sheet, ILookup<int, int> pieces)
        => Calls.Each(Curved(tolerances, part, sheet).Map(piece => pieces[piece].ToArray())
            .Map(faces => Unwrapped(part, faces, tolerances).Map(found => (Faces: faces, Corners: found))))
            .Map(unwrapped => Enumerable.Range(0, sheet.Flat.Vertices.Count)
                .Select(index => (Index: index, Point: new Point2d(sheet.Flat.Vertices.Point3dAt(index))))
                .Concat(unwrapped.Choose(static row => row.Corners.Map(found => (row.Faces, Corners: found)))
                    .SelectMany(static row => row.Corners.Select((point, index) => (Index: 3 * row.Faces[index / 3] + index % 3, Point: point))))
                .ToArrayByIndex(sheet.Flat.Vertices.Count, static row => row.Index, static row => row.Point));

    private Seq<int> Curved(Tolerances tolerances, Mesh part, UnfoldedMesh sheet) {
        Point3d[] points = part.Vertices.ToPoint3dArray();
        FrozenSet<int> rim = Enumerable.Range(0, part.TopologyEdges.Count)
            .Where(edge => part.TopologyEdges.GetConnectedFaces(edge) is not [var first, var second] || sheet.Pieces[first] != sheet.Pieces[second]
                || Conversions.Present(Vector3d.VectorAngle(sheet.Frames[first].ZAxis, sheet.Frames[second].ZAxis)).ForAll(angle => angle > Crease))
            .Select(part.TopologyEdges.GetTopologyVertices).SelectMany(static ends => Seq(ends.I, ends.J)).ToFrozenSet();
        return toSeq(part.Faces
            .SelectMany((face, index) => Enumerable.Range(0, 3).Select(at => {
                (Vector3d ahead, Vector3d behind) = (points[face[(at + 1) % 3]] - points[face[at]], points[face[(at + 2) % 3]] - points[face[at]]);
                return (Vertex: part.TopologyVertices.TopologyVertexIndex(face[at]), Piece: sheet.Pieces[index],
                    Angle: Vector3d.VectorAngle(ahead, behind), Shortest: double.Min(ahead.Length, behind.Length));
            }))
            .Where(corner => !rim.Contains(corner.Vertex))
            .GroupBy(static corner => (corner.Vertex, corner.Piece))
            .Select(around => (around.Key.Piece, Bend: double.Abs(double.Tau - around.Sum(static corner => corner.Angle)), Noise: tolerances.Absolute / around.Min(static corner => corner.Shortest)))
            .Where(static around => around.Bend > around.Noise)
            .GroupBy(static around => around.Piece, static around => around.Bend)
            .Where(piece => piece.Sum() > tolerances.Angle).Select(static piece => piece.Key)).Strict();
    }

    private IO<Option<Point2d[]>> Unwrapped(Mesh part, int[] faces, Tolerances tolerances)
        => (from piece in Scopes.Acquired(Calls.Of(() => Meshed(faces.Select(face => part.Faces[face]).SelectMany(static face => Seq(face.A, face.B, face.C)), part.Vertices.Point3dAt).Mesh))
            from accepted in use(() => new MeshUnwrapper(piece)).Bind(unwrapper => IO.lift(() => unwrapper.Unwrap(Method)))
            select Conversions.Present(accepted && piece.Faces.Count == faces.Length && piece.TextureCoordinates.Count == piece.Vertices.Count, piece).Bind(made => {
                Point3d[] points = made.Vertices.ToPoint3dArray();
                int[] vertices = [.. made.Faces.SelectMany(static face => Seq(face.A, face.B, face.C))];
                Point2d[] corners = [.. vertices.Select(vertex => new Point2d(made.TextureCoordinates[vertex].X, made.TextureCoordinates[vertex].Y))];
                double signed = Enumerable.Range(0, made.Faces.Count).Sum(face => {
                    (Vector2d along, Vector2d across) = (corners[3 * face + 1] - corners[3 * face], corners[3 * face + 2] - corners[3 * face]);
                    return (along.X * across.Y - along.Y * across.X) / 2d;
                });
                double area = MeshFacets.AreaVectors(made, points).Sum(static vector => vector.Length);
                double scale = double.Sqrt(area / double.Abs(signed));
                return scale is > 0d and < double.PositiveInfinity ? Some(Upright(
                    [.. corners.Select(corner => new Point2d(double.CopySign(scale, signed) * corner.X, scale * corner.Y))],
                    [.. vertices.Select(vertex => (points[vertex] - points[0]) * Up / Up.Length)], area * double.Sin(double.Min(tolerances.Angle, double.Pi / 2d)))) : None;
            })).Bracket();

    private static Point2d[] Upright(Point2d[] corners, double[] heights, double level) {
        Vector2d rise = Enumerable.Range(0, corners.Length).Aggregate(Vector2d.Zero, (held, corner) => {
            int face = corner - corner % 3;
            Vector2d across = corners[face + (corner + 2) % 3] - corners[face + (corner + 1) % 3];
            return held + heights[corner] / 2d * new Vector2d(-across.Y, across.X);
        });
        return rise.Length > level && rise.Unitize() ? [.. corners.Select(corner => new Point2d(corner.X * rise.Y - corner.Y * rise.X, corner.X * rise.X + corner.Y * rise.Y))] : corners;
    }

    // --- [PACKING]

    internal static Fin<(int Width, int Height, ImmutableArray<Rectangle> Places)> Packed(ImmutableArray<Size> sizes, FreeRectChoiceHeuristic packing = FreeRectChoiceHeuristic.RectBottomLeftRule)
        => Fault.Unless(!sizes.IsEmpty, RhinoReason.Missing, nameof(sizes)).Bind(_ => {
            int width = sizes is [var only] ? only.Width
                : int.Max(sizes.Max(static size => size.Width), int.CreateSaturating(double.Ceiling(double.Sqrt(sizes.Sum(static size => (double)size.Width * size.Height)))));
            MaxRectsBinPack bin = new(width, int.CreateSaturating(sizes.Sum(static size => (long)size.Height)), allowRotations: false);
            Rectangle[] places = sizes.Index().OrderByDescending(static row => int.Max(row.Item.Width, row.Item.Height))
                .ToArrayByIndex(sizes.Length, static row => row.Index, row => {
                    Rect place = bin.Insert(row.Item.Width, row.Item.Height, packing);
                    return new Rectangle(place.X, place.Y, place.Width, place.Height);
                });
            return Fault.Unless(places.All(static place => place.Height > 0), RhinoReason.Unavailable, packing)
                .Map(_ => (width, places.Max(static place => place.Bottom), ImmutableCollectionsMarshal.AsImmutableArray(places)));
        });

    private Fin<(Point2d[] Corners, (int Width, int Height) Texels)> Packed(ILookup<int, int> pieces, Point2d[] corners) {
        int Texels(double length) => checked((int)double.Ceiling(length / Texel) + 2 * Gutter + 1);

        (int[] Indices, Point2d Least, Size Size)[] charts = [.. pieces.Select(piece => {
            int[] indices = [.. piece.SelectMany(static face => Enumerable.Range(3 * face, 3))];
            BoundingBox box = new(indices.Select(index => new Point3d(corners[index].X, corners[index].Y, 0d)));
            return (indices, new Point2d(box.Min), new Size(Texels(box.Max.X - box.Min.X), Texels(box.Max.Y - box.Min.Y)));
        })];
        return Packed([.. charts.Select(static chart => chart.Size)], Packing).Map(sheet => (
            charts.SelectMany((chart, index) => chart.Indices.Select(corner => {
                Vector2d at = (corners[corner] - chart.Least) / Texel + new Vector2d(Gutter + 0.5d, Gutter + 0.5d);
                Rectangle place = sheet.Places[index];
                return (Index: corner, Point: new Point2d((place.X + at.X) / sheet.Width, (place.Y + at.Y) / sheet.Height));
            })).ToArrayByIndex(corners.Length, static row => row.Index, static row => row.Point), (sheet.Width, sheet.Height)));
    }

    private static Mesh Laid(Mesh source, Point3d[] points, IEnumerable<(int Vertex, Point2f At)> corners) {
        (Mesh atlas, (int Vertex, Point2f At)[] vertices) = Meshed(corners, key => points[key.Vertex]);
        _ = atlas.TextureCoordinates.SetTextureCoordinates([.. vertices.Select(static key => key.At)]);
        _ = source.Normals.Count == source.Vertices.Count
            ? atlas.Normals.SetNormals([.. vertices.Select(key => source.Normals[key.Vertex])])
            : atlas.Normals.ComputeNormals();
        return atlas;
    }
}
