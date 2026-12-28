using NetTopologySuite.Geometries;
using NetTopologySuite.Geometries.Prepared;
using NetTopologySuite.Index.Strtree;
using NetTopologySuite.Operation.Union;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WallSurface(Guid Owner, Seq<WallSurface.Flat> Flats, MaterialPieces Laid) {
    private const double Smallest = 1e-12;
    private const double Beyond = 0.125;

    internal sealed record Flat(Geometry Region, Point3d Origin, Vector3d Across, Vector3d Up) {
        private Point3d At(double across, double up) => Origin + across * Across + up * Up;

        internal ((long, long, long), (long, long, long), (long, long, long)) Lying(Envelope wall, double tolerance) {
            return (Rounded(At(wall.MinX, wall.MinY)), Rounded(At(wall.MaxX, wall.MinY)), Rounded(At(wall.MinX, wall.MaxY)));

            (long, long, long) Rounded(Point3d at) => (Whole(at.X), Whole(at.Y), Whole(at.Z));

            long Whole(double length) => long.CreateSaturating(double.Round(length / tolerance));
        }

        internal Seq<Polyline> Drawn(STRtree<LineString> lines) {
            IPreparedGeometry face = PreparedGeometryFactory.Prepare(Region);
            return toSeq(lines.Query(Region.EnvelopeInternal)).Filter(face.Intersects).Map(line => face.Covers(line) ? line : line.Intersection(Region))
                .Bind(static kept => toSeq(Range(0, kept.NumGeometries)).Map(kept.GetGeometryN)).Filter(static part => part.Length > 0d)
                .Map(part => new Polyline(part.Coordinates.Select(point => At(point.X, point.Y)))).Strict();
        }
    }

    internal Seq<Polyline> Drawn(Seq<LineString> lines) {
        STRtree<LineString> found = new();
        _ = lines.Iter(line => found.Insert(line.EnvelopeInternal, line));
        return Flats.Bind(flat => flat.Drawn(found)).Strict();
    }

    // --- [READING]

    internal static IO<Seq<WallSurface>> Of(RhinoDoc doc, MaterialFinish finish, Seq<ReachedSurface> reached, UnitsNet.Length detail)
        => reached.MapM(row => Read(doc, finish, row, detail)).Map(static walls => walls.Flatten().Strict()).Bracket().OnMainThread
            .Bind(walls => walls.MapM(wall => BondLines.Read(finish, wall.Box).Map(laid => new WallSurface(wall.Owner, wall.Flats, laid))));

    private static IO<Seq<(Guid Owner, Envelope Box, Seq<Flat> Flats)>> Read(RhinoDoc doc, MaterialFinish finish, ReachedSurface row, UnitsNet.Length detail)
        => from shape in row.Placed.Object.Geometry.DuplicateFaces(row.Faces)
           from bent in Bent(shape, doc.ModelAbsoluteTolerance)
           from meshes in Meshes(bent, Some(Quantities.As(detail, doc.ModelUnits)))
           from walls in meshes.MapM(mesh => {
               Seq<Point3d> triangles = Triangles(mesh);
               return finish.Repeats(doc, row.Placed, triangles).Map(shares => Unrolled(row.Placed, triangles, shares, doc.ModelAbsoluteTolerance));
           })
           select walls.Somes().Map(wall => (row.Placed.Owner.Id, wall.Box, wall.Flats)).Strict();

    private static IO<Seq<GeometryBase>> Bent(GeometryBase shape, double tolerance)
        => shape switch {
            Brep brep => IO.lift(() => toSeq(brep.Faces).Filter(face => !face.IsPlanar(tolerance)).Map<GeometryBase>(static face => face).Strict()),
            Extrusion extrusion => Scopes.Acquired(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: true))).Bind(brep => Bent(brep, tolerance)),
            _ => IO.pure(Seq(shape)),
        };

    private static IO<Seq<Mesh>> Meshes(Seq<GeometryBase> shapes, Option<double> detail)
        => from meshing in detail.Traverse(tolerance => use(() => new MeshingParameters { Tolerance = tolerance })).As()
           from meshes in shapes.MapM(shape => Scopes.Acquired(IO.lift(() => MeshRequest.Tessellate(shape, MeshType.Render, meshing).Map(static parts => toSeq(parts)))))
           select meshes.Flatten().Strict();

    private static Seq<Point3d> Triangles(Mesh mesh) {
        Point3d[] places = mesh.Vertices.ToPoint3dArray();
        return toSeq(mesh.Faces.ToIntArray(asTriangles: true)).Map(corner => places[corner]).Strict();
    }

    private static Option<(Envelope Box, Seq<Flat> Flats)> Unrolled(PlacedObject placed, Seq<Point3d> triangles, Seq<Point3d> shares, double tolerance) {
        Seq<Flat> flats = toSeq(triangles.Map(corner => placed.Placement * corner).Zip(shares, static (place, share) => (Place: place, Share: share)).Chunk(3))
            .Choose(static at => Flattened(at[0], at[1], at[2])).Strict();
        Envelope box = flats.Fold(new Envelope(), static (held, flat) => held.ExpandedBy(flat.Region.EnvelopeInternal));
        return Conversions.Present(!flats.IsEmpty, (new Envelope(box.MinX - Beyond, box.MaxX + Beyond, box.MinY - Beyond, box.MaxY + Beyond),
            toSeq(flats.GroupBy(flat => flat.Lying(box, tolerance))).Map(static same => toSeq(same).Strict())
                .Map(static same => same[0] with { Region = UnaryUnionOp.Union(same.Map(static flat => flat.Region)) }).Strict()));
    }

    private static Option<Flat> Flattened((Point3d Place, Point3d Share) a, (Point3d Place, Point3d Share) b, (Point3d Place, Point3d Share) c) {
        (Vector3d first, Vector3d second) = (b.Place - a.Place, c.Place - a.Place);
        (Vector3d along, Vector3d beside) = (b.Share - a.Share, c.Share - a.Share);
        double turn = along.X * beside.Y - along.Y * beside.X;
        return Conversions.Present(double.Abs(turn) > Smallest, turn).Map(held => {
            Vector3d across = (first * beside.Y - second * along.Y) / held;
            Vector3d up = (second * along.X - first * beside.X) / held;
            return new Flat(GeometryFactory.Default.CreatePolygon([Corner(a.Share), Corner(b.Share), Corner(c.Share), Corner(a.Share)]),
                a.Place - across * a.Share.X - up * a.Share.Y, across, up);
        });

        static Coordinate Corner(Point3d share) => new(share.X, share.Y);
    }

    // --- [MEASURES]

    internal static IO<UnitsNet.Area> Area(RhinoDoc doc, Seq<ReachedSurface> reached) {
        UnitsNet.Length unit = Quantities.From(1d, doc.ModelUnits);
        return reached.MapM(row => from shape in row.Placed.Object.Geometry.DuplicateFaces(row.Faces)
                                   from bent in Bent(shape, doc.ModelAbsoluteTolerance)
                                   from meshes in Meshes(bent, None)
                                   select toSeq(meshes.Bind(Triangles).Map(corner => row.Placed.Placement * corner).Chunk(3)).Sum(static at => Vector3d.CrossProduct(at[1] - at[0], at[2] - at[0]).Length / 2d))
            .Map(areas => unit * unit * Quantities.Exact(areas.Sum(identity))).Bracket().OnMainThread;
    }
}
