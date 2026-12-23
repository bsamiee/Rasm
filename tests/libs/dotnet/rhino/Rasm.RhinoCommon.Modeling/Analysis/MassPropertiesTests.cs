using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Analysis;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MassPropertiesTests {

    // --- [LENGTH]

    [Fact]
    public async Task AnisotropicStretchWeightsEachWireLegByItsOwnLength() {
        using PolylineCurve corner = new([Point3d.Origin, new(3, 0, 0), new(3, 4, 0)]);
        MassSubject wire = new(corner) { Placements = [Transform.Scale(Plane.WorldXY, 2, 3, 4)] };
        using MassReport<LengthMassProperties> report = await RhinoHost.RunAsync(Modeling.Analysis.MassProperties.Length.Run(ModelGrid.Model, [wire]));
        LengthMassProperties mass = Assert.Single(report.Total.ToSeq());
        Assert.Equal(18d, mass.Length, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(5, 4, 0), mass.Centroid, ModelGrid.Model.Absolute);
    }

    // --- [AREA]

    [Fact]
    public async Task MeasuringATrimmedFaceExcludesItsHoleAndTheOtherFacesOfTheBrep() {
        using PolylineCurve shell = new(new Rectangle3d(Plane.WorldXY, 12, 6).ToPolyline());
        using PolylineCurve hole = new(new Rectangle3d(Plane.WorldXY, new Interval(1, 4), new Interval(2, 4)).ToPolyline());
        using Brep panel = Assert.Single(Brep.CreatePlanarBreps([shell, hole], ModelGrid.Model.Absolute));
        using Brep other = new Box(new BoundingBox(20, 0, 0, 24, 2, 3)).ToBrep();
        Assert.NotNull(other);
        panel.Append(other);
        using MassReport<AreaMassProperties> report = await RhinoHost.RunAsync(Modeling.Analysis.MassProperties.Area.Run(ModelGrid.Model, [new MassSubject(panel.Faces[0])]));
        AreaMassProperties face = Assert.Single(report.Total.ToSeq());
        Assert.Equal(66d, face.Area, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d((72d * 6 - 6d * 2.5) / 66d, 3, 0), face.Centroid, ModelGrid.Model.Absolute);
    }

    // --- [VOLUME]

    [Fact]
    public Task TheCentroidWeightsEveryInstanceByItsDensityAndScaledVolume()
        => Gen.Int[1, 9].Select(Gen.Int[2, 6], Gen.Int[2, 10], ModelGrid.Offset).SampleAsync(static async (density, scale, weight, offset) => {
            using Brep box = new Box(new BoundingBox(-1, -2, -3, 1, 2, 3)).ToBrep();
            Assert.NotNull(box);
            Transform shift = Transform.Translation(offset);
            using MassReport<VolumeMassProperties> report = await RhinoHost.RunAsync(Modeling.Analysis.MassProperties.Volume.Run(ModelGrid.Model, [
                new MassSubject(box) { Density = density, Placements = [shift, shift * Transform.Translation(6, 0, 0) * Transform.Scale(Plane.WorldXY, 1, 1, scale)] },
                new MassSubject(box) { Density = 0d, Placements = [Transform.Translation(0, 0, 1000)] },
                new MassSubject(box) { Density = weight, Placements = [shift * Transform.Translation(0, 8, 0)] },
            ]));
            VolumeMassProperties total = Assert.Single(report.Total.ToSeq());
            double combined = (1d + scale) * density + weight;
            Assert.Equal(48d * combined, total.Volume, combined * 88d * ModelGrid.Model.Absolute);
            Point3d center = new Point3d(6d * density * scale / combined, 8d * weight / combined, 0) + offset;
            RhinoHost.PointsClose(center, total.Centroid, ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public async Task AWeightlessAssemblyKeepsThePartVolumesAndHasNoCenterOfMass() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 2, 3, 4)).ToBrep();
        Assert.NotNull(box);
        using MassReport<VolumeMassProperties> report = await RhinoHost.RunAsync(Modeling.Analysis.MassProperties.Volume.Run(ModelGrid.Model, [new MassSubject(box) { Density = 0d }]));
        Assert.Equal(24d, Assert.Single(Assert.Single(report.Parts)).Volume, 52d * ModelGrid.Model.Absolute);
        Assert.True(report.Total.IsNone);
    }

    [Theory]
    [InlineData(-double.Epsilon)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NegativeInfinity)]
    public async Task InvalidDensityIdentifiesTheRejectedPart(double density) {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 1, 1, 1)).ToBrep();
        Assert.NotNull(box);
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(
            Modeling.Analysis.MassProperties.Volume.Run(ModelGrid.Model, [new MassSubject(box), new MassSubject(box) { Density = density }]), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), failure.Index);
    }

    [Fact]
    public async Task ASolidRemainsAvailableWhenALaterPartCannotSupplyVolume() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 2, 3, 5)).ToBrep();
        Assert.NotNull(box);
        using ArcCurve rim = new(new Circle(3d));
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(
            Modeling.Analysis.MassProperties.Volume.Run(ModelGrid.Model, [new MassSubject(box), new MassSubject(rim)]), RhinoReason.Mismatched);
        Assert.Equal(Some(1), failure.Index);
        Assert.Equal(30d, box.GetVolume(), ModelGrid.Model.Absolute);
    }
}
