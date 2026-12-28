using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CapFaces {
    Triangles,
    Quads,
    Ngon,
}

public sealed record PrimitiveMesh : ISingleOperation<GeometricPrimitive, Mesh> {
    public FaceDivisions Divisions { get; init; } = new FaceDivisions.Counts();

    public Option<SphereTiling> SphereTiling { get; init; }

    public (bool Bottom, bool Top) Caps { get; init; } = (true, true);

    public CapFaces CapFaces { get; init; }

    public bool Circumscribe { get; init; }

    public IO<Mesh> Run(Conditions conditions, GeometricPrimitive primitive) => Made(primitive, split: true);

    internal IO<Mesh> Made(GeometricPrimitive primitive, bool split)
        => primitive.Made(
            flat => IO.lift(() => Divisions.Flat(flat.Width, flat.Height))
                .Bind(faces => Calls.Of(() => Mesh.CreateFromPlane(flat.Plane, flat.X, flat.Y, faces.X, faces.Y))),
            box => IO.lift(() => Divisions.Flat(box.X.Length, box.Y.Length, box.Z.Length))
                .Bind(faces => Calls.Of(() => Mesh.CreateFromBox(box, faces.X, faces.Y, faces.Z))),
            round =>
                from covered in IO.lift(() => round.Covered(SphereTiling))
                from region in IO.lift(() => round.Region(Caps.Bottom, Caps.Top))
                from faces in IO.lift(() => Divisions.Round(region))
                from mesh in covered.Match(
                    Some: row => Tiled(row.Sphere, row.Cover, faces.Around),
                    None: () => Calls.Of(() => Revolved(region, faces, split)))
                select mesh);

    private IO<Mesh> Tiled(Sphere sphere, SphereTiling tiling, int around) {
        int subdivisions = tiling.Subdivisions(around);
        return IO.lift(() => Fault.Unless(!Circumscribe, RhinoReason.Unsupported, (nameof(SphereTiling), nameof(Circumscribe)))
                .Bind(_ => Fault.Unless(subdivisions <= tiling.DeepestMesh, RhinoReason.OutOfRange, (around, subdivisions, tiling.DeepestMesh))))
            .Bind(_ => Calls.Of(() => tiling.Meshed(sphere, subdivisions)));
    }

    private Mesh Revolved(RevolvedRegion region, (int Around, int Along, int Through) faces, bool split) {
        double spread = Circumscribe ? 1d / double.Cos(0.5 * region.Angles.Length / faces.Around) : 1d;
        Point3d Placed(double turn, Point2d at) => region.Point(turn, new Point2d(spread * at.X, at.Y));

        (Seq<double> turns, Seq<double> along, Seq<double> through) = (RevolvedRegion.Shares(faces.Around), region.Stations(faces.Along), RevolvedRegion.Shares(faces.Through));
        Mesh mesh = new();
        mesh.Vertices.UseDoublePrecisionVertices = true;
        _ = region.Sides.Iter(side => Gridded(mesh, turns, side.IsRim ? through : along, side.Flipped, split, (turn, share) =>
            (Placed(turn, side.Edge.At(share)), region.Direction(turn, side.Edge.Normal(share)))));
        _ = region.Ends.Iter(end => Gridded(mesh, along, through, end.Facing > 0d, split, (share, depth) =>
            (Placed(end.Turn, region.Across(share).At(depth)), region.Direction(end.Turn, Vector2d.Zero, around: -1d))));
        _ = mesh.Compact();
        _ = region.Rims.Filter(static rim => rim.IsDisc).Iter(rim => Capped(mesh, Placed(0d, rim.Edge.At(1d)),
            (rim.Flipped ? turns.Tail.Rev() : turns.Take(faces.Around)).Map(turn => Placed(turn, rim.Edge.At(0d))).Strict(), region.Direction(0d, new Vector2d(0d, rim.Flipped ? -1d : 1d))));
        return mesh;
    }

