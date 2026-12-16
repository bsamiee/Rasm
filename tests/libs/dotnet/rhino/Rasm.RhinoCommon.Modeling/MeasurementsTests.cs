using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class MeasurementsTests {
    [Fact]
    public async Task WallThicknessReportsBothInvalidLimitsBeforeScanning() {
        using Mesh box = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 20, 20, 2), 4, 4, 1);
        WallThickness measure = new(0d) { SharpAngle = Some(double.Pi + ModelGrid.Model.Angle) };
        Error failure = await measure.Run([box]).RequireFailureAsync();
        Assert.Equal([Some(RhinoReason.OutOfRange), Some(RhinoReason.OutOfRange)],
            failure.Failures<Fault<RhinoReason>>().Map(static fault => fault.Reason));
    }

    [Theory]
    [InlineData(3)]
    [InlineData(8)]
    public async Task ReversingTheExtradosStillPairsRadialJointsAndDistributesTheWeightOfTheHalfAnnulus(int blocks) {
        Plane frame = new(new Point3d(11, -2, 5), new Vector3d(3, 4, 0), Vector3d.ZAxis);
        using ArcCurve inner = new(new Arc(frame, 3d, double.Pi));
        using ArcCurve outer = new(new Arc(frame, 5d, double.Pi));
        Assert.True(outer.Reverse());
        ThrustSection section = await RhinoHost.RunAsync(new ThrustSubject.Ring(inner, outer, blocks) { Density = 2d }.Run(ModelGrid.Model));
        Assert.Equal(blocks + 1, section.Ring.Joints.Count);
        Assert.All(section.Ring.Joints, (joint, index) => {
            (double sin, double cos) = double.SinCos(index * double.Pi / blocks);
            RhinoHost.PointsClose(frame.PointAt(3d * cos, 3d * sin), section.PointAt(joint.Intrados), ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(frame.PointAt(5d * cos, 5d * sin), section.PointAt(joint.Extrados), ModelGrid.Model.Absolute);
        });
        Assert.Equal(blocks, section.Ring.Blocks.Count);
        Assert.All(section.Ring.Blocks, loads => {
            Vector3d force = section.VectorAt(Assert.Single(loads).Force);
            Assert.Equal(0d, force.X, ModelGrid.Model.Absolute);
            Assert.Equal(0d, force.Y, ModelGrid.Model.Absolute);
            Assert.Equal(-16d * double.Pi / blocks, force.Z, ModelGrid.Model.Absolute);
        });
    }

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
            RhinoHost.PointsClose(center, total.Centroid, ModelGrid.Model.Absolute);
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
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(
            MassProperties.Volume.Run(ModelGrid.Model, [new MassSubject(box), new MassSubject(box) { Density = density }]), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), failure.Index);
    }

    [Fact]
    public async Task AnisotropicStretchWeightsEachLegOfALineByItsOwnLength() {
        using PolylineCurve corner = new([Point3d.Origin, new(3, 0, 0), new(3, 4, 0)]);
        MassSubject wire = new(corner) { Placements = [Transform.Scale(Plane.WorldXY, 2, 3, 4)] };
        using MassReport<LengthMassProperties> report = await RhinoHost.RunAsync(MassProperties.Length.Run(ModelGrid.Model, [wire]));
        LengthMassProperties mass = Assert.Single(report.Total.ToSeq());
        Assert.Equal(18d, mass.Length, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(5, 4, 0), mass.Centroid, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task MeasuringATrimmedFaceExcludesItsHoleAndTheOtherFacesOfTheBrep() {
        using PolylineCurve shell = new(new Rectangle3d(Plane.WorldXY, 12, 6).ToPolyline());
        using PolylineCurve hole = new(new Rectangle3d(Plane.WorldXY, new Interval(1, 4), new Interval(2, 4)).ToPolyline());
        using Brep panel = Assert.Single(Brep.CreatePlanarBreps([shell, hole], ModelGrid.Model.Absolute));
        using Brep other = new Box(new BoundingBox(20, 0, 0, 24, 2, 3)).ToBrep();
        panel.Append(other);
        using MassReport<AreaMassProperties> report = await RhinoHost.RunAsync(MassProperties.Area.Run(ModelGrid.Model, [new MassSubject(panel.Faces[0])]));
        AreaMassProperties face = Assert.Single(report.Total.ToSeq());
        Assert.Equal(66d, face.Area, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d((72d * 6 - 6d * 2.5) / 66d, 3, 0), face.Centroid, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task VolumeRejectsALateCurveAtItsInputIndexWithoutConsumingTheEarlierSolid() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 2, 3, 5)).ToBrep();
        using ArcCurve rim = new(new Circle(3d));
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(
            MassProperties.Volume.Run(ModelGrid.Model, [new MassSubject(box), new MassSubject(rim)]), RhinoReason.Mismatched);
        Assert.Equal(Some(1), failure.Index);
        Assert.Equal(30d, box.GetVolume(), ModelGrid.Model.Absolute);
    }
}
