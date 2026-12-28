using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using RectangleBinPacking;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AtlasMesh(Mesh Mesh, Seq<int> Faces, Seq<int> Charts, (int Width, int Height) Texels) : Shapes {
    public override Seq<GeometryBase> Geometry => [Mesh];
}

[Description("Gives every spot of a mesh a place in one picture, at its true size. Each flat or smoothly curved piece is a chart of its own that keeps up as up")]
public sealed record SurfaceAtlas([property: Range(double.Epsilon, double.MaxValue)] double Texel) : IOperation<Mesh, AtlasMesh> {
    public Option<Seq<int>> Faces { get; init; }

    public Vector3d Up { get; init; } = Vector3d.ZAxis;

    [Range(0d, double.Pi)] public double Crease { get; init; } = double.Pi / 6d;

    [Range(0, int.MaxValue)] public int Gutter { get; init; } = 4;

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
             from corners in Flattened(conditions.Tolerances, part, sheet)
             let packed = Packed(sheet.Pieces, corners)
             let places = laid.Index().ToFrozenDictionary(static row => row.Item, static row => row.Index)
             from atlas in Calls.Of(() => Laid(held[0], points, packed.Texels, triangles.SelectMany((triangle, index) => triangle.Corners.Select((vertex, at) =>
                 (Vertex: vertex, At: places.TryGetValue(index, out int place) ? packed.Corners[3 * place + at] : new Point2d(-1d, -1d))))))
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

    private IO<Point2d[]> Flattened(Tolerances tolerances, Mesh part, UnfoldedMesh sheet) {
        Point2d[] corners = [.. Enumerable.Range(0, sheet.Flat.Vertices.Count).Select(index => new Point2d(sheet.Flat.Vertices.Point3dAt(index)))];
        ILookup<int, int> faces = sheet.Pieces.Index().ToLookup(static row => row.Item, static row => row.Index);
        return Calls.Each(Curved(tolerances, part, sheet).Map(piece => Unwrapped(part, [.. faces[piece]]).Map(found => (Faces: faces[piece].ToArray(), Corners: found))))
            .Map(unwrapped => {
                FrozenDictionary<int, Point2d> replaced = unwrapped.Bind(static row => row.Corners.ToSeq().Bind(found =>
                    toSeq(row.Faces.SelectMany((face, index) => Enumerable.Range(0, 3).Select(at => KeyValuePair.Create(3 * face + at, found[3 * index + at]))))))
                    .ToFrozenDictionary();
                return corners.Select((corner, index) => replaced.GetValueOrDefault(index, corner)).ToArray();
            });
    }

    private Seq<int> Curved(Tolerances tolerances, Mesh part, UnfoldedMesh sheet) {
        Point3d[] points = part.Vertices.ToPoint3dArray();
        double grain = 8d * (MathF.BitIncrement(1f) - 1f) * points.Max(static point => point.MaximumCoordinate);
        FrozenSet<int> rim = Enumerable.Range(0, part.TopologyEdges.Count)
            .Where(edge => part.TopologyEdges.GetConnectedFaces(edge) is not [var first, var second] || sheet.Pieces[first] != sheet.Pieces[second]
                || Vector3d.VectorAngle(sheet.Frames[first].ZAxis, sheet.Frames[second].ZAxis) > Crease)
            .Select(part.TopologyEdges.GetTopologyVertices).SelectMany(static ends => Seq(ends.I, ends.J)).ToFrozenSet();
        return toSeq(part.Faces
            .SelectMany((face, index) => Enumerable.Range(0, 3).Select(at => {
                (Vector3d ahead, Vector3d behind) = (points[face[(at + 1) % 3]] - points[face[at]], points[face[(at + 2) % 3]] - points[face[at]]);
                return (Vertex: part.TopologyVertices.TopologyVertexIndex(face[at]), Piece: sheet.Pieces[index],
                    Angle: Vector3d.VectorAngle(ahead, behind), Shortest: double.Min(ahead.Length, behind.Length));
            }))
            .Where(corner => !rim.Contains(corner.Vertex))
            .GroupBy(static corner => (corner.Vertex, corner.Piece))
            .Select(around => (around.Key.Piece, Bend: double.Abs(double.Tau - around.Sum(static corner => corner.Angle)), Noise: grain / around.Min(static corner => corner.Shortest)))
            .Where(static around => around.Bend > around.Noise)
            .GroupBy(static around => around.Piece, static around => around.Bend)
            .Where(piece => piece.Sum() > tolerances.Angle).Select(static piece => piece.Key)).Strict();
    }