    private static void Gridded(Mesh mesh, Seq<double> u, Seq<double> v, bool flipped, bool split, Func<double, double, (Point3d Point, Vector3d Normal)> at) {
        (int start, int width) = (mesh.Vertices.Count, u.Count);
        Seq<(Point3d Point, Vector3d Normal, Point2f Texture)> corners = v.Bind(row => {
            bool pole = at(u[0], row).Point == at(u[1], row).Point;
            return u.Map((column, index) => {
                double held = pole && index < width - 1 ? 0.5 * (column + u[index + 1]) : column;
                (Point3d point, Vector3d normal) = at(held, row);
                return (point, flipped ? -normal : normal, new Point2f((float)held, (float)row));
            });
        }).Strict();
        FrozenDictionary<Point3d, int> first = corners.Map(static (corner, index) => (corner.Point, Index: index))
            .DistinctBy(static row => row.Point).ToFrozenDictionary(static row => row.Point, static row => row.Index);
        int Shared(int corner) => first[corners[corner].Point];
        MeshFace Face(int a, int b, int c, int d) {
            (int near, int next, int far, int above) = split ? (a, b, c, d) : (Shared(a), Shared(b), Shared(c), Shared(d));
            MeshFace face = new(start + near, start + next, start + far, start + above);
            return flipped ? face.Flip() : face;
        }

        mesh.Vertices.AddVertices(corners.Map(static corner => corner.Point));
        _ = mesh.Normals.AddRange([.. corners.Map(static corner => (Vector3f)corner.Normal)]);
        _ = mesh.TextureCoordinates.AddRange([.. corners.Map(static corner => corner.Texture)]);
        _ = mesh.Faces.AddFaces(
            from row in Enumerable.Range(0, v.Count - 1)
            from column in Enumerable.Range(0, width - 1)
            let near = row * width + column
            let above = near + width
            from face in (Shared(near) == Shared(near + 1), Shared(above) == Shared(above + 1), Shared(near + 1) == Shared(above + 1), Shared(near) == Shared(above)) switch {
                (true, true, _, _) or (_, _, true, true) => Seq<MeshFace>(),
                (true, false, _, _) => Seq(Face(near, above + 1, above, above)),
                (false, true, _, _) or (false, false, true, false) => Seq(Face(near, near + 1, above, above)),
                (false, false, false, true) => Seq(Face(near, near + 1, above + 1, above + 1)),
                (false, false, false, false) => Seq(Face(near, near + 1, above + 1, above)),
            }
            select face);
    }

    private void Capped(Mesh mesh, Point3d middle, Seq<Point3d> rim, Vector3d outward) {
        int center = mesh.Vertices.Count;
        int step = CapFaces is CapFaces.Quads && int.IsEvenInteger(rim.Count) ? 2 : 1;
        int Corner(int index) => center + 1 + index % rim.Count;

        mesh.Vertices.AddVertices(middle.Cons(rim));
        _ = mesh.Normals.AddRange([.. Enumerable.Repeat((Vector3f)outward, rim.Count + 1)]);
        _ = mesh.TextureCoordinates.AddRange([new Point2f(0.5f, 0.5f), .. rim.Map((_, index) => {
            (float sin, float cos) = float.SinCosPi(2f * index / rim.Count);
            return new Point2f(0.5f + 0.5f * cos, 0.5f + 0.5f * sin);
        })]);
        int[] faces = mesh.Faces.AddFaces(Enumerable.Sequence(0, rim.Count - step, step).Select(index => step is 2
            ? new MeshFace(center, Corner(index), Corner(index + 1), Corner(index + 2))
            : new MeshFace(center, Corner(index), Corner(index + 1))));
        _ = Conversions.Present(CapFaces is CapFaces.Ngon, faces).Iter(held => ignore(mesh.Ngons.AddNgon(MeshNgon.Create([.. rim.Map((_, index) => Corner(index))], held))));
    }
}
