using MaterialStudio.Editing;
using MaterialStudio.Surfaces;
using Rasm.Geometry.Curves;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class SettingOutTests(Fixtures fixtures) {
    private const double Tolerance = 0.01;
    private const double Repeat = 750d;

    private static MaterialFinish Running => new(MaterialDesign.Of("wall", MaterialPresets.material_units_brick)
        .Bind(static brick => UnitLayout.Of(brick)[0].Length.Member.Written(brick, 0.24d)).ThrowIfFail()) { Placed = Some(UnitsNet.Length.FromMillimeters(Repeat)) };

    private static WallFace Face(Plane frame, ArcPolygon wall) => new(SurfaceTarget.Whole(Guid.NewGuid()), frame, wall, Tolerance);

    private static SettingOut Run(params Seq<WallFace> faces) => new(faces, [], LengthUnit.Millimeters, Tolerance);

    private static Plane Front => new(Point3d.Origin, Vector3d.XAxis, Vector3d.ZAxis);

    private static Task<LaidRun> LaidAsync(SettingOut held) => RhinoHost.RunAsync(LaidBond.Read(Running, held.Units).Bind(bond => held.Laid(Running, bond)));

    [Fact]
    public async Task AWallOfTenBricksCutsOnlyTheHalvesThatEndEveryOtherCourseAndBuysTwoOfThemAsOne() {
        LaidRun run = await LaidAsync(Run(Face(Front, ArcPolygon.Rectangle(0d, 0d, 2490d, 740d))));

        Assert.Equal((5 * 10 + 5 * 9, 5 * 2, 5 * 10 + 5 * 9 + 5), (run.Whole, run.Cuts.Count, run.Bought));
        Assert.All(run.Cuts, static cut => Assert.Equal(115d, cut.Length, Tolerance));
    }

    [Fact]
    public async Task AStartAtTheCornerWithHalfABrickOfShiftTurnsItInHeadersSawsNothingThereAndBuysEachQuoinOnce() {
        LaidRun run = await LaidAsync(Run(Face(Front, ArcPolygon.Rectangle(0d, 0d, 2490d, 740d)),
            Face(new Plane(new Point3d(2490d, -2490d, 0d), Vector3d.YAxis, Vector3d.ZAxis), ArcPolygon.Rectangle(2490d, 0d, 4980d, 740d))) with { Along = 2490d, Return = 115d });

        Assert.Equal((10 * 19, 5 + 5, 10 * 19 + 5), (run.Whole, run.Cuts.Count, run.Bought));
        Assert.All(run.Cuts, static cut => Assert.Equal(115d, cut.Length, Tolerance));
    }

    [Fact]
    public async Task ABondSetOutAroundACornerReadsBackFromTheFileWhereItWasStartedWithTheSamePieces() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        MaterialFinish finish = DesignMaterial.Definition.Default;
        (SettingOut given, LaidRun shaded, SettingOut read, LaidRun standing, int materials) = await RhinoHost.RunAsync((
            from units in DocumentUnits.Read(doc)
            from bond in LaidBond.Read(finish, units.Length)
            from walls in IO.lift(() => {
                using Brep solid = new Box(Plane.WorldXY, new Interval(0d, 6d), new Interval(0d, 4d), new Interval(0d, 3d)).ToBrep();
                Guid id = doc.Objects.AddBrep(solid);
                return toSeq(solid.Faces).Filter(static face => face.PointAt(face.Domain(0).Mid, face.Domain(1).Mid) is { Y: < 0.01 } or { X: > 5.99 })
                    .Map(face => new SurfaceTarget(id, face.ComponentIndex())).Strict();
            })
            from run in SettingOut.Read(doc, units, walls).Bind(static found => IO.lift(found.ToFin(Errors.None)))
            let start = run.With(finish, bond) with { Along = run.Along + 0.05, Up = 0.03, Return = 0.06 }
            from shaded in start.Laid(finish, bond)
            let row = start.On(finish, start.Walls().IfNone(new MaterialTarget.Ground()))
            from material in row.Target.Assign(doc, row.Appearance, row.Placement)
            from worn in MaterialAppearance.Read(material).Map(static held => Assert.IsType<MaterialFinish>(held))
            from again in SettingOut.Read(doc, units, walls, Some((worn, Fin.Succ(bond)))).Bind(static found => IO.lift(found.ToFin(Errors.None)))
            from reached in row.Target.Reached(doc)
            from standing in LaidRun.Worn(doc, units, worn, reached)
            select (start, shaded, again, standing, doc.RenderMaterials.Count)).OnMainThread);

        double side = Quantities.As(finish.Width, given.Units);
        Assert.Equal((1, 2), (materials, read.Faces.Count));
        Assert.Equal(0d, double.Ieee754Remainder(read.Along - (given.Along - given.Return), side), 1e-4);
        Assert.Equal(0d, double.Ieee754Remainder(read.Up - given.Up, side), 1e-4);
        Assert.Equal(given.Return, read.Return, 1e-4);
        Assert.Equal((shaded.Whole, shaded.Cuts.Count, shaded.Bought), (standing.Whole, standing.Cuts.Count, standing.Bought));
        Seq<Point3d> places = Middles(standing);
        Assert.All(Middles(shaded), middle => Assert.InRange(places.Min(place => place.DistanceTo(middle)), 0d, 1e-3));

        static Seq<Point3d> Middles(LaidRun run) => run.Faces.Bind(static face => face.Pieces.Map(piece => face.Standing * new Point3d(piece.Middle.Real, piece.Middle.Imaginary, 0d))).Strict();
    }
}