    private IO<Option<Point2d[]>> Unwrapped(Mesh part, int[] faces)
        => (from piece in Scopes.Acquired(Calls.Of(() => Meshed(faces.Select(face => part.Faces[face]).SelectMany(static face => Seq(face.A, face.B, face.C)), part.Vertices.Point3dAt).Mesh))
            from accepted in use(() => new MeshUnwrapper([piece])).Bind(unwrapper => IO.lift(() => unwrapper.Unwrap(MeshUnwrapMethod.ARAP)))
            select Conversions.Present(accepted && piece.Faces.Count == faces.Length && piece.TextureCoordinates.Count == piece.Vertices.Count, piece).Bind(made => {
                Point3d[] points = made.Vertices.ToPoint3dArray();
                int[] vertices = [.. made.Faces.SelectMany(static face => Seq(face.A, face.B, face.C))];
                Point2d[] corners = [.. vertices.Select(vertex => new Point2d(made.TextureCoordinates[vertex].X, made.TextureCoordinates[vertex].Y))];
                double signed = Enumerable.Range(0, made.Faces.Count).Sum(face => {
                    (Vector2d along, Vector2d across) = (corners[3 * face + 1] - corners[3 * face], corners[3 * face + 2] - corners[3 * face]);
                    return (along.X * across.Y - along.Y * across.X) / 2d;
                });
                double scale = double.Sqrt(made.Faces.Sum(face => Vector3d.CrossProduct(points[face.B] - points[face.A], points[face.C] - points[face.A]).Length) / 2d / double.Abs(signed));
                return Conversions.Present(scale is > 0d and < double.PositiveInfinity, Upright(
                    [.. corners.Select(corner => new Point2d(double.CopySign(scale, signed) * corner.X, scale * corner.Y))],
                    [.. vertices.Select(vertex => (points[vertex] - points[0]) * Up / Up.Length)], scale * scale * double.Abs(signed)));
            })).Bracket();

    private static Point2d[] Upright(Point2d[] corners, double[] heights, double area) {
        const double Level = 1e-3d;
        Vector2d rise = Enumerable.Range(0, corners.Length).Aggregate(Vector2d.Zero, (held, corner) => {
            int face = corner - corner % 3;
            Vector2d across = corners[face + (corner + 2) % 3] - corners[face + (corner + 1) % 3];
            return held + heights[corner] / 2d * new Vector2d(-across.Y, across.X);
        });
        Vector2d up = rise / rise.Length;
        return rise.Length > Level * area ? [.. corners.Select(corner => new Point2d(corner.X * up.Y - corner.Y * up.X, corner.X * up.X + corner.Y * up.Y))] : corners;
    }

    // --- [PACKING]

    private (Point2d[] Corners, (int Width, int Height) Texels) Packed(Seq<int> pieces, Point2d[] corners) {
        int Texels(double length) => checked((int)double.Ceiling(length / Texel) + 2 * Gutter + 1);

        (int[] Faces, Point2d Least, int Width, int Height)[] charts = [.. pieces.Index().GroupBy(static row => row.Item, static row => row.Index).Select(piece => {
            int[] faces = [.. piece];
            BoundingBox box = new(faces.SelectMany(face => corners[(3 * face)..(3 * face + 3)]).Select(static corner => new Point3d(corner.X, corner.Y, 0d)));
            return (faces, new Point2d(box.Min), Texels(box.Max.X - box.Min.X), Texels(box.Max.Y - box.Min.Y));
        }).OrderByDescending(static chart => int.Max(chart.Item3, chart.Item4))];
        int width = int.Max(charts.Max(static chart => chart.Width), checked((int)double.Ceiling(double.Sqrt(charts.Sum(static chart => (double)chart.Width * chart.Height)))));
        MaxRectsBinPack bin = new(width, int.MaxValue, allowRotations: false);
        ((int[] Faces, Point2d Least, int Width, int Height) Chart, Rect Place)[] placed =
            [.. charts.Select(chart => (chart, bin.Insert(chart.Width, chart.Height, FreeRectChoiceHeuristic.RectBottomLeftRule)))];
        int height = placed.Max(static row => row.Place.Bottom);
        FrozenDictionary<int, Point2d> laid = placed.SelectMany(row => row.Chart.Faces.SelectMany(static face => Enumerable.Range(3 * face, 3)).Select(corner => {
            Vector2d at = (corners[corner] - row.Chart.Least) / Texel + new Vector2d(Gutter + 0.5d, Gutter + 0.5d);
            return KeyValuePair.Create(corner, new Point2d((row.Place.X + at.X) / width, (row.Place.Y + at.Y) / height));
        })).ToFrozenDictionary();
        return ([.. Enumerable.Range(0, corners.Length).Select(corner => laid[corner])], (width, height));
    }

    private static Mesh Laid(Mesh source, Point3d[] points, (int Width, int Height) texels, IEnumerable<(int Vertex, Point2d At)> corners) {
        (Mesh atlas, (int Vertex, long X, long Y)[] vertices) = Meshed(corners.Select(corner =>
            (corner.Vertex, X: (long)double.Round(256d * corner.At.X * texels.Width, MidpointRounding.ToEven), Y: (long)double.Round(256d * corner.At.Y * texels.Height, MidpointRounding.ToEven))), key => points[key.Vertex]);
        _ = atlas.TextureCoordinates.SetTextureCoordinates([.. vertices.Select(key => new Point2f(key.X / (256d * texels.Width), key.Y / (256d * texels.Height)))]);
        _ = source.Normals.Count == source.Vertices.Count
            ? atlas.Normals.SetNormals([.. vertices.Select(key => source.Normals[key.Vertex])])
            : atlas.Normals.ComputeNormals();
        return atlas;
    }
}
