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

    public Revolution Revolution { get; init; } = Revolution.Whole;

    public Option<SphereTiling> SphereTiling { get; init; }

    public (bool Bottom, bool Top) Caps { get; init; } = (true, true);

    public CapFaces CapFaces { get; init; }

    public bool Circumscribe { get; init; }

    public IO<Mesh> Run(Conditions conditions, GeometricPrimitive primitive) => Made(primitive, seamed: true);

    internal IO<Mesh> Made(GeometricPrimitive primitive, bool seamed)
        => IO.lift(primitive.Checked).Bind(held => (held, SphereTiling.ToSeq()) switch {
            (Rectangle3d rectangle, _) => IO.lift(() => Divisions.Flat(rectangle.Width, rectangle.Height))
                .Bind(faces => Calls.Of(() => Mesh.CreateFromPlane(rectangle.Plane, rectangle.X, rectangle.Y, faces.X, faces.Y))),
            (Box box, _) => IO.lift(() => Divisions.Flat(box.X.Length, box.Y.Length, box.Z.Length))
                .Bind(faces => Calls.Of(() => Mesh.CreateFromBox(box, faces.X, faces.Y, faces.Z))),
            (Sphere, [_, ..]) when Revolution != Revolution.Whole || Circumscribe =>
                IO.fail<Mesh>(Fault.Of(RhinoReason.Unsupported, (nameof(SphereTiling), Revolution, Circumscribe))),
            (Sphere sphere, [var tiling, ..]) =>
                from faces in IO.lift(() => Divisions.Round(held, Revolution.Sweep))
                let subdivisions = tiling.Subdivisions(faces.Around)
                from fits in IO.lift(Fault.Unless(subdivisions <= tiling.DeepestMesh, RhinoReason.OutOfRange, (faces.Around, subdivisions, tiling.DeepestMesh)))
                from mesh in Calls.Of(() => tiling.Meshed(sphere, subdivisions))
                select mesh,
            (Sphere or Torus, _) => Revolved(held, bottom: false, top: false, seamed),
            (Cylinder, _) => Revolved(held, Caps.Bottom, Caps.Top, seamed),
            (Cone, _) => Revolved(held, Caps.Bottom, Caps.Bottom, seamed),
            (null, _) => IO.fail<Mesh>(Fault.Of(RhinoReason.Missing, nameof(GeometricPrimitive))),
        });

    private IO<Mesh> Revolved(GeometricPrimitive primitive, bool bottom, bool top, bool seamed)
        => (from faces in IO.lift(() => Divisions.Round(primitive, Revolution.Sweep))
            from surface in Scopes.Acquired(Revolution.Of(primitive))
            from mesh in Calls.Of(() => Gridded(surface, faces.Around, faces.Along, bottom, top, seamed))
            select mesh).Bracket();

    private Mesh Gridded(RevSurface surface, int around, int along, bool bottom, bool top, bool seamed) {
        (Interval u, Interval v) = (surface.Domain(0), surface.Domain(1));
        (bool closed, bool tubular) = (surface.IsClosed(0), surface.IsClosed(1));
        (bool south, bool north) = (surface.IsSingular(0), surface.IsSingular(2));
        double spread = Circumscribe ? 1d / double.Cos(0.5 * Revolution.Sweep / around) : 1d;
        Transform placed = Transform.Scale(new Plane(surface.Axis.From, surface.Axis.Direction), spread, spread, 1d);

        bool Pole(int row) => (row is 0 && south) || (row == along && north);
        double Turned(int column, int row) => (Pole(row) ? column + 0.5 : column) / around;
        double Risen(int row) => (double)row / along;
        (int Column, int Row) Shared(int column, int row) => (Pole(row) || (closed && column == around) ? 0 : column, tubular && row == along ? 0 : row);
        Point3d Point(int column, int row) {
            (int held, int level) = Shared(column, row);
            return placed * surface.PointAt(u.ParameterAt((double)held / around), v.ParameterAt(Risen(level)));
        }
        int Corner(int column, int row) {
            (int held, int level) = seamed ? (column, row) : Shared(column, row);
            return level * (around + 1) + held;
        }

        Seq<(int Column, int Row)> corners = toSeq(Range(0, along + 1)).Bind(row => toSeq(Range(0, around + 1)).Map(column => (Column: column, Row: row))).Strict();
        Mesh mesh = new();
        mesh.Vertices.UseDoublePrecisionVertices = true;
        mesh.Vertices.AddVertices(corners.Map(at => Point(at.Column, at.Row)));
        _ = mesh.Normals.AddRange([.. corners.Map(at => (Vector3f)surface.NormalAt(u.ParameterAt(Turned(at.Column, at.Row)), v.ParameterAt(Risen(at.Row))))]);
        _ = mesh.TextureCoordinates.AddRange([.. corners.Map(at => new Point2f((float)Turned(at.Column, at.Row), (float)Risen(at.Row)))]);
        _ = mesh.Faces.AddFaces(corners.Filter(at => at.Column < around && at.Row < along).Map(at => {
            (int near, int next) = (Corner(at.Column, at.Row), Corner(at.Column + 1, at.Row));
            (int above, int far) = (Corner(at.Column, at.Row + 1), Corner(at.Column + 1, at.Row + 1));
            return (Pole(at.Row), Pole(at.Row + 1)) switch {
                (true, _) => new MeshFace(near, far, above),
                (_, true) => new MeshFace(near, next, above),
                (false, false) => new MeshFace(near, next, far, above),
            };
        }));
        _ = mesh.Compact();
        _ = Seq((Row: 0, Wanted: bottom, Outward: -surface.Axis.UnitTangent), (Row: along, Wanted: top, Outward: surface.Axis.UnitTangent))
            .Filter(end => end.Wanted && closed && !Pole(end.Row))
            .Iter(end => Capped(mesh, surface.Axis, toSeq(Range(0, around)).Map(column => Point(end.Row is 0 ? around - column : column, end.Row)).Strict(), end.Outward));
        return mesh;
    }

    private void Capped(Mesh mesh, Line axis, Seq<Point3d> rim, Vector3d outward) {
        int center = mesh.Vertices.Count;
        int step = CapFaces is CapFaces.Quads && int.IsEvenInteger(rim.Count) ? 2 : 1;
        int Corner(int index) => center + 1 + index % rim.Count;

        mesh.Vertices.AddVertices(axis.ClosestPoint(rim[0], limitToFiniteSegment: false).Cons(rim));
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
