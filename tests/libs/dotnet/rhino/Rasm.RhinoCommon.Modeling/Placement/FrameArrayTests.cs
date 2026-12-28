using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FrameArrayTests {

    // --- [GRID]

    [Fact]
    public async Task GridCopiesAdvanceAlongTheFirstAxisFirstAndOwnTheirGeometry() {
        using LineCurve original = new(Point3d.Origin, new Point3d(2, 0, 0));
        FrameArray.Grid grid = new(Plane.WorldXY, [(new Vector3d(0, 4, 0), 3), (new Vector3d(-3, 0, 7), 2)]);
        using (Shapes<GeometryBase> copies = await RhinoHost.RunAsync(new Arrayed(grid, Plane.WorldXY).Run(ModelGrid.Model, original))) {
            Assert.Equal(6, copies.Values.Count);
            Assert.All(copies.Values, static (geometry, index) => {
                Curve copy = Assert.IsType<Curve>(geometry, exactMatch: false);
                Point3d start = new(-3 * (index / 3), 4 * (index % 3), 7 * (index / 3));
                RhinoHost.PointsClose(start, copy.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(start + 2d * Vector3d.XAxis, copy.PointAtEnd, ModelGrid.Model.Absolute);
            });
        }

        Assert.Equal(2d, original.GetLength(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public void AZeroAxisCountReportsItsPositionBeforeExpandingTheGrid() {
        FrameArray.Grid grid = new(Plane.WorldXY, [(Vector3d.XAxis, 3), (Vector3d.YAxis, 0)]);

        Assert.Equal(Some(1), Expect.FailedReason(grid.Stations(ModelGrid.Model), RhinoReason.OutOfRange).Index);
    }

    // --- [POLAR]

    [Fact]
    public void AnUnsetSweepCannotPlaceCopies() {
        FrameArray.Polar array = new(Plane.WorldXY, new Line(Point3d.Origin, Vector3d.ZAxis), 3, RhinoMath.UnsetValue);
        Assert.Equal(array, Expect.FailedReason(array.Stations(ModelGrid.Model), RhinoReason.OutOfRange).Subject);
    }

    [Fact]
    public void APartialSweepIncludesItsEndAndAFullTurnDoesNotDuplicateItsSeam()
        => Gen.Int[3, 12].Select(Gen.OneOf(Gen.Double[-0.9d, -0.2d], Gen.Double[0.2d, 0.9d], Gen.Const(-1d), Gen.Const(1d)))
            .Sample(static (count, turns) => {
                Point3d axisOrigin = new(5d, -2d, 3d);
                Plane start = Plane.WorldXY with { Origin = axisOrigin + new Vector3d(7d, 0d, 4d) };
                Line axis = new(axisOrigin, axisOrigin + Vector3d.ZAxis);
                Seq<Station> stations = new FrameArray.Polar(start, axis, count, turns * double.Tau).Stations(ModelGrid.Model).ThrowIfFail();
                double sector = turns * double.Tau / (double.Abs(turns) is 1d ? count : count - 1);

                Assert.Equal(count, stations.Count);
                Assert.All(stations, (station, index) => {
                    (double sin, double cos) = double.SinCos(sector * index);
                    RhinoHost.PointsClose(axisOrigin + new Vector3d(7d * cos, 7d * sin, 4d), station.Frame.Origin, ModelGrid.Model.Absolute);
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
        Assert.NotNull(sheet);
        using LineCurve path = new(new Point3d(0, 2, 0), new Point3d(8, 2, 0));
        using Point mark = new(new Point3d(4, 2, 1));
        Atom<Seq<bool>> samples = Atom(Seq<bool>());
        LawPlacement placement = new() {
            Scale = new Law(_ => {
                samples.Swap(rows => rows.Add(RhinoApp.IsOnMainThread));
                return 1d;
            }),
        };
        Spacing spacing = new Spacing.Count(3);
        Fin<Unit> result = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddBrep(sheet))
            let owner = Assert.IsType<Brep>(doc.Objects.FindGeometry(id))
            let rail = new Rail.Surface(path, owner.Trims[0])
            let work = morph
                ? new Morph.Along(rail, rail, spacing) { Placement = placement }.With(ModelGrid.Model, prepared => prepared.Points([mark.Location])).Map(unit)
                : Scopes.Acquired(new Arrayed(new FrameArray.Along(rail, spacing), Plane.WorldXY) { Placement = placement }
                    .Run(ModelGrid.Model, mark)).Map(unit).Bracket()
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
            const int Samples = 24;
            Point3d[] points = [.. Enumerable.Range(0, Samples).Select(step => {
                double angle = step * double.Tau / Samples;
                (double sin, double cos) = double.SinCos(angle);
                return place * new Point3d(20d * cos, 12d * sin, rise * double.Sin(2d * angle));
            })];
            using Curve path = Curve.CreateInterpolatedCurve(points.Append(points[0]), 3, CurveKnotStyle.ChordPeriodic);
            Assert.NotNull(path);
            Assert.True(path.IsClosed);
            Spacing.Count spacing = new(96);
            Seq<Station> stations = new FrameArray.Along(path, spacing).Stations(ModelGrid.Model).ThrowIfFail();

            Assert.Equal(spacing.Stations, stations.Count);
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
    public void PolyhedralSymmetriesPreserveDistancesAndAreClosedUnderComposition()
        => Gen.OneOf((PointGroup.T, 12, 0), (PointGroup.Td, 24, 12), (PointGroup.Th, 24, 12),
                (PointGroup.O, 24, 0), (PointGroup.Oh, 48, 24), (PointGroup.I, 60, 0), (PointGroup.Ih, 120, 60))
            .SelectMany(static group => Gen.Int[0, group.Item2 - 1].Select(Gen.Int[0, group.Item2 - 1],
                (first, second) => (group, first, second)))
            .Sample(static sample => {
                ((PointGroup group, int order, int reflections), int first, int second) = sample;
                Seq<Transform> symmetries = group.Elements;
                Assert.Equal(order, symmetries.Count);
                Assert.Equal(reflections, symmetries.Count(static symmetry => symmetry.Determinant < 0d));
                Transform symmetry = symmetries[first];
                Assert.Equal(Point3d.Origin, symmetry * Point3d.Origin);
                Vector3d x = symmetry * Vector3d.XAxis;
                Vector3d y = symmetry * Vector3d.YAxis;
                Vector3d z = symmetry * Vector3d.ZAxis;
                Assert.All(Seq(x.Length, y.Length, z.Length), static length => Assert.Equal(1d, length, RhinoMath.SqrtEpsilon));
                Assert.All(Seq(x * y, y * z, z * x), static dot => Assert.Equal(0d, dot, RhinoMath.SqrtEpsilon));
                Transform composed = symmetry * symmetries[second];
                Seq<Point3d> frame = [Point3d.Origin, new(1, 0, 0), new(0, 1, 0), new(0, 0, 1)];
                Assert.Single(symmetries, candidate => frame.ForAll(point => (candidate * point).DistanceTo(composed * point) <= RhinoMath.SqrtEpsilon));
            });
}
