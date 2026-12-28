using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialPlacementTests {
    private const double Close = 1e-4;

    private static IO<Seq<(double U, double V)>> Read(TexturePlacement placed, params Seq<(Point3d At, Vector3d Facing)> samples)
        => placed.Evaluate(samples).Map(static rows => rows.Map(static row => (row.Texture.X, row.Texture.Y)).Strict());

    private static void Reads((double U, double V) expected, (double U, double V) actual, double tolerance = Close) {
        Assert.Equal(expected.U, actual.U, tolerance);
        Assert.Equal(expected.V, actual.V, tolerance);
    }

    [Fact]
    public async Task EvaluatingAPlacedTextureUndoesTheObjectTransformBeforeNormalizingTheMappingBox() {
        Transform local = Transform.Translation(12, -7, 0) * Transform.Rotation(Math.PI / 2d, Vector3d.ZAxis, Point3d.Origin);
        Seq<(double U, double V)> read = await RhinoHost.RunAsync(
            use(static () => TextureMapping.CreatePlaneMapping(Plane.WorldXY, new Interval(-2, 6), new Interval(1, 5), new Interval(-3, 3)))
                .Bind(mapping => Read(new TexturePlacement(1, mapping) { Local = Some(local) }, (new Point3d(9, -7, 0), Vector3d.ZAxis), (new Point3d(8, -3, 0), Vector3d.ZAxis))).Bracket().OnMainThread);

        Reads((0.25, 0.5), read[0], RhinoMath.ZeroTolerance);
        Reads((0.75, 0.75), read[1], RhinoMath.ZeroTolerance);
    }

    [Fact]
    public async Task CoursesStayLevelOnTheWallBesideThePickedOne() {
        Seq<(double U, double V)> read = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from house in use(static () => new BoundingBox(0, 0, 0, 10, 6, 4).ToBrep())
            let placement = new MappedPlacement(TextureMappingType.BoxMapping) { Frame = new Plane(new Point3d(3, 0, 1), Vector3d.XAxis, Vector3d.ZAxis), Width = Some(Quantities.From(2, doc.ModelUnits)) }
            from laid in placement.Laid(doc, None, 1, [(house, Transform.Identity)])
            from rows in Read(laid[0], (new Point3d(3, 0, 1), -Vector3d.YAxis), (new Point3d(5, 0, 1), -Vector3d.YAxis),
                (new Point3d(10, 1, 1), Vector3d.XAxis), (new Point3d(10, 1, 3), Vector3d.XAxis), (new Point3d(10, 3, 1), Vector3d.XAxis))
            select rows));
        Reads((0, 0), read[0]);
        Reads((1, 0), read[1]);
        Reads((read[2].U, 0), read[2]);
        Reads((read[2].U, 1), read[3]);
        Reads((read[2].U + 1, 0), read[4]);
    }

    [Fact]
    public async Task ABondReadsTheSameWayInAMirroredBlockAndRunsOnOverTheLengthAWallGains() {
        (Seq<(double U, double V)> mirrored, int renewed, Seq<(double U, double V)> gained) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from wall in use(static () => new BoundingBox(0, 0, 0, 10, 1, 4).ToBrep())
            from longer in use(static () => new BoundingBox(0, 0, 0, 11, 1, 4).ToBrep())
            let placement = new UnfoldedPlacement { Frame = new Plane(new Point3d(3, 0, 0), Vector3d.XAxis, Vector3d.ZAxis), Width = Some(Quantities.From(2, doc.ModelUnits)) }
            from laid in placement.Laid(doc, None, 1, [(wall, Transform.Identity)])
            from block in (placement with { Frame = placement.Frame with { Origin = new Point3d(13, 0, 0) } }).Laid(doc, None, 1, [(wall, Transform.Mirror(new Point3d(10, 0, 0), Vector3d.XAxis))])
            from mirrored in Read(block[0], (new Point3d(7, 0, 2), Vector3d.Zero), (new Point3d(3, 0, 2), Vector3d.Zero))
            let id = doc.Objects.AddBrep(wall)
            from assigned in Calls.Of(() => doc.Objects.FindId(id)).Bind(laid[0].Assign)
            from replaced in Calls.Accepted(() => doc.Objects.Replace(id, longer))
            from renewed in UnfoldedPlacement.Renew(doc, "Lay the new length", [id])
            from held in Calls.Of(() => doc.Objects.FindId(id)).Bind(TexturePlacement.Read)
            from gained in Read(held[0], (new Point3d(3, 0, 2), Vector3d.Zero), (new Point3d(10.9, 0, 2), Vector3d.Zero))
            select (mirrored, renewed, gained)));
        Reads((0, 1), mirrored[0]);
        Reads((2, 1), mirrored[1]);
        Assert.Equal(1, renewed);
        Reads((0, 1), gained[0]);
        Reads((3.95, 1), gained[1]);
    }

    [Fact]
    public async Task ADesignOnAnObjectWithAFrameOfItsOwnIsReadInThatFrameAtItsTrueSize() {
        Seq<(double U, double V)> read = await RhinoHost.RunAsync(RhinoHost.Headless(static doc => {
            Guid id = doc.Objects.AddBox(new Box(new BoundingBox(0, 0, 0, 10, 1, 4)));
            return from plain in Calls.Of(() => doc.Objects.FindId(id))
                   from framed in TexturePlacement.Framed(plain, new Plane(new Point3d(2, 1, 0.5), Vector3d.YAxis, -Vector3d.XAxis))
                   from owner in Calls.Of(() => doc.Objects.FindId(id))
                   from laid in TexturePlacement.Of(owner, channel: 0)
                   from rows in Read(Assert.Single(laid.ToSeq()), (new Point3d(2, 0, 0.5), -Vector3d.YAxis), (new Point3d(3, 0, 2.5), -Vector3d.YAxis))
                   select rows;
        }));
        Reads((read[0].U, 0), read[0]);
        Reads((read[0].U + 1, 2), read[1]);
    }
}
