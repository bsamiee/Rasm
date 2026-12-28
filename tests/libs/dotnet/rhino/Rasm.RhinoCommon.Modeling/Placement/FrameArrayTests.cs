using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FrameArrayTests {

    // --- [ARRAYS]

    [Fact]
    public async Task GridCopiesAdvanceAlongTheFirstAxisFirst() {
        using LineCurve original = new(Point3d.Origin, new Point3d(2, 0, 0));
        FrameArray.Grid grid = new(Plane.WorldXY, [(new Vector3d(0, 4, 0), 3), (new Vector3d(-3, 0, 7), 2)]);
        using Shapes<GeometryBase> copies = await RhinoHost.RunAsync(new Arrayed(grid, Plane.WorldXY).Run(ModelGrid.Model, original));
        Assert.Equal(6, copies.Values.Count);
        Assert.All(copies.Values, static (geometry, index) => RhinoHost.PointsClose(
            new Point3d(2 - 3 * (index / 3), 4 * (index % 3), 7 * (index / 3)), Assert.IsType<Curve>(geometry, exactMatch: false).PointAtEnd, ModelGrid.Model.Absolute));
    }

    [Fact]
    public void APartialSweepIncludesItsEndAndAFullTurnDoesNotDuplicateItsSeam()
        => Gen.Int[3, 12].Select(Gen.OneOf(Gen.Double[-0.9d, -0.2d], Gen.Double[0.2d, 0.9d], Gen.Const(-1d), Gen.Const(1d)))
            .Sample(static (count, turns) => {
                Point3d center = new(5d, -2d, 3d);
                FrameArray.Polar array = new(Plane.WorldXY with { Origin = center + new Vector3d(7d, 0d, 4d) }, new Line(center, center + Vector3d.ZAxis), count, turns * double.Tau);
                Seq<Station> stations = array.Stations(ModelGrid.Model).ThrowIfFail();
                double sector = turns * double.Tau / (double.Abs(turns) is 1d ? count : count - 1);
                Assert.Equal(count, stations.Count);
                Assert.All(stations, (station, index) => {
                    (double sin, double cos) = double.SinCos(sector * index);
                    RhinoHost.PointsClose(center + new Vector3d(7d * cos, 7d * sin, 4d), station.Frame.Origin, ModelGrid.Model.Absolute);
                });
            });

    // --- [RAILS]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ADetachedPathStillNeedsRhinosThreadWhenItsFrameUsesADocumentTrim(bool morph) {
        using PlaneSurface plane = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4));
        using Brep sheet = plane.ToBrep();
        using LineCurve path = new(new Point3d(0, 2, 0), new Point3d(8, 2, 0));
        using Point mark = new(new Point3d(4, 2, 1));
        Atom<Seq<bool>> samples = Atom(Seq<bool>());
        LawPlacement placement = new() {
            Scale = new Law(_ => {
                samples.Swap(static rows => rows.Add(RhinoApp.IsOnMainThread));
                return 1d;
            }),
        };
        Spacing spacing = new Spacing.Count(3);
        Fin<Unit> result = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddBrep(sheet))
            let rail = new Rail.Surface(path, Assert.IsType<Brep>(doc.Objects.FindGeometry(id)).Trims[0])
            let work = morph
                ? new Morph.Along(rail, rail, spacing) { Placement = placement }.With(ModelGrid.Model, prepared => prepared.Points([mark.Location])).Map(unit)
                : Scopes.Acquired(new Arrayed(new FrameArray.Along(rail, spacing), Plane.WorldXY) { Placement = placement }.Run(ModelGrid.Model, mark)).Map(unit).Bracket()
            from started in Session.Detached(IO.lift(static () => Assert.False(RhinoApp.IsOnMainThread)) >> work)
            from finished in IO.liftAsync(() => started)
            select finished));
        _ = result.ThrowIfFail();
        Assert.NotEmpty(samples.Value);
        Assert.All(samples.Value, static main => Assert.True(main));
    }

    [Fact]
    public void ASaddleRailDistributesItsFrameTwistThroughItsSeam()
        => ModelGrid.Rigid.Select(Gen.Int[1, 4]).Sample(static (place, rise) => {
            Point3d[] points = [.. Enumerable.Range(0, 24).Select(step => {
                (double sin, double cos) = double.SinCosPi(step / 12d);
                return place * new Point3d(20d * cos, 12d * sin, rise * 2d * sin * cos);
            })];
            using Curve path = Curve.CreateInterpolatedCurve(points.Append(points[0]), 3, CurveKnotStyle.ChordPeriodic);
            Assert.NotNull(path);
            Assert.True(path.IsClosed);
            Seq<Station> stations = new FrameArray.Along(path, new Spacing.Count(96)).Stations(ModelGrid.Model).ThrowIfFail();
            Assert.Equal(96, stations.Count);
            Assert.All(stations, (station, index) => {
                Plane frame = station.Frame;
                Plane next = stations[(index + 1) % stations.Count].Frame;
                RhinoHost.PointsClose(path.PointAt(station.Parameter), frame.Origin, ModelGrid.Model.Absolute);
                Assert.Equal(1d, path.TangentAt(station.Parameter) * frame.ZAxis, RhinoMath.SqrtEpsilon);
                Vector3d carried = Transform.Rotation(frame.ZAxis, next.ZAxis, Point3d.Origin) * frame.XAxis;
                Assert.InRange(Vector3d.VectorAngle(carried, next.XAxis), 0d, double.Tau / stations.Count);
            });
        }, iter: 24);
}

public sealed class PointGroupTests {
    [Fact]
    public void PolyhedralSymmetriesHaveTheOrderOfTheirGroupAndAreClosedUnderComposition()
        => Gen.Int[0, 119].Select(Gen.Int[0, 119], Gen.OneOf((PointGroup.T, 12, 0), (PointGroup.Td, 24, 12), (PointGroup.Th, 24, 12),
            (PointGroup.O, 24, 0), (PointGroup.Oh, 48, 24), (PointGroup.I, 60, 0), (PointGroup.Ih, 120, 60))).Sample(static (first, second, row) => {
                (PointGroup group, int order, int reflections) = row;
                Seq<Transform> symmetries = group.Elements;
                Assert.Equal(order, symmetries.Count);
                Assert.Equal(reflections, symmetries.Count(static symmetry => symmetry.IsRigid(RhinoMath.SqrtEpsilon) is TransformRigidType.RigidReversing));
                Assert.DoesNotContain(symmetries, static symmetry => symmetry.IsRigid(RhinoMath.SqrtEpsilon) is TransformRigidType.NotRigid);
                Transform composed = symmetries[first % order] * symmetries[second % order];
                Seq<Point3d> frame = [Point3d.Origin, new(1, 0, 0), new(0, 1, 0), new(0, 0, 1)];
                Assert.Single(symmetries, candidate => frame.ForAll(point => (candidate * point).DistanceTo(composed * point) <= RhinoMath.SqrtEpsilon));
            });
}
