using CsCheck;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MassMeasureTests {
    private static readonly MassMeasure<PointMassProperties> s_moments = MassMeasure.Points() with { SecondMoments = true, ProductMoments = true };

    [Fact]
    public async Task AHiddenSampleKeepsItsWeightThroughAnAffinePlacement() {
        using PointCloud scan = new([Point3d.Origin, new(4, 2, -2)]);
        scan[0].PointValue = 1d;
        scan[1].PointValue = 3d;
        scan[1].Hidden = true;
        Transform place = Transform.Translation(-2, 5, 1) * Transform.Scale(Plane.WorldXY, 2, 4, 3);
        using MassReport<PointMassProperties> report = await RhinoHost.RunAsync(MassMeasure.Points(valuesAsWeights: true).Run(ModelGrid.Model, [
            new MassSubject(scan) { Density = 2d, Placements = [Transform.Identity, place] },
        ]));

        Seq<PointMassProperties> copies = Assert.Single(report.Parts);
        Assert.Equal([4d, 4d], copies.Select(static copy => copy.Mass));
        Assert.Equal(new Point3d(3, 1.5, -1.5), copies[0].Centroid);
        Assert.Equal(new Point3d(4, 11, -3.5), copies[1].Centroid);
        PointMassProperties total = Assert.Single(report.Total.ToSeq());
        (int dimension, double mass, _) = Assert.Single(total.Measured.ToSeq());
        Assert.Equal(0, dimension);
        Assert.Equal(16d, mass);
        Assert.Equal(new Point3d(3.5, 6.25, -2.5), Assert.Single(total.CenterOfMass.ToSeq()).Center);
        Assert.Equal(new Vector3d(56, 100, -40), Assert.Single(total.FirstMoments.ToSeq()).Value);
    }

    [Fact]
    public async Task TranslatingAPairOfMassesChangesOnlyTheWorldCoordinateMoments() {
        using PointCloud ends = new([new Point3d(-1, -2, 3), new Point3d(1, 2, -3)]);
        using MassReport<PointMassProperties> report = await RhinoHost.RunAsync(s_moments.Run(ModelGrid.Model, [
            new MassSubject(ends) { Density = 2d, Placements = [Transform.Translation(3, 2, 1)] },
        ]));
        PointMassProperties total = Assert.Single(report.Total.ToSeq());
        Moments(new Vector3d(40, 32, 40), total.SecondMoments());
        Moments(new Vector3d(32, -16, 0), total.ProductMoments());
        Moments(new Vector3d(4, 16, 36), total.SecondMoments(centroid: true));
        Moments(new Vector3d(8, -24, -12), total.ProductMoments(centroid: true));

        static void Moments(Vector3d expected, Option<(Vector3d Value, Vector3d Error)> actual)
            => Expect.Close(expected, Assert.Single(actual.ToSeq()).Value, RhinoMath.SqrtEpsilon, static (a, b) => (a - b).Length);
    }

    [Fact]
    public async Task CancelingPointWeightsHaveZeroMassAndNoCenterOrHigherMoments() {
        using PointMassProperties pair = await RhinoHost.RunAsync(s_moments.Weighted([(Point3d.Origin, 3d), (new Point3d(1, 2, 4), -3d)]));
        Assert.Equal(0d, Assert.Single(pair.Measured.ToSeq()).Value);
        Assert.True(pair.CenterOfMass.IsNone);
        Assert.True(pair.SecondMoments().IsNone);
        Assert.True(pair.ProductMoments().IsNone);
        Assert.True(pair.PrincipalMoments().IsNone);
    }

    [Fact]
    public async Task RotatingAWireRetainsSecondMomentsEvenWithoutProductMoments() {
        using LineCurve wire = new(Point3d.Origin, new Point3d(3, 0, 0));
        Transform place = Transform.Translation(2, 1, 0) * Transform.Rotation(double.Pi / 2, Vector3d.ZAxis, Point3d.Origin);
        MassMeasure<LengthMassProperties> measure = MassMeasure.Length with { SecondMoments = true };
        using MassReport<LengthMassProperties> report = await RhinoHost.RunAsync(measure.Run(ModelGrid.Model, [new MassSubject(wire) { Placements = [place] }]));
        LengthMassProperties part = Assert.Single(Assert.Single(report.Parts));
        Assert.True(part.HasSecondMoments);
        Assert.Equal(1, Assert.Single(part.Measured.ToSeq()).Dimension);
        Expect.Close(new Vector3d(12, 21, 0), part.WorldCoordinatesSecondMoments, ModelGrid.Model.Absolute, static (a, b) => (a - b).Length);
        Assert.True(part.PrincipalMoments().IsNone);
    }

    [Fact]
    public async Task AnisotropicStretchWeightsEachWireLegByItsOwnLength() {
        using PolylineCurve corner = new([Point3d.Origin, new(3, 0, 0), new(3, 4, 0)]);
        MassSubject wire = new(corner) { Placements = [Transform.Scale(Plane.WorldXY, 2, 3, 4)] };
        using MassReport<LengthMassProperties> report = await RhinoHost.RunAsync(MassMeasure.Length.Run(ModelGrid.Model, [wire]));
        LengthMassProperties mass = Assert.Single(report.Total.ToSeq());
        Assert.Equal(18d, mass.Length, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(5, 4, 0), mass.Centroid, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task MeasuringATrimmedFaceExcludesItsHoleAndTheOtherFacesOfTheBrep() {
        using PolylineCurve shell = new(new Rectangle3d(Plane.WorldXY, 12, 6).ToPolyline());
        using PolylineCurve hole = new(new Rectangle3d(Plane.WorldXY, new Interval(1, 4), new Interval(2, 4)).ToPolyline());
        using Brep panel = Assert.Single(Brep.CreatePlanarBreps([shell, hole], ModelGrid.Model.Absolute));
        using Brep other = Assert.IsType<Brep>(new BoundingBox(20, 0, 0, 24, 2, 3).ToBrep());
        panel.Append(other);
        using MassReport<AreaMassProperties> report = await RhinoHost.RunAsync(MassMeasure.Area.Run(ModelGrid.Model, [panel.Faces[0]]));
        AreaMassProperties face = Assert.Single(report.Total.ToSeq());
        Assert.Equal(66d, face.Area, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d((72d * 6 - 6d * 2.5) / 66d, 3, 0), face.Centroid, ModelGrid.Model.Absolute);
    }

    [Fact]
    public Task TheCentroidWeightsEveryInstanceByItsDensityAndScaledVolume()
        => Gen.Int[1, 9].Select(Gen.Int[2, 6], Gen.Int[2, 10], ModelGrid.Offset).SampleAsync(static async (density, scale, weight, offset) => {
            using Brep box = Assert.IsType<Brep>(new BoundingBox(-1, -2, -3, 1, 2, 3).ToBrep());
            Transform shift = Transform.Translation(offset);
            using MassReport<VolumeMassProperties> report = await RhinoHost.RunAsync(MassMeasure.Volume.Run(ModelGrid.Model, [
                new MassSubject(box) { Density = density, Placements = [shift, shift * Transform.Translation(6, 0, 0) * Transform.Scale(Plane.WorldXY, 1, 1, scale)] },
                new MassSubject(box) { Density = 0d, Placements = [Transform.Translation(0, 0, 1000)] },
                new MassSubject(box) { Density = weight, Placements = [shift * Transform.Translation(0, 8, 0)] },
            ]));
            VolumeMassProperties total = Assert.Single(report.Total.ToSeq());
            double combined = (1d + scale) * density + weight;
            Assert.Equal(48d * combined, total.Volume, combined * 88d * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(6d * density * scale / combined, 8d * weight / combined, 0) + offset, total.Centroid, ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public async Task AWeightlessAssemblyKeepsThePartVolumesAndHasNoCenterOfMass() {
        using Brep box = Assert.IsType<Brep>(new BoundingBox(0, 0, 0, 2, 3, 4).ToBrep());
        using MassReport<VolumeMassProperties> report = await RhinoHost.RunAsync(MassMeasure.Volume.Run(ModelGrid.Model, [new MassSubject(box) { Density = 0d }]));
        Assert.Equal(24d, Assert.Single(Assert.Single(report.Parts)).Volume, 52d * ModelGrid.Model.Absolute);
        Assert.True(report.Total.IsNone);
    }

    [Theory]
    [InlineData(-double.Epsilon)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NegativeInfinity)]
    public async Task InvalidDensityIdentifiesTheRejectedPart(double density) {
        using Brep box = Assert.IsType<Brep>(new BoundingBox(0, 0, 0, 1, 1, 1).ToBrep());
        Assert.Equal(Some(1), (await Expect.FailReasonAsync(
            MassMeasure.Volume.Run(ModelGrid.Model, [box, new MassSubject(box) { Density = density }]), RhinoReason.OutOfRange)).Index);
    }

    [Fact]
    public async Task ASolidRemainsAvailableWhenALaterPartCannotSupplyVolume() {
        using Brep box = Assert.IsType<Brep>(new BoundingBox(0, 0, 0, 2, 3, 5).ToBrep());
        using ArcCurve rim = new(new Circle(3d));
        Assert.Equal(Some(1), (await Expect.FailReasonAsync(MassMeasure.Volume.Run(ModelGrid.Model, [box, rim]), RhinoReason.Mismatched)).Index);
        Assert.Equal(30d, box.GetVolume(), ModelGrid.Model.Absolute);
    }
}
