using Arches.Masonry;
using Arches.Profiles;
using CsCheck;
using Rasm.RhinoCommon.Modeling;
using Xunit;

namespace Arches.Tests;

public sealed class GeometryTests {
    private static readonly ArchSpan s_span = ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail();

    [Fact]
    public Task TheStonesFillTheHalfAnnulusExceptForOneMortarBedPerInternalJoint()
        => Gen.Select(Gen.Int[3, 15], Gen.Int[1, 17], Gen.Int[2, 10], Gen.Int[2, 12], Gen.OneOf(0d, 0.025, 0.05)).SampleAsync(
            static async (radius, count, thickness, depth, mortar) => {
                double outer = radius + thickness / 10d;
                double width = depth / 10d;
                ArchSpan span = ArchSpan.Validated(new(-radius, 0d, 0d), new(radius, 0d, 0d), Vector3d.ZAxis).ThrowIfFail();
                Arch arch = new(ArchShape.First(ArchType.Semicircular), span) { Ring = new ArchRing(outer - radius, width) { Count = count, Joint = mortar } };
                using Shapes<Brep> stones = await RhinoHost.RunAsync(ArchGeometry.Stones(ModelGrid.Model, arch));
                double area = (outer * outer - radius * radius) / 2d;
                double sweep = double.Pi - (count - 1) * mortar / radius;
                Assert.Equal(count, stones.Values.Count);
                Assert.Equal(sweep * area * width, stones.Values.Sum(static stone => stone.GetVolume()), sweep * area * ModelGrid.Model.Absolute);
                Assert.All(stones.Values, (stone, index) => {
                    Assert.True(stone.IsValidWithLog(out string log), log);
                    Assert.True(stone.IsSolid);
                    double center = (index + 0.5) / count;
                    double middle = (radius + outer) / 2d;
                    Point3d inside = new(-middle * double.CosPi(center), middle * double.SinPi(center), -width / 2d);
                    Assert.True(stone.IsPointInside(inside, ModelGrid.Model.Absolute, strictlyIn: true));
                    BoundingBox box = stone.GetBoundingBox(accurate: true);
                    Assert.Equal(-width, box.Min.Z, ModelGrid.Model.Absolute);
                    Assert.Equal(0d, box.Max.Z, ModelGrid.Model.Absolute);
                });
            }, iter: 16);

    [Theory]
    [InlineData(0d)]
    [InlineData(1d)]
    public async Task ADoubleKeystoneOccupiesTheMiddleSixtyDegreesAndOnlyItProjects(double projection) {
        Arch arch = new(ArchShape.First(ArchType.Semicircular), s_span) {
            Ring = new ArchRing(1d, 2d) { Count = 4, KeyWidth = 2d, KeyProjection = projection },
        };
        using GeometryBase geometry = await RhinoHost.RunAsync(Arch.Definition.Build(ModelGrid.Model, arch));
        Brep body = Assert.IsType<Brep>(geometry);
        Assert.True(body.IsValidWithLog(out string log), log);
        Assert.True(body.IsSolid);
        using Shapes<Brep> stones = new([.. body.GetConnectedComponents()]);
        Assert.Equal(5, stones.Values.Count);
        double radius = 6d + projection;
        Brep key = Assert.Single(stones.Values, static stone => stone.IsPointInside(new(0d, 5.5, -1d), ModelGrid.Model.Absolute, strictlyIn: true));
        BoundingBox bounds = key.GetBoundingBox(accurate: true);
        Assert.Equal(radius, bounds.Max.Y, ModelGrid.Model.Absolute);
        Assert.Equal(-radius / 2d, bounds.Min.X, ModelGrid.Model.Absolute);
        Assert.Equal(radius / 2d, bounds.Max.X, ModelGrid.Model.Absolute);
        Assert.Equal((radius * radius - 25d) * double.Pi / 3d, key.GetVolume(), 11d * ModelGrid.Model.Absolute);
        Assert.All(stones.Values.Filter(stone => !ReferenceEquals(stone, key)), static stone =>
            Assert.Equal(11d * double.Pi / 6d, stone.GetVolume(), 11d * ModelGrid.Model.Absolute));
    }

