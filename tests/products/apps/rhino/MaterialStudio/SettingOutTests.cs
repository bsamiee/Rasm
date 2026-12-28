using MaterialStudio.Surfaces;
using NetTopologySuite.Geometries;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class SettingOutTests(Fixtures fixtures) {
    private const double Tolerance = 0.01;
    private const double Repeat = 750d;

    private static readonly LaidRepeat s_running = new(new LaidUnits(UnitsNet.Length.FromMillimeters(Repeat), toSeq(Enumerable.Range(0, 30)).Map(static index => {
        (int course, int place) = int.DivRem(index, 3);
        double left = 250d * place + 125d * (course % 2);
        return new LaidUnit((uint)index + 1u, GeometryFactory.Default.CreatePolygon([
            new(left / Repeat, 75d * course / Repeat), new((left + 240d) / Repeat, 75d * course / Repeat), new((left + 240d) / Repeat, (75d * course + 65d) / Repeat),
            new(left / Repeat, (75d * course + 65d) / Repeat), new(left / Repeat, 75d * course / Repeat),
        ]));
    }).Strict(), []), Repeat);

    private static Seq<Point2d> Rectangle(double left, double foot, double right, double top) => [new(left, foot), new(right, foot), new(right, top), new(left, top)];

    private static WallFace Face(Plane frame, params Seq<Seq<Point2d>> loops) => new(SurfaceTarget.Whole(Guid.NewGuid()), frame, loops);

    private static SettingOut Run(params Seq<WallFace> faces) => new(faces, [], LengthUnit.Millimeters, Tolerance);

    private static Plane Front => new(Point3d.Origin, Vector3d.XAxis, Vector3d.ZAxis);

    // --- [CUTS]

    [Fact]
    public void AWallOfTenBricksCutsOnlyTheHalvesThatEndEveryOtherCourse() {
        (Seq<CutUnit> whole, Seq<CutUnit> cut) = Run(Face(Front, Rectangle(0d, 0d, 2490d, 740d))).Cuts(s_running).Partition(static unit => unit.Whole);

        Assert.Equal(5 * 10 + 5 * 9, whole.Count);
        Assert.Equal(5 * 2, cut.Count);
        Assert.All(cut, static unit => Assert.Equal(115d, unit.Length, Tolerance));
    }

    [Fact]
    public void AStartDraggedOffTheModuleMovesToTheNearestThatCutsNothingUnderHalfABrick() {
        SettingOut dragged = Run(Face(Front, Rectangle(0d, 0d, 3000d, 1500d), Rectangle(1000d, 600d, 2000d, 1200d))) with { Along = 60d };
        SettingOut eased = dragged.Eased(s_running);

        Assert.True(dragged.Least(s_running) < 60d);
        Assert.True(eased.Least(s_running) > 110d);
        Assert.InRange(eased.Along, 0d, 125d);
    }

    [Fact]
    public void TheRepeatCentersOnThePierBetweenTwoOpenings() {
        Seq<(double At, string Name)> lines = Run(Face(Front, Rectangle(0d, 0d, 4000d, 1500d), Rectangle(600d, 600d, 1400d, 1200d), Rectangle(2300d, 600d, 3100d, 1200d)))
            .Uprights(Some(s_running));

        Assert.Equal(1850d - 120d, Assert.Single(lines, static line => line.Name.StartsWith("Brick centered", StringComparison.Ordinal)).At, Tolerance);
        Assert.Equal(1850d + 5d, Assert.Single(lines, static line => line.Name.StartsWith("Joint centered", StringComparison.Ordinal)).At, 0.5);
    }

    // --- [CORNERS]

    [Fact]
    public void AStartAtTheCornerWithHalfABrickOfShiftTurnsItInHeadersAndSawsNothingThere() {
        SettingOut held = Run(Face(Front, Rectangle(0d, 0d, 2490d, 740d)),
            Face(new Plane(new Point3d(2490d, -2490d, 0d), Vector3d.YAxis, Vector3d.ZAxis), Rectangle(2490d, 0d, 4980d, 740d))) with { Along = 2490d, Return = 115d };
        (Seq<CutUnit> turned, Seq<CutUnit> sawn) = held.Cuts(s_running).Filter(static unit => !unit.Whole).Partition(static unit => unit.Turns);

        Assert.Equal((5 + 5, 5 + 5), (turned.Count, sawn.Count));
        Assert.All(turned + sawn, static unit => Assert.Equal(115d, unit.Length, Tolerance));
    }

    [Fact]
    public async Task ABondSetOutAroundACornerReadsBackFromTheFileWhereItWasStarted() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        MaterialFinish finish = DesignMaterial.Definition.Default;
        (SettingOut given, SettingOut read, int materials) = await RhinoHost.RunAsync((
            from units in DocumentUnits.Read(doc)
            from laid in LaidUnits.Read(doc, finish, UnitsNet.Length.FromMillimeters(1d)).Map(static found => found.Laid)
            from walls in IO.lift(() => {
                using Brep solid = new Box(Plane.WorldXY, new Interval(0d, 6d), new Interval(0d, 4d), new Interval(0d, 3d)).ToBrep();
                Guid id = doc.Objects.AddBrep(solid);
                return toSeq(solid.Faces).Filter(static face => face.PointAt(face.Domain(0).Mid, face.Domain(1).Mid) is { Y: < 0.01 } or { X: > 5.99 })
                    .Map(face => new SurfaceTarget(id, face.ComponentIndex())).Strict();
            })
            from run in SettingOut.Read(doc, units, walls).Bind(static found => IO.lift(found.ToFin(Errors.None)))
            let start = run.With(finish, laid) with { Along = run.Along + 0.05, Up = 0.03, Return = 0.06 }
            let row = start.On(finish, start.Walls().IfNone(new MaterialTarget.Ground()))
            from material in row.Target.Assign(doc, row.Appearance, row.Placement)
            from worn in MaterialAppearance.Read(material).Map(static held => Assert.IsType<MaterialFinish>(held))
            from again in SettingOut.Read(doc, units, walls, Some((worn, laid))).Bind(static found => IO.lift(found.ToFin(Errors.None)))
            select (start, again, doc.RenderMaterials.Count)).OnMainThread);

        double side = Quantities.As(finish.Width, given.Units);
        Assert.Equal((1, 2), (materials, read.Faces.Count));
        Assert.Equal(0d, double.Ieee754Remainder(read.Along - (given.Along - given.Return), side), 1e-4);
        Assert.Equal(0d, double.Ieee754Remainder(read.Up - given.Up, side), 1e-4);
        Assert.Equal(given.Return, read.Return, 1e-4);
    }
}
