using Arches.Modeling;
using Arches.Modeling.Masonry;
using Arches.Modeling.Placement;
using Arches.Modeling.Profiles;
using Arches.Viewport;
using Arches.Viewport.Controls;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;
using Rasm.RhinoCommon.Modeling;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GeometryTests {
    [Fact]
    public Task TheStonesFillTheHalfAnnulusExceptForOneMortarBedPerInternalJoint()
        => Gen.Int[3, 15].Select(Gen.Int[1, 17], Gen.Int[2, 10], Gen.Int[2, 12], Gen.OneOf(0d, 0.025, 0.05)).SampleAsync(
            static async (radius, count, thickness, depth, mortar) => {
                double outer = radius + thickness / 10d;
                double width = depth / 10d;
                ArchSpan span = ArchSpan.Validated(new(-radius, 0d, 0d), new(radius, 0d, 0d), Vector3d.ZAxis).ThrowIfFail();
                Arch arch = new(ArchShape.First(ArchType.Semicircular), span) { Ring = new ArchRing(outer - radius, width) { Count = count, Joint = mortar } };
                using Shapes<Brep> stones = await RhinoHost.RunAsync(ArchGeometry.Stones(ModelGrid.Model, arch));
                double area = (outer - radius) * (outer + radius) / 2d;
                double sweep = double.Pi - (count - 1) * mortar / radius;
                Assert.Equal(count, stones.Values.Count);
                Assert.Equal(sweep * area * width, stones.Values.Sum(static stone => stone.GetVolume()), sweep * area * ModelGrid.Model.Absolute);
                Assert.All(stones.Values, (stone, index) => {
                    Assert.True(stone.IsValidWithLog(out string log), log);
                    Assert.True(stone.IsSolid);
                    double joints = (index > 0 ? 0.5 : 0d) + (index < count - 1 ? 0.5 : 0d);
                    double angle = double.Pi / count - joints * mortar / radius;
                    Assert.Equal(area * angle * width, stone.GetVolume(), area * angle * ModelGrid.Model.Absolute);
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
        Arch arch = Springings.Semicircle with {
            Ring = new ArchRing(1d, 2d) { Count = 4, KeyWidth = 2d, Keystone = true, Projection = projection },
        };
        using GeometryBase geometry = await RhinoHost.RunAsync(ArchObjects.Definition.Build(ModelGrid.Model, arch));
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
        => Gen.Int[2, 5].Select(Gen.Int[1, 4], Gen.Int[1, 6]).SampleAsync(async (bays, stilt, depth) => {
            Arch arch = Springings.Semicircle with {
                Stilt = stilt,
                Ring = new ArchRing(1d, 0.5),
                Row = new Arcade(bays) { Pier = Some(3d) },
            };
            using Shapes<Brep> openings = await RhinoHost.RunAsync(ArchGeometry.Voids(ModelGrid.Model, arch, new Interval(-1d, depth)));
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
        using Shapes<Brep> openings = await RhinoHost.RunAsync(ArchGeometry.Voids(ModelGrid.Model, arch, new Interval(0d, 2d)));
        Brep cut = Assert.Single(openings.Values);
        Assert.True(cut.IsPointInside(new(0d, 6.5, -1d), ModelGrid.Model.Absolute, strictlyIn: true));
        double diagonal = 6.5 / double.Sqrt(2d);
        Assert.False(cut.IsPointInside(new(diagonal, diagonal, -1d), ModelGrid.Model.Absolute, strictlyIn: true));
    }

    [Fact]
    public Task SplayingOneJambKeepsTheOtherPlumbAndCutsAHalfConicalFrustum()
        => Gen.Int[1, 4].Select(Gen.Int[1, 5]).SampleAsync(async (through, widening) => {
            Arch arch = Springings.Semicircle with {
                Ring = new ArchRing(1d, through) { RightJamb = double.Atan2(widening, through) },
            };
            using Shapes<Brep> stones = await RhinoHost.RunAsync(ArchGeometry.Stones(ModelGrid.Model, arch));
            Assert.Equal(13, stones.Values.Count);
            double back = 5d + widening / 2d;
            double factor = back / 5d;
            double volume = 5.5 * double.Pi * through * (1d + factor + factor * factor) / 3d;
            Assert.Equal(volume, stones.Values.Sum(static stone => stone.GetVolume()), volume * ModelGrid.Model.Absolute / through);
            Assert.All(stones.Values, static stone => Assert.True(stone.IsSolid));
            Point3d[] rear = [.. stones.Values.SelectMany(static stone => stone.Vertices).Select(static vertex => vertex.Location)
                .Where(at => double.Abs(at.Z + through) <= ModelGrid.Model.Absolute)];
            Point3d left = new(-5d, 0d, -through);
            Point3d right = new(5d + widening, 0d, -through);
            RhinoHost.PointsClose(left, rear.MinBy(left.DistanceTo), ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(right, rear.MinBy(right.DistanceTo), ModelGrid.Model.Absolute);
        }, iter: 8);

    [Theory]
    [InlineData(1d)]
    [InlineData(1.5)]
    public void GothicBackAndRaisedKeyMeetOnTheChosenCompassArc(double taper) {
        ArchShape shape = ArchShape.First(ArchType.Equilateral);
        Assert.All(ArcCorner.Items, corner => {
            RingSection section = new(shape, new ArchRing(0.1, 0.2) { Taper = taper, Corner = corner, Keystone = true, Projection = 0.5 });
            Assert.All(Seq(0d, 0.05), raised => {
                double thickness = 0.1 + raised;
                double peak = corner == ArcCorner.Round ? double.Sqrt(3d) / 2d + thickness : double.Sqrt(double.Pow(1d + thickness, 2d) - 0.25);
                Assert.Equal(peak, section.Outer(1d, raised).Imaginary, 1e-9);
                Assert.Equal(peak, section.Extrados(0.9, 1.1, raised).Max(static at => at.Imaginary), 1e-9);
                if (raised > 0d)
                    Assert.Equal(peak, section.Outline(0d).Max(static at => at.Imaginary), 1e-9);
                Assert.Equal(taper is 1d, section.Rim(raised).Arcs.IsSome);
            });
        });
    }

    [Fact]
    public void HollowCrownedBacksFollowCurvatureAndTallLancetsKeepTheirExactApex() {
        ArchShape tall = ArchShape.First(ArchType.Lancet).Risen(5d);
        RingSection lancet = new(tall, new ArchRing(0.2, 0.2));
        const double Radius = 25.25 + 0.2;
        Assert.Equal(double.Sqrt(Radius * Radius - 24.75 * 24.75), lancet.Outer(1d).Imaginary, 1e-9);

        Assert.All(Seq(ArchType.ThreeCenteredOgee, ArchType.FourCenteredOgee, ArchType.Tented), static type => {
            ArchShape hollow = ArchShape.First(type);
            RingSection section = new(hollow, new ArchRing(0.1, 0.2));
            Assert.True(section.Rim(0d).Arcs.IsSome);
            Assert.Equal(double.Sqrt(3d) / 2d + 0.1, section.Outer(1d).Imaginary, 1e-9);
        });
    }

    [Fact]
    public async Task AKeelWithARaisedKeystonePastItsHollowHaunchBuildsExactSolids() {
        Arch arch = new(ArchShape.First(ArchType.Keel), Springings.Span) {
            Ring = new ArchRing(2d, 1d) { Count = 13, Keystone = true, Projection = 0.75 },
        };
        RingSection section = arch.Section.ToFin().ThrowIfFail();
        const double CrownRadius = 0.5 + 0.35;
        Assert.Equal(0.25 + double.Sqrt(CrownRadius * CrownRadius - 0.0625), section.Outer(1d, section.Ring.KeyProjection).Imaginary, 1e-9);
        using Shapes<Brep> stones = await RhinoHost.RunAsync(ArchGeometry.Stones(ModelGrid.Model, arch));
        Assert.Equal(13, stones.Values.Count);
        Assert.All(stones.Values, static stone => {
            Assert.True(stone.IsValidWithLog(out string log), log);
            Assert.True(stone.IsSolid);
        });
    }

    [Fact]
    public async Task AnEvenPointedArchWithMortarCutsAUniformVerticalCrownJoint() {
        Arch arch = new(ArchShape.First(ArchType.Equilateral), Springings.Span) {
            Ring = new ArchRing(1d, 2d) { Count = 6, Joint = 0.02 },
        };
        RingSection section = arch.Section.ToFin().ThrowIfFail();
        Joint leftEnd = section.StoneEnds(2).End;
        Joint rightStart = section.StoneEnds(3).Start;
        Assert.Equal(-0.001, leftEnd.Intrados.Real, 1e-9);
        Assert.Equal(-0.001, leftEnd.Extrados.Real, 1e-9);
        Assert.Equal(0.001, rightStart.Intrados.Real, 1e-9);
        Assert.Equal(0.001, rightStart.Extrados.Real, 1e-9);

        using Shapes<Brep> stones = await RhinoHost.RunAsync(ArchGeometry.Stones(ModelGrid.Model, arch));
        Assert.Equal(6, stones.Values.Count);
        Assert.All(stones.Values, static stone => Assert.True(stone.IsSolid));
        double gap = stones.Values[3].GetBoundingBox(accurate: true).Min.X - stones.Values[2].GetBoundingBox(accurate: true).Max.X;
        Assert.Equal(0.02, gap, ModelGrid.Model.Absolute);
    }

    [Fact]
    public void SwitchingAKeystonedLancetIntoAnOgeeClampsItsProjectionInsideTheHollowCenter() {
        Arch lancet = new(ArchShape.First(ArchType.Lancet), Springings.Span) {
            Ring = new ArchRing(4d, 1d) { Count = 13, Keystone = true, Projection = 0.5 },
        };
        Arch ogee = lancet with { Shape = ArchShape.First(ArchType.ThreeCenteredOgee) };
        RingSection section = ogee.Section.ToFin().ThrowIfFail();
        Assert.Equal(0.4, section.Ring.Crown, 1e-9);
        Assert.Equal(0.09, section.Ring.KeyProjection, 1e-9);
        Assert.True(section.Rim(section.Ring.KeyProjection).Arcs.IsSome);
    }

    [Fact]
    public void JackArchJointsConvergeBelowTheMiddleWhileTheExtradosStaysLevel()
        => Gen.Int[45, 85].Select(Gen.Int[3, 30], Gen.Int[0, 8]).Sample(static (degrees, count, camber) => {
            ArchShape shape = ArchShape.First(ArchType.Flat).Risen(camber / 100d);
            RingSection section = new(shape, new ArchRing(0.1, 0.2) { Count = count, Slope = double.DegreesToRadians(degrees) });
            double below = 0.5 / double.TanPi((90d - degrees) / 180d);
            Assert.Equal(count + 1, section.Beds.Count);
            Assert.Equal(camber / 100d, section.Inner(1d).Imaginary, 1e-9);
            Assert.All(section.Beds, along => {
                System.Numerics.Complex inner = section.Inner(along);
                System.Numerics.Complex outer = section.Outer(along);
                Assert.Equal(0.1, outer.Imaginary, 1e-9);
                Assert.Equal(inner.Real * (below + outer.Imaginary), outer.Real * (below + inner.Imaginary), 1e-9);
            });
        }, iter: 64);

    [Fact]
    public Task TaperedVoussoirsHaveTheVolumeSweptBetweenTheirTwoRadialBeds()
        => Gen.Int[2, 8].Select(Gen.Int[12, 20]).SampleAsync(async (half, tenths) => {
            Arch arch = Springings.Semicircle with { Ring = new ArchRing(1d, 2d) { Taper = tenths / 10d, Count = 2 * half } };
            using Shapes<Brep> blocks = await RhinoHost.RunAsync(ArchGeometry.Stones(ModelGrid.Model, arch));
            Assert.Equal(2 * half, blocks.Values.Count);
            Assert.All(blocks.Values, (block, index) => {
                int distance = int.Min(index, 2 * half - index - 1);
                double step = (tenths / 10d - 1d) / half;
                double outer = 6d + (half - distance) * step;
                double inner = outer - step;
                double area = double.Pi / (4d * half) * ((outer * outer + outer * inner + inner * inner) / 3d - 25d);
                Assert.True(block.IsSolid);
                Assert.Equal(area * 2d, block.GetVolume(), area * ModelGrid.Model.Absolute);
            });
        }, iter: 6);

    [Fact]
    public async Task PullingDepthThroughTheFaceMovesTheWholeRingToTheOtherSide() {
        ArchState state = new(Springings.Semicircle with { Ring = new ArchRing(1d, 2d) }, [], 0.1);
        Arch moved = ArchParameters.Depth.Written(state, -0.35).ThrowIfFail().Arch;
        Assert.Equal(state.Arch.Span, moved.Span);
        using GeometryBase solid = await RhinoHost.RunAsync(ArchObjects.Definition.Build(ModelGrid.Model, moved));
        BoundingBox box = solid.GetBoundingBox(accurate: true);
        RhinoHost.PointsClose(new(-6d, 0d, 0d), box.Min, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(6d, 6d, 3.5), box.Max, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task RemovingAndRedrawingTheRingChangesTheObjectKindWithoutMovingTheStiltedSoffit() {
        ArchState state = new(Springings.Semicircle with { Ring = new ArchRing(1d, 2d), Stilt = 2d }, [], 1d);
        ArchState bare = ArchParameters.Ring.Written(state, 0d).ThrowIfFail();
        using GeometryBase geometry = await RhinoHost.RunAsync(ArchObjects.Definition.Build(ModelGrid.Model, bare.Arch));
        Curve outline = Assert.IsType<Curve>(geometry, exactMatch: false);
        Assert.Equal(4d + 5d * double.Pi, outline.GetLength(), ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(-5d, 0d, 0d), outline.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(5d, 0d, 0d), outline.PointAtEnd, ModelGrid.Model.Absolute);
        Arch restored = ArchParameters.Ring.Written(bare, 1d).ThrowIfFail().Arch;
        using GeometryBase rebuilt = await RhinoHost.RunAsync(ArchObjects.Definition.Build(ModelGrid.Model, restored));
        Brep ring = Assert.IsType<Brep>(rebuilt);
        const double Area = 4d + 5.5 * double.Pi;
        Assert.Equal(Area * 0.8, ring.GetVolume(), Area * ModelGrid.Model.Absolute);
    }
}