    [Fact]
    public Task AWallCutIncludesBothStiltsAndTheFullRingButLeavesThePiersBetweenBays()
        => Gen.Select(Gen.Int[2, 5], Gen.Int[1, 4], Gen.Int[1, 6]).SampleAsync(static async (bays, stilt, depth) => {
            Arch arch = new(ArchShape.First(ArchType.Semicircular), s_span) {
                Stilt = stilt, Ring = new ArchRing(1d, 0.5), Row = new ArchRow(bays) { Pier = Some(3d) },
            };
            using Shapes<Brep> openings = await RhinoHost.RunAsync(ArchGeometry.Voids(ModelGrid.Model, arch, new Interval(-1d, depth)));
            double face = 18d * double.Pi + 12d * stilt;
            Assert.Equal(bays, openings.Values.Count);
            Assert.All(openings.Values, (bay, index) => {
                BoundingBox bounds = bay.GetBoundingBox(accurate: true);
                Assert.True(bay.IsSolid);
                Assert.Equal(face * (depth + 1d), bay.GetVolume(), face * ModelGrid.Model.Absolute);
                Assert.InRange(bounds.Min.DistanceTo(new(13d * index - 6d, 0d, -depth)), 0d, ModelGrid.Model.Absolute);
                Assert.InRange(bounds.Max.DistanceTo(new(13d * index + 6d, stilt + 6d, 1d)), 0d, ModelGrid.Model.Absolute);
            });
        }, iter: 8);

    [Fact]
    public Task SplayingOneJambKeepsTheOtherPlumbAndCutsAHalfConicalFrustum()
        => Gen.Select(Gen.Int[1, 4], Gen.Int[1, 5]).SampleAsync(static async (through, widening) => {
            Arch arch = new(ArchShape.First(ArchType.Semicircular), s_span) {
                Ring = new ArchRing(1d, through) { RightJamb = double.Atan2(widening, through) },
            };
            using Shapes<Brep> stones = await RhinoHost.RunAsync(ArchGeometry.Stones(ModelGrid.Model, arch));
            double back = 5d + widening / 2d;
            double factor = back / 5d;
            double volume = 5.5 * double.Pi * through * (1d + factor + factor * factor) / 3d;
            Assert.Equal(volume, stones.Values.Sum(static stone => stone.GetVolume()), volume * ModelGrid.Model.Absolute / through);
            Assert.All(stones.Values, static stone => Assert.True(stone.IsSolid));
            Point3d[] rear = [.. stones.Values.SelectMany(static stone => stone.Vertices).Select(static vertex => vertex.Location)
                .Where(at => double.Abs(at.Z + through) <= ModelGrid.Model.Absolute)];
            Assert.Contains(rear, at => at.DistanceTo(new(-5d, 0d, -through)) <= ModelGrid.Model.Absolute);
            Assert.Contains(rear, at => at.DistanceTo(new(5d + widening, 0d, -through)) <= ModelGrid.Model.Absolute);
        }, iter: 8);

    [Fact]
    public void JackArchJointsConvergeBelowTheMiddleWhileTheExtradosStaysLevel()
        => Gen.Select(Gen.Int[45, 85], Gen.Int[3, 30], Gen.Int[0, 8]).Sample(static (degrees, count, camber) => {
            ArchShape shape = ArchShape.First(ArchType.Flat).Risen(camber / 100d);
            RingSection section = new(shape, new ArchRing(0.1, 0.2) { Count = count, Slope = double.DegreesToRadians(degrees) });
            double below = 0.5 / double.TanPi((90d - degrees) / 180d);
            Assert.Equal(count + 1, section.Beds.Count);
            Assert.All(section.Beds, along => {
                System.Numerics.Complex inner = section.Inner(along);
                System.Numerics.Complex outer = section.Outer(along);
                Assert.Equal(0.1, outer.Imaginary, 1e-9);
                Assert.Equal(inner.Real * (below + outer.Imaginary), outer.Real * (below + inner.Imaginary), 1e-9);
            });
        }, iter: 64);
}
