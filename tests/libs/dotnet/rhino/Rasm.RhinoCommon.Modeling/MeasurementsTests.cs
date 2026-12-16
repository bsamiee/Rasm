using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class MeasurementsTests {
    [Fact]
    public Task MixedDensitiesAndNonuniformScalePutTheCenterOfMassAtTheWeightedCentroid()
        => Gen.Int[1, 9].Select(Gen.Int[2, 6], Gen.Int[2, 10], ModelGrid.Offset).SampleAsync(static async (density, scale, weight, offset) => {
            using Brep box = new Box(new BoundingBox(-1, -2, -3, 1, 2, 3)).ToBrep();
            Transform shift = Transform.Translation(offset);
            using MassReport<VolumeMassProperties> report = await RhinoHost.RunAsync(MassProperties.Volume.Run(ModelGrid.Model, [
                new MassSubject(box) { Density = density, Placements = [shift, shift * Transform.Translation(6, 0, 0)] },
                new MassSubject(box) { Density = 0d, Placements = [Transform.Translation(0, 0, 1000)] },
                new MassSubject(box) { Density = weight, Placements = [shift * Transform.Translation(0, 8, 0) * Transform.Scale(Plane.WorldXY, 1, 1, scale)] },
            ]));
            VolumeMassProperties total = Assert.Single(report.Total.ToSeq());
            double combined = 2d * density + weight * scale;
            Assert.Equal(48d * combined, total.Volume, combined * box.GetArea() * ModelGrid.Model.Absolute);
            Point3d center = new Point3d(6d * density / combined, 8d * weight * scale / combined, 0) + offset;
            Assert.InRange(total.Centroid.DistanceTo(center), 0d, ModelGrid.Model.Absolute);
            Assert.Equal(new[] { 2, 1, 1 }, report.Parts.Select(static rows => rows.Count));
        });

    [Fact]
    public async Task AnEntirelyWeightlessAssemblyKeepsItsIndividualMeasurementsWithoutInventingACenterOfMass() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 2, 3, 4)).ToBrep();
        using MassReport<VolumeMassProperties> report = await RhinoHost.RunAsync(MassProperties.Volume.Run(ModelGrid.Model, [new MassSubject(box) { Density = 0d }]));
        Assert.Equal(24d, Assert.Single(Assert.Single(report.Parts)).Volume, box.GetArea() * ModelGrid.Model.Absolute);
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
        Fin<MassReport<VolumeMassProperties>> run = await RhinoHost.RunSafeAsync(MassProperties.Volume.Run(ModelGrid.Model, [new MassSubject(box), new MassSubject(box) { Density = density }]));
        Assert.Equal(Some(1), Expect.FailedReason(run, RhinoReason.OutOfRange).Index);
    }
}
