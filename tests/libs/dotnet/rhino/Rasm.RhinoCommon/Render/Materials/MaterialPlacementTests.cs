using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialPlacementTests(Fixtures fixtures) {
    private const double Repeat = 2d;
    private const double Close = 1e-4;
    private static readonly Point3d s_start = new(3, 0, 0);

    private static MaterialPlacement Placed(MaterialPlacement placement, RhinoDoc doc, Point3d start)
        => placement with { Frame = new Plane(start, Vector3d.XAxis, Vector3d.ZAxis), Width = Some(Quantities.From(Repeat, doc.ModelUnits)) };

    private static IO<Seq<(double U, double V)>> Read(TexturePlacement placed, params Seq<(Point3d At, Vector3d Facing)> samples)
        => placed.Evaluate(samples).Map(static rows => rows.Map(static row => (row.Texture.X, row.Texture.Y)).Strict());

    private static void Reads((double U, double V) expected, (double U, double V) actual) {
        Assert.Equal(expected.U, actual.U, Close);
        Assert.Equal(expected.V, actual.V, Close);
    }

    // --- [ONE_START]

    [Fact]
    public async Task CoursesStayLevelOnTheWallBesideThePickedOne() {
        Seq<(double U, double V)> read = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from house in use(static () => new BoundingBox(0, 0, 0, 10, 6, 4).ToBrep())
            from laid in Placed(new MappedPlacement(TextureMappingType.BoxMapping), doc, new Point3d(3, 0, 1)).Laid(doc, None, 1, [(house, Transform.Identity)])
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
    public async Task ATowerAndADomeTakeTheirCoursesFromThePointPickedOnAWall() {
        Point3d start = new(3, 0, 1);
        const double Tower = 3d;
        const double Dome = 4d;
        (Seq<(double U, double V)> tower, Seq<(double U, double V)> dome) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            Point3d axis = new(20, 10, 0);
            Vector3d near = new(start.X - axis.X, start.Y - axis.Y, 0);
            _ = near.Unitize();
            Vector3d right = Vector3d.CrossProduct(Vector3d.ZAxis, near);
            Point3d center = new(3, 20, 8);
            Vector3d raised = Math.Cos(Repeat / Dome) * -Vector3d.YAxis + Math.Sin(Repeat / Dome) * Vector3d.ZAxis;
            return from drum in use(() => new Cylinder(new Circle(new Plane(axis, Vector3d.ZAxis), Tower), 8).ToBrep(capBottom: false, capTop: false))
                   from profile in use(() => new ArcCurve(new Arc(new Plane(center, Vector3d.XAxis, Vector3d.ZAxis), Dome, Math.PI / 2)))
                   from shell in use(() => RevSurface.Create(profile, new Line(center, Vector3d.ZAxis)))
                   from cap in use(shell.ToBrep)
                   from around in Placed(new MappedPlacement(TextureMappingType.CylinderMapping), doc, start).Laid(doc, None, 1, [(drum, Transform.Identity)])
                   from over in Placed(new UnfoldedPlacement(), doc, start).Laid(doc, None, 1, [(cap, Transform.Identity)])
                   from first in Read(around[0], (axis + new Vector3d(0, 0, 1) + Tower * near, near),
                       (axis + new Vector3d(0, 0, 3) + Tower * (Math.Cos(Repeat / Tower) * near + Math.Sin(Repeat / Tower) * right), near))
                   from second in Read(over[0], (center - Dome * Vector3d.YAxis, -Vector3d.YAxis), (center + Dome * raised, raised))
                   select (first, second);
        }));
        Reads((0, 0), tower[0]);
        Reads((1, 1), tower[1]);
        Reads((0, 3.5), dome[0]);
        Reads((0, 4.5), dome[1]);
    }

    [Fact]
    public async Task AWidthThatClosesAroundATowerMeetsItselfOnTheFarSide() {
        const double Radius = 3d;
        Seq<(double U, double V)> read = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from drum in use(static () => new Cylinder(new Circle(Plane.WorldXY, Radius), 8).ToBrep(capBottom: false, capTop: false))
            let placement = Placed(new MappedPlacement(TextureMappingType.CylinderMapping), doc, new Point3d(0, -Radius, 1)).Closing(Quantities.From(2 * Math.PI * Radius, doc.ModelUnits))
            from laid in placement.Laid(doc, None, 1, [(drum, Transform.Identity)])
            from rows in Read(laid[0], (new Point3d(1e-9, Radius, 1), Vector3d.YAxis), (new Point3d(-1e-9, Radius, 1), Vector3d.YAxis))
            select rows));
        Assert.Equal(9, Math.Abs(read[0].U - read[1].U), Close);
    }

    [Theory]
    [InlineData(1, 0, 1, 0)]
    [InlineData(-1, 0, 1, 0)]
    [InlineData(0, 1, 1, 0)]
    [InlineData(-10, -1, 10, 1)]
    [InlineData(0, 0, 1, 0)]
    public async Task APickedEdgeCarriesTheCoursesOrTheJointsWhicheverIsNearer(double across, double up, double courseAcross, double courseUp) {
        Vector3d course = await RhinoHost.RunAsync(IO.lift(() =>
            (new MappedPlacement(TextureMappingType.PlaneMapping) { Frame = new Plane(s_start, Vector3d.ZAxis, -Vector3d.XAxis) }).Aligned(new Vector3d(across, 0, up)).Frame.XAxis).OnMainThread);
        Vector3d expected = new(courseAcross, 0, courseUp);
        Assert.Equal(0, Vector3d.VectorAngle(expected, course), RhinoMath.SqrtEpsilon * 10);
    }

    [Fact]
    public async Task AFaceItsCallerStatesReadsBackInItsOwnRepeat() {
        Seq<(double U, double V)> read = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from wall in use(static () => new BoundingBox(0, 0, 0, 10, 1, 4).ToBrep())
            let front = new PlacedFace(new Plane(new Point3d(1, 0, 0), Vector3d.XAxis, Vector3d.ZAxis), new Interval(-1, 9), new Interval(0, 4)) { Repeat = new Vector2d(2, 1) }
            let side = new PlacedFace(new Plane(new Point3d(10, 0.5, 0), Vector3d.YAxis, Vector3d.ZAxis), new Interval(-0.5, 0.5), new Interval(0, 4)) { Repeat = new Vector2d(4, 1) }
            from laid in new MappedPlacement(TextureMappingType.MeshMappingPrimitive) { Faces = [front, side] }.Laid(doc, None, 1, [(wall, Transform.Identity)])
            from rows in Read(laid[0], (new Point3d(5, 0, 2), -Vector3d.YAxis), (new Point3d(10, 0.75, 3), Vector3d.XAxis))
            select rows));
        Reads((2, 2), read[0]);
        Reads((0.0625, 3), read[1]);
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

    // --- [WHAT_LASTS]

    [Fact]
    public async Task CoursesHoldFromWallToWallThroughAMoveAReopenedFileAndANewWindow() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string path = Path.Join(folder.FullName, "walls.3dm");
        (Guid tall, Guid low, Transform moved) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from first in use(static () => new BoundingBox(0, 0, 0, 10, 1, 4).ToBrep())
            from second in use(static () => new BoundingBox(9, 1, 0, 10, 6, 3).ToBrep())
            let ids = Seq(doc.Objects.AddBrep(first), doc.Objects.AddBrep(second))
            from laid in Placed(new UnfoldedPlacement(), doc, s_start).Laid(doc, None, 1, [(first, Transform.Identity), (second, Transform.Identity)])
            from assigned in ids.Zip(laid).Strict().IterM(row => Calls.Of(() => doc.Objects.FindId(row.First)).Bind(row.Second.Assign))
            let motion = Transform.Translation(100, 50, 7) * Transform.Rotation(0.4, Vector3d.ZAxis, Point3d.Origin)
            let gone = ids.Map(id => doc.Objects.Transform(id, motion, deleteOriginal: true)).Strict()
            from written in RhinoHost.Write(doc, path)
            select (gone[0], gone[1], motion)));

        await RhinoHost.RunAsync(use(() => RhinoDoc.OpenHeadless(path)).Bind(doc => {
            IO<(double U, double V)> At(Guid id, Point3d point)
                => from owner in Calls.Of(() => doc.Objects.FindId(id))
                   from held in TexturePlacement.Read(owner)
                   from rows in Read(held[0], (moved * point, Vector3d.Zero))
                   select rows[0];

            return from onFirst in At(tall, new Point3d(10, 0.5, 2))
                   from onSecond in At(low, new Point3d(10, 4, 2))
                   from cut in Calls.Of(() => Brep.CreateBooleanDifference([Moved(new BoundingBox(0, 0, 0, 10, 1, 4))], [Moved(new BoundingBox(3, -1, 1, 6, 2, 3))], doc.ModelAbsoluteTolerance)?[0])
                   from replaced in Calls.Accepted(() => doc.Objects.Replace(tall, cut))
                   from renewed in UnfoldedPlacement.Renew(doc, "Lay the window", [tall, low])
                   from again in UnfoldedPlacement.Renew(doc, "Lay the window", [tall, low])
                   from front in At(tall, new Point3d(7, 0, 2))
                   from left in At(tall, new Point3d(3, 0.5, 2))
                   from right in At(tall, new Point3d(6, 0.5, 2))
                   from beside in At(low, new Point3d(10, 4, 2))
                   from told in IO.lift(() => {
                       Reads((3.75, 1), onFirst);
                       Reads((5.5, 1), onSecond);
                       Assert.Equal((1, 0), (renewed, again));
                       Reads((2, 1), front);
                       Reads((0.25, 1), left);
                       Reads((1.25, 1), right);
                       Reads((5.5, 1), beside);
                   })
                   select told;

            Brep Moved(BoundingBox box) {
                Brep brep = box.ToBrep();
                _ = brep.Transform(moved);
                return brep;
            }
        }).Bracket().OnMainThread);
    }

    // --- [LETTERING]

    [Fact]
    public async Task OneInscriptionReadsOnAcrossThreeStones() {
        Seq<double> read = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from ids in IO.lift(() => toSeq(Enumerable.Range(0, 3)).Map(index => doc.Objects.AddBox(new Box(new BoundingBox(index, 0, 0, index + 0.99, 0.2, 1)))).Strict())
            from picture in Contents.Pending(Contents.Create(doc, new ContentSource.Type(ContentUuids.BitmapTextureType)))
            from laid in new DecalPlacement(new Plane(Point3d.Origin, Vector3d.XAxis, Vector3d.ZAxis), Quantities.From(3, doc.ModelUnits), Quantities.From(0.5, doc.ModelUnits)).Assign(doc, picture, ids)
            from rows in ids.Map((id, index) => (Id: id, Index: index)).Strict().MapM(row =>
                from stone in Calls.Of(() => doc.Objects.FindId(row.Id))
                from decal in use(() => Assert.Single(stone.Attributes.Decals))
                from mapping in use(decal.GetTextureMapping)
                from u in IO.lift(() => {
                    Assert.Equal(DecalProjection.Forward, decal.Projection);
                    Assert.NotEqual(0, mapping.Evaluate(new Point3d(row.Index + 0.5, 0, 0.25), -Vector3d.YAxis, out Point3d texture));
                    Assert.Equal(0.5, texture.Y, Close);
                    return texture.X;
                })
                select u)
            select rows));
        Assert.All(Enumerable.Range(0, 3), stone => Assert.Equal((stone + 0.5) / 3, read[stone], Close));
    }
}
