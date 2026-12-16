using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using Rasm.RhinoCommon.Documents.Attachments;
using Rhino;
using Rhino.Collections;
using Xunit;

namespace Arches.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ArchTests {

    // --- [STONES]

    [Theory]
    [InlineData(1, 1)]
    [InlineData(4, 5)]
    [InlineData(5, 5)]
    public void KeyedRingsHaveAnOddStoneCount(int requested, int expected) {
        ArchRing ring = new(1d, 2d) { Count = requested, Keystone = true, KeyProjection = 0.3 };
        Assert.Equal(expected, ring.Count);
        Assert.Equal(0.3, ring.KeyProjection, RhinoMath.ZeroTolerance);
    }

    // --- [RISE]

    [Theory]
    [InlineData(8d, 5d)]
    [InlineData(-8d, -5d)]
    [InlineData(-3d, -3d)]
    [InlineData(2d, 2d)]
    public void SegmentalRiseClampsMagnitudeButNotSign(double input, double expected) {
        Arch arch = Segmental(input);
        Assert.Equal(expected, arch.Rise, RhinoMath.ZeroTolerance);
        Assert.Equal(new Vector3d(0d, double.CopySign(1d, expected), 0d), arch.Facing.YAxis);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(5.001)]
    [InlineData(-5.001)]
    public void TypedRisesPastALimitAreRefusedWithItsReason(double requested)
        => Assert.Equal(
            requested is 0d ? ArchReason.Sunk : ArchReason.HalfCirclePassed,
            ArchParts.Rise.Written(new ArchState(Segmental(3d), [], 1d), requested).RequireFailure().Single<Fault<ArchReason>>().Reason);

    [Theory]
    [InlineData(0.1)]
    [InlineData(5d)]
    [InlineData(-4.999)]
    public void TypedRisesUpToALimitAreTaken(double requested)
        => Assert.Equal(requested, ArchParts.Rise.Written(new ArchState(Segmental(3d), [], 1d), requested).ThrowIfFail().Rise, RhinoMath.ZeroTolerance);

    // --- [PERSISTENCE]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void CodecRoundTripRetainsShapePlacementAndStones(bool keyed) {
        Arch arch = new(
            ArchShape.Create(ArchType.Multifoil, ArchCrown.Pointed, 11, 0d),
            ArchSpan.Validated(new(2d, 4d, 6d), new(2d, 14d, 6d), Vector3d.ZAxis).ThrowIfFail()) {
            Stilt = 0.4, Ring = new ArchRing(0.8, 3d) { Count = 5, Keystone = keyed, LeftJamb = 0.1 }, Row = new ArchRow(3) { Pier = Some(2d) }, Wall = Some(new ArchWall(1d, 3d)),
        };
        ArchivableDictionary encoded = Arch.Definition.Codec.ToDictionary(arch).ThrowIfFail();
        StoredRecord<Arch>.Decoded read = Assert.IsType<StoredRecord<Arch>.Decoded>(Arch.Definition.Codec.FromDictionary(encoded).ThrowIfFail());
        Assert.Equal(arch, read.Value);
    }

    // --- [TRANSFORMS]

    [Fact]
    public void NonuniformOrthogonalScaleChangesLengthRiseRingDepthAndProjectionButNotStoneWidth() {
        Arch arch = Segmental(3d);
        Arch scaled = Arch.Definition.Transformed(arch, Transform.Scale(Plane.WorldXY, 2d, 3d, 4d)).ThrowIfFail();
        Assert.Equal(new Point3d(-10d, 0d, 0d), scaled.Span.Start);
        Assert.Equal(new Point3d(10d, 0d, 0d), scaled.Span.End);
        Assert.Equal(9d, scaled.Rise, RhinoMath.ZeroTolerance);
        ArchRing ring = Ring(scaled);
        Assert.Equal(3d, ring.Crown, RhinoMath.ZeroTolerance);
        Assert.Equal(8d, ring.Depth, RhinoMath.ZeroTolerance);
        Assert.Equal(Ring(arch).Count, ring.Count);
        Assert.Equal(1.4, ring.KeyWidth, RhinoMath.ZeroTolerance);
        Assert.Equal(0.6, ring.KeyProjection, RhinoMath.ZeroTolerance);
    }

    [Fact]
    public void MirrorAcrossTheSpanPlaneMovesTheFrontFaceWithoutReversingRise() {
        Arch arch = Segmental(-3d);
        Arch mirrored = Arch.Definition.Transformed(arch, Transform.Mirror(Point3d.Origin, Vector3d.ZAxis)).ThrowIfFail();
        Assert.Equal(new Point3d(-5d, 0d, 2d), mirrored.Span.Start);
        Assert.Equal(new Point3d(5d, 0d, 2d), mirrored.Span.End);
        Assert.Equal(-3d, mirrored.Rise, RhinoMath.ZeroTolerance);
        Assert.Equal(Ring(arch).Depth, Ring(mirrored).Depth, RhinoMath.ZeroTolerance);
        Assert.Equal((Ring(arch).Crown, Ring(arch).KeyProjection), (Ring(mirrored).Crown, Ring(mirrored).KeyProjection));
    }

    [Fact]
    public void SingularTransformCollapsingBaselineFailsAsDegenerate()
        => Assert.Equal(
            ArchReason.Degenerate,
            Arch.Definition.Transformed(Segmental(3d), Transform.Scale(Plane.WorldXY, 0d, 1d, 1d)).RequireFailure().Single<Fault<ArchReason>>().Reason);

    // --- [FIXTURES]

    private static ArchRing Ring(Arch arch) => arch.Ring.IfNone(static () => throw new InvalidOperationException("Arch lost its stones"));

    private static Arch Segmental(double rise)
        => new(ArchShape.First(ArchType.Segmental).Risen(rise / 10d), ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail()) {
            Ring = new ArchRing(1d, 2d) { Count = 5, KeyWidth = 1.4, KeyProjection = 0.2 },
        };
}
