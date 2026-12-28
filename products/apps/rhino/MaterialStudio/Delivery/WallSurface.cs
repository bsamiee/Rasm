using MaterialStudio.Surfaces;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.Union;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WallSurface(Guid Owner, Geometry Region, UnitsNet.Area Area, Seq<WallSurface.Flat> Flats) {
    private const int Coarse = 512;
    private const double Smallest = 1e-12;

    internal sealed record Flat(Geometry Region, Point3d Origin, Vector3d Across, Vector3d Up) {
        private Point3d At(double across, double up) => Origin + across * Across + up * Up;

        internal ((long, long, long), (long, long, long), (long, long, long)) Lying(Envelope wall, double tolerance) {
            return (Rounded(At(wall.MinX, wall.MinY)), Rounded(At(wall.MaxX, wall.MinY)), Rounded(At(wall.MinX, wall.MaxY)));

            (long, long, long) Rounded(Point3d at) => (Whole(at.X), Whole(at.Y), Whole(at.Z));

            long Whole(double length) => long.CreateSaturating(double.Round(length / tolerance));
        }

        internal Seq<Polyline> Drawn(LaidUnits laid, bool middles)
            => laid.Lines(Region, middles).Bind(static lines => toSeq(Enumerable.Range(0, lines.NumGeometries)).Map(lines.GetGeometryN))
                .Map(line => new Polyline(line.Coordinates.Select(point => At(point.X, point.Y)))).Filter(static line => line.Count > 1).Strict();
    }

    // --- [READING]

    internal static IO<Seq<WallSurface>> Of(RhinoDoc doc, MaterialFinish finish, MaterialTarget target)
        => MaterialBake.Of(finish with { Texels = Coarse }, Some(doc)).Bind(bake =>
            (from reached in target.Reached(doc)
             from worn in use(static () => new Material())
             from written in IO.lift(() => bake.Written(worn, doc, finish))
             from textures in Scopes.Acquired(IO.lift(() => Conversions.Rows(worn.GetTextures())))
             from texture in IO.lift(textures.Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(Texture))))
             from walls in reached.Filter(static row => row.Placed.Shows()).Strict().MapM(row => Read(doc, row, worn, texture))
             select walls.Flatten().Strict()).Bracket().OnMainThread);

    private static IO<Seq<WallSurface>> Read(RhinoDoc doc, ReachedSurface row, Material worn, Texture texture)
        => from shape in row.Placed.Object.Geometry.DuplicateFaces(row.Faces)
           from meshes in Scopes.Acquired(IO.lift(() => MeshRequest.Tessellate(shape, MeshType.Render).Map(static parts => toSeq(parts))))
           from walls in meshes.MapM(mesh =>
               Scopes.Acquired(TexturePlacement.Prepare(mesh, row.Placed.Object, worn, texture), static held => IO.lift(held.Mesh.Dispose))
                   .Map(held => Laid(doc, row.Placed, held.Mesh, held.Coordinates.Map(point => texture.UvwTransform * point).Strict())))
           select walls.Somes();

    // --- [MEASURES]

    private static Option<WallSurface> Laid(RhinoDoc doc, PlacedObject placed, Mesh mesh, Seq<Point3d> shares) {
        Point3d[] places = [.. mesh.Vertices.ToPoint3dArray().Select(point => placed.Placement * point)];
        Seq<(int A, int B, int C)> corners = toSeq(mesh.Faces.ToIntArray(asTriangles: true).Chunk(3)).Map(static held => (held[0], held[1], held[2])).Strict();
        Seq<Flat> flats = corners.Choose(at => Flattened((places[at.A], shares[at.A]), (places[at.B], shares[at.B]), (places[at.C], shares[at.C]))).Strict();
        double area = corners.Sum(at => Vector3d.CrossProduct(places[at.B] - places[at.A], places[at.C] - places[at.A]).Length / 2d);
        UnitsNet.Length unit = Quantities.From(1d, doc.ModelUnits);
        return Conversions.Present(!flats.IsEmpty, flats).Map(held => {
            Geometry region = Joined(held);
            return new WallSurface(placed.Owner.Id, region, unit * unit * Quantities.Exact(area),
                toSeq(held.GroupBy(flat => flat.Lying(region.EnvelopeInternal, doc.ModelAbsoluteTolerance)))
                    .Map(static same => toSeq(same).Strict()).Map(static same => same[0] with { Region = Joined(same) }).Strict());
        });

        static Geometry Joined(Seq<Flat> parts) => UnaryUnionOp.Union(parts.Map(static flat => flat.Region));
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
}
