using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    public async Task ADetachedPathStillNeedsRhinosThreadWhenItsFrameUsesADocumentTrim(bool morph) {
        using PlaneSurface plane = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4));
        using Brep sheet = plane.ToBrep();
        using LineCurve path = new(new Point3d(0, 2, 0), new Point3d(8, 2, 0));
        using Point mark = new(new Point3d(4, 2, 1));
        Atom<Seq<bool>> samples = Atom(Seq<bool>());
        LawPlacement placement = new() {
            Scale = new Law.Function(_ => {
                samples.Swap(rows => rows.Add(RhinoApp.IsOnMainThread));
                return 1d;
            }),
        };
        Spacing spacing = new Spacing.Count(3);
        Fin<Unit> result = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddBrep(sheet))
            let owner = Assert.IsType<Brep>(doc.Objects.FindGeometry(id))
            let rail = new Rail(path) { Alignment = new Alignment.Surface(owner.Trims[0]) }
            let work = morph
                ? new Morph.Along(rail, rail, spacing) { Placement = placement }.Points(ModelGrid.Model, [mark.Location]).Map(unit)
                : Scopes.Acquired(new Arrayed(new FrameArray.Along(rail, spacing), Plane.WorldXY) { Placement = placement }
                    .Run(ModelGrid.Model, mark)).Map(unit).Bracket()
            from started in Session.Detached(work)
            from finished in IO.liftAsync(() => started)
            select finished));
        _ = result.ThrowIfFail();
        Assert.NotEmpty(samples.Value);
        Assert.All(samples.Value, static main => Assert.True(main));
    }

    [Fact]
    public void AClosedRailDistributesFrameTwistThroughItsSeam()
        => ModelGrid.Rigid.Select(Gen.Int[1, 4], Gen.Int[1, 3]).Sample(static (place, rise, waves) => {
            using Curve path = Assert.IsType<Curve>(Curve.CreateInterpolatedCurve(Enumerable.Range(0, 25).Select(step => {
                double angle = step % 24 * double.Tau / 24d;
                (double sin, double cos) = double.SinCos(angle);
                return place * new Point3d(20d * cos, 12d * sin, rise * double.Sin(waves * angle));
            }), 3, CurveKnotStyle.ChordPeriodic), exactMatch: false);
            Seq<Plane> frames = new FrameArray.Along(new Rail(path), new Spacing.Count(96)).Stations(ModelGrid.Model).ThrowIfFail()
                .Map(static station => station.Frame).Strict();

            Assert.Equal(96, frames.Count);
            Assert.All(frames.AsEnumerable().Zip(frames.Tail.Add(frames[0])), static pair => {
                Vector3d carried = Transform.Rotation(pair.First.ZAxis, pair.Second.ZAxis, Point3d.Origin) * pair.First.XAxis;
                double twist = Vector3d.VectorAngle(carried, pair.Second.XAxis);
                Assert.InRange(twist, 0d, double.Tau / 96d);
            });
        }, iter: 24);
}
