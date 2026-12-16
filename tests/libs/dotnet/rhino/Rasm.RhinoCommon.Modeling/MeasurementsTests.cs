using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MeasurementsTests {

    // --- [VOLUMES]

    [Fact]
    public Task WeightedVolumeIsDensityTimesPlacementsTimesVolumeAroundTheMeanPlacement()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size, Gen.Int[1, 100], Gen.Int[1, 4], ModelGrid.Size).SampleAsync(static async (x, y, z, density, count, spacing) => {
            using Brep? built = new Box(new BoundingBox(0, 0, 0, x, y, z)).ToBrep();
            Brep box = Assert.IsType<Brep>(built);
            Seq<Transform> placements = toSeq(Enumerable.Range(0, count)).Map(at => Transform.Translation(at * spacing, 0, 0)).Strict();
            using MassReport<VolumeMassProperties> report = await RhinoHost.RunAsync(
                MassProperties.Volume.Run(ModelGrid.Model, [new MassSubject(box) { Density = density * 0.1, Placements = placements }]));
            VolumeMassProperties weighted = Assert.Single(report.Total.ToSeq());
            Assert.Equal(count, report.Parts.Bind(static placed => placed).Count);
            Assert.Equal(density * 0.1 * count * x * y * z, weighted.Volume, density * 0.1 * count * box.GetArea() * ModelGrid.Model.Absolute);
            Assert.InRange(weighted.Centroid.DistanceTo(new Point3d(x / 2 + (count - 1) * spacing / 2, y / 2, z / 2)), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public Task StretchedPlacementScalesTheVolumeByItsFactors()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size, Gen.Int[100, 10_000].Select(static units => units / 1000d).Array[3])
            .SampleAsync(static async (x, y, z, factors) => {
                using Brep box = new Box(new BoundingBox(0, 0, 0, x, y, z)).ToBrep();
                using MassReport<VolumeMassProperties> report = await RhinoHost.RunAsync((MassProperties.Volume with { FirstMoments = false })
                    .Run(ModelGrid.Model, [new MassSubject(box) { Placements = [Transform.Scale(Plane.WorldXY, factors[0], factors[1], factors[2])] }]));
                VolumeMassProperties weighted = Assert.Single(report.Total.ToSeq());
                (double sx, double sy, double sz) = (factors[0] * x, factors[1] * y, factors[2] * z);
                Assert.Equal(sx * sy * sz, weighted.Volume, 2 * (sx * sy + sy * sz + sz * sx) * ModelGrid.Model.Absolute);
            });

    // --- [DENSITY]

    [Fact]
    public async Task ZeroDensityIsAccepted() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 1, 1, 1)).ToBrep();
        using MassReport<VolumeMassProperties> report = await RhinoHost.RunAsync(MassProperties.Volume.Run(ModelGrid.Model, [new MassSubject(box) { Density = 0d }]));
        Assert.Single(Assert.Single(report.Parts));
        Assert.True(report.Total.IsNone);
    }

    [Theory]
    [InlineData(-double.Epsilon)]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NegativeInfinity)]
    public async Task DensityPastZeroOrNotFiniteFailsAsOutOfRange(double density) {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 1, 1, 1)).ToBrep();
        Fin<MassReport<VolumeMassProperties>> run = await RhinoHost.RunSafeAsync(MassProperties.Volume.Run(ModelGrid.Model, [new MassSubject(box) { Density = density }]));
        Assert.Equal(RhinoReason.OutOfRange, run.RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }
}
