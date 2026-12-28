using System.Numerics;
using Arches.Placement;
using CsCheck;
using Rasm.Masonry;
using Rasm.RhinoCommon.Modeling;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GeometryTests {

    // --- [SOFFITS]

    public static TheoryData<string> Profiles => [.. ArchType.Items.Select(static type => type.Key)];

    [Theory]
    [MemberData(nameof(Profiles))]
    public Task TheDrawnCurveIsTheProfileOfItsTypeOnItsStiltsWhicheverWayUpAlongASlopingSpan(string type)
        => ModelGrid.Point.Select(Gen.Int[2, 20], Gen.Int[0, 3], Gen.Int[6, 9], Gen.OneOf(1d, -1d)).SampleAsync(async (middle, size, stilt, lobes, side) => {
            double span = 10d * size;
            (Vector3d along, Vector3d up) = (new(0d, 0.8, 0.6), new(0d, -0.6 * side, 0.8 * side));
            ArchShape shape = ArchShape.First(ArchType.Get(type)).Lobed(lobes).Oriented(side);
            ProfileLine profile = shape.Profile.Line;
            Arch arch = new(shape, ArchSpan.Create(middle - along * (span / 2d), middle + along * (span / 2d), Vector3d.XAxis)) { Stilt = stilt };
            using GeometryBase geometry = await RhinoHost.RunAsync(ArchObjects.Definition.Build(ModelGrid.Model, arch));
            Curve line = Assert.IsType<Curve>(geometry, exactMatch: false);
            Assert.True(line.IsValidWithLog(out string log), log);
            RhinoHost.PointsClose(arch.Span.Start, line.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(arch.Span.End, line.PointAtEnd, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(Stood(1d), line.PointAtNormalizedLength(0.5), ModelGrid.Model.Absolute);
            Assert.Equal(2d * (profile.Length * span + stilt), line.GetLength(), span * ModelGrid.Model.Absolute);
            Assert.All(Enumerable.Range(0, 17), step => {
                Point3d at = Stood(step / 8d);
                Assert.True(line.ClosestPoint(at, out double parameter));
                RhinoHost.PointsClose(at, line.PointAt(parameter), ModelGrid.Model.Absolute);
            });

            Point3d Stood(double station) {
                Complex at = profile.At(station);
                return middle + along * (at.Real * span) + up * (stilt + at.Imaginary * span);
            }
        }, iter: 4);

    // --- [STONES]

    [Fact]
    public Task EachStoneOfATaperedHalfRingIsTheSolidBetweenItsTwoMortaredBeds()
        => Gen.Int[1, 17].Select(Gen.Int[2, 10], Gen.Int[8, 20], Gen.OneOf(-2.5, -0.2, 0.4, 1.2), Gen.OneOf(0d, 0.025, 0.05)).SampleAsync(static async (count, tenths, tapered, depth, mortar) => {
            const double Radius = 5d;
            double crown = tenths / 10d;
            double widening = crown * (tapered / 10d - 1d) * 2d / double.Pi;
            Arch arch = (Springings.Semicircle with { Ring = new ArchRing(crown, 1d) { Count = count, Taper = tapered / 10d, Joint = mortar } }).Deepened(depth).ThrowIfFail();
            using Shapes<Brep> stones = await RhinoHost.RunAsync(ArchGeometry.Stones(ModelGrid.Model, arch));
            Assert.Equal(count, stones.Values.Count);
            Assert.All(stones.Values, (stone, index) => {
                double start = Bed(index) + (index > 0 ? mortar / (2d * Radius) : 0d);
                double end = Bed(index + 1) - (index < count - 1 ? mortar / (2d * Radius) : 0d);
                Assert.True(stone.IsValidWithLog(out string log), log);
                Assert.True(stone.IsSolid);
                Assert.Equal((Swept(end) - Swept(start)) * double.Abs(depth), stone.GetVolume(), (Radius + 2d * crown) * (end - start) * double.Abs(depth) * ModelGrid.Model.Absolute);
                (double sine, double cosine) = double.SinCos((start + end) / 2d);
                double middle = Radius + (crown + widening * double.Abs(start + end) / 2d) / 2d;
                Assert.True(stone.IsPointInside(new(middle * sine, middle * cosine, -depth / 2d), ModelGrid.Model.Absolute, strictlyIn: true));
                BoundingBox box = stone.GetBoundingBox(accurate: true);
                Assert.Equal(double.Min(0d, -depth), box.Min.Z, ModelGrid.Model.Absolute);
                Assert.Equal(double.Max(0d, -depth), box.Max.Z, ModelGrid.Model.Absolute);
            });

            double Bed(int index) => double.Pi * ((double)index / count - 0.5);

            double Swept(double angle) {
                (double outer, double turn) = (Radius + crown, double.Abs(angle));
                return double.CopySign((outer * outer - Radius * Radius + (outer + widening * turn / 3d) * widening * turn) * turn / 2d, angle);
            }
        }, iter: 24);

    [Fact]
    public Task EachJambSplaysTheBackByItsOwnWidthAndTheStonesFillTheFrustumBetween()
        => Gen.Int[1, 4].Select(Gen.Int[-1, 3], Gen.Int[-1, 3]).SampleAsync(static async (through, left, right) => {
            Arch arch = Springings.Semicircle with {
                Ring = new ArchRing(1d, through) { LeftJamb = double.Atan2(left, through), RightJamb = double.Atan2(right, through) },
            };
            using Shapes<Brep> stones = await RhinoHost.RunAsync(ArchGeometry.Stones(ModelGrid.Model, arch));
            double widened = 1d + (left + right) / 10d;
            double volume = 5.5 * double.Pi * through * (1d + widened + widened * widened) / 3d;
            Assert.Equal(volume, stones.Values.Sum(static stone => stone.GetVolume()), volume * ModelGrid.Model.Absolute / through);
            Assert.All(stones.Values, static stone => Assert.True(stone.IsSolid));
            Point3d[] back = [.. stones.Values.SelectMany(static stone => stone.Vertices).Select(static vertex => vertex.Location)
                .Where(at => double.Abs(at.Z + through) <= ModelGrid.Model.Absolute)];
            Assert.All(Seq(new Point3d(-5d - left, 0d, -through), new Point3d(5d + right, 0d, -through)),
                foot => RhinoHost.PointsClose(foot, back.MinBy(foot.DistanceTo), ModelGrid.Model.Absolute));
        }, iter: 12);

    [Fact]
    public async Task ARecessedOrderStandsBackFromTheFaceAndBothRingsFillTheirAnnuli() {
        Arch arch = Springings.Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 13, Rings = 2, Step = 0.5 } };
        using Shapes<Brep> stones = await RhinoHost.RunAsync(ArchGeometry.Stones(ModelGrid.Model, arch));
        Assert.All(Seq((Front: -0.5, Soffit: 5d), (Front: 0d, Soffit: 5.5)), ring =>
            Assert.Equal((ring.Soffit + 0.25) * double.Pi / 2d * (2d + ring.Front),
                stones.Values.Filter(stone => double.Abs(stone.GetBoundingBox(accurate: true).Max.Z - ring.Front) <= ModelGrid.Model.Absolute).Sum(static stone => stone.GetVolume()),
                20d * ModelGrid.Model.Absolute));
        Expect.FailedReason((arch with { Ring = arch.Ring.Map(static ring => ring with { Step = 2d }) }).Accepted(), ArchReason.OrdersDeep);
    }

    [Fact]
    public async Task AnEvenPointedArchWithMortarIsCutPlumbOnBothSidesOfItsCrownJoint() {
        Arch arch = new(ArchShape.First(ArchType.Equilateral), Springings.Span) { Ring = new ArchRing(1d, 2d) { Count = 6, Joint = 0.02 } };
        using Shapes<Brep> stones = await RhinoHost.RunAsync(ArchGeometry.Stones(ModelGrid.Model, arch));
        Assert.Equal(6, stones.Values.Count);
        Assert.All(stones.Values, static stone => Assert.True(stone.IsSolid));
        Assert.Equal(-0.01, stones.Values[2].GetBoundingBox(accurate: true).Max.X, ModelGrid.Model.Absolute);
        Assert.Equal(0.01, stones.Values[3].GetBoundingBox(accurate: true).Min.X, ModelGrid.Model.Absolute);
    }

    // --- [OPENINGS]

    [Fact]
    public Task AWallCutIncludesBothStiltsAndTheFullRingButLeavesThePiersBetweenBays()
        => Gen.Int[2, 5].Select(Gen.Int[1, 4], Gen.Int[1, 6]).SampleAsync(static async (bays, stilt, depth) => {
            Arch arch = Springings.Semicircle with { Stilt = stilt, Ring = new ArchRing(1d, 0.5), Row = new Arcade(bays) { Piers = [3d] } };
            using Shapes<Brep> openings = await RhinoHost.RunAsync(ArchGeometry.Voids(ModelGrid.Model, arch, toSeq(Range(0, bays)).Map(bay => (bay, new Interval(-1d, depth)))));
            double sill = 2d * ModelGrid.Model.Absolute;
            double face = 18d * double.Pi + 12d * (stilt + sill);
            Assert.Equal(bays, openings.Values.Count);
            Assert.All(openings.Values, (bay, index) => {
                BoundingBox bounds = bay.GetBoundingBox(accurate: true);
                Assert.True(bay.IsSolid);
                Assert.Equal(face * (depth + 1d), bay.GetVolume(), face * ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new(13d * index - 6d, -sill, -depth), bounds.Min, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new(13d * index + 6d, stilt + 6d, 1d), bounds.Max, ModelGrid.Model.Absolute);
            });
        }, iter: 8);

    [Fact]
    public async Task TheWallClearsTheProjectingKeyWithoutRemovingMasonryAboveItsNeighbors() {
        Arch arch = Springings.Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 5, KeyWidth = 2d, Keystone = true, Projection = 1d } };
        using Shapes<Brep> openings = await RhinoHost.RunAsync(ArchGeometry.Voids(ModelGrid.Model, arch, [(0, new Interval(0d, 2d))]));
        Brep cut = Assert.Single(openings.Values);
        double diagonal = 6.5 / double.Sqrt(2d);
        Assert.True(cut.IsPointInside(new(0d, 6.5, -1d), ModelGrid.Model.Absolute, strictlyIn: true));
        Assert.False(cut.IsPointInside(new(diagonal, diagonal, -1d), ModelGrid.Model.Absolute, strictlyIn: true));
    }
}
