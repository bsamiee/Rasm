using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rhino;
using Rhino.Collections;
using Xunit;

namespace Arches.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StateAndTransformTests {

    // --- [VALIDATION]

    [Theory]
    [InlineData(0d)]
    [InlineData(-0.1)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void KeystoneWidthMustBePositiveAndFinite(double width)
        => Assert.Equal(ArchReason.KeystoneOutside, Keystone.Validated(width, 0.2).RequireFailure().Single<Fault<ArchReason>>().Reason);

    [Theory]
    [InlineData(-0.1)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void KeystoneProjectionMustBeNonnegativeAndFinite(double projection)
        => Assert.Equal(ArchReason.KeystoneOutside, Keystone.Validated(1.5, projection).RequireFailure().Single<Fault<ArchReason>>().Reason);

    [Theory]
    [InlineData(0d)]
    [InlineData(-0.1)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void RingMustBePositiveAndFinite(double ring)
        => Assert.Equal(ArchReason.RingOutside, ArchBody.Validated(ring, 2d, 3, None).RequireFailure().Single<Fault<ArchReason>>().Reason);

    [Theory]
    [InlineData(0d)]
    [InlineData(double.NaN)]
    [InlineData(double.NegativeInfinity)]
    public void DepthMustBeNonzeroAndFinite(double depth)
        => Assert.Equal(ArchReason.DepthOutside, ArchBody.Validated(1d, depth, 3, None).RequireFailure().Single<Fault<ArchReason>>().Reason);

    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    public void VoussoirsMustIncludeAtLeastOneStone(int count)
        => Assert.Equal(ArchReason.VoussoirsOutside, ArchBody.Validated(1d, 2d, count, None).RequireFailure().Single<Fault<ArchReason>>().Reason);

    [Theory]
    [InlineData(1, 1)]
    [InlineData(4, 5)]
    [InlineData(5, 5)]
    public void KeyedBodiesRetainSignedDepthAndHaveAnOddStoneCount(int requested, int expected) {
        ArchBody body = ArchBody.Validated(1d, -2d, requested, Some(Keystone.Validated(1.5, 0.3).ThrowIfFail())).ThrowIfFail();
        Assert.Equal(expected, body.Voussoirs);
        Assert.Equal(-2d, body.Depth);
        Assert.Equal((1d, Some(1.3)), (body.Ring, body.CrownRing));
    }

    // --- [RISE]

    [Theory]
    [InlineData(8d, 5d)]
    [InlineData(-8d, -5d)]
    [InlineData(-3d, -3d)]
    [InlineData(2d, 2d)]
    public void SegmentalRiseClampsMagnitudeButNotSign(double input, double expected) {
        ArchState state = Segmental(input);
        Assert.Equal(expected, state.Rise, RhinoMath.ZeroTolerance);
        Assert.Equal(new Vector3d(0d, double.CopySign(1d, expected), 0d), state.Frame.Plane.YAxis);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(5d)]
    [InlineData(-5d)]
    [InlineData(5.001)]
    public void ExplicitRisenRejectsValuesOutsideTheToleranceInset(double requested)
        => Assert.Equal(ArchReason.RiseOutside, Segmental(3d).Risen(s_tolerance, requested).RequireFailure().Single<Fault<ArchReason>>().Reason);

    [Theory]
    [InlineData(0.001)]
    [InlineData(4.999)]
    [InlineData(-4.999)]
    public void ExplicitRisenAcceptsTheToleranceInsetBoundaries(double requested)
        => Assert.Equal(requested, Segmental(3d).Risen(s_tolerance, requested).ThrowIfFail().Rise);

    // --- [PERSISTENCE]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void CodecRoundTripRetainsChoicePlacementSignedDimensionsAndOptionalKeystone(bool keyed) {
        ArchState state = new(
            ArchChoice.Validated(Arch.Multifoil, ArchCrown.Pointed, 11).ThrowIfFail(),
            ArchSpan.Validated(new(2d, 4d, 6d), new(2d, 14d, 6d), Vector3d.ZAxis).ThrowIfFail(),
            -8d,
            ArchForm.Body,
            ArchBody.Validated(0.8, -3d, 5, keyed ? Some(Keystone.Validated(1.4, 0.2).ThrowIfFail()) : None).ThrowIfFail());
        ArchivableDictionary encoded = ArchState.Definition.Codec.ToDictionary(state).ThrowIfFail();
        StoredRecord<ArchState>.Decoded read = Assert.IsType<StoredRecord<ArchState>.Decoded>(ArchState.Definition.Codec.FromDictionary(encoded).ThrowIfFail());
        Assert.Equal(state.Choice, read.Value.Choice);
        Assert.Equal(state.Span, read.Value.Span);
        Assert.Equal(state.Rise, read.Value.Rise);
        Assert.Equal(state.Form, read.Value.Form);
        Assert.Equal(state.Body, read.Value.Body);
    }

    // --- [TRANSFORMS]

    [Fact]
    public void NonuniformOrthogonalScaleChangesLengthRiseRingDepthAndProjectionButNotStoneWidth() {
        ArchState state = Segmental(3d);
        ArchState scaled = ArchState.Definition.Transformed(state, Transform.Scale(Plane.WorldXY, 2d, 3d, 4d)).ThrowIfFail();
        Assert.Equal(new Point3d(-10d, 0d, 0d), scaled.Span.Start);
        Assert.Equal(new Point3d(10d, 0d, 0d), scaled.Span.End);
        Assert.Equal(9d, scaled.Rise, RhinoMath.ZeroTolerance);
        Assert.Equal(3d, scaled.Body.Ring, RhinoMath.ZeroTolerance);
        Assert.Equal(-8d, scaled.Body.Depth, RhinoMath.ZeroTolerance);
        Assert.Equal(state.Body.Voussoirs, scaled.Body.Voussoirs);
        Keystone key = scaled.Body.Keystone.IfNone(static () => throw new InvalidOperationException("Transformed body lost its keystone"));
        Assert.Equal(1.4, key.Width, RhinoMath.ZeroTolerance);
        Assert.Equal(0.6, key.Projection, RhinoMath.ZeroTolerance);
    }

    [Fact]
    public void MirrorAcrossTheSpanPlaneReversesExtrusionWithoutReversingRise() {
        ArchState state = Segmental(-3d);
        ArchState mirrored = ArchState.Definition.Transformed(state, Transform.Mirror(Point3d.Origin, Vector3d.ZAxis)).ThrowIfFail();
        Assert.Equal(state.Span, mirrored.Span);
        Assert.Equal(-3d, mirrored.Rise, RhinoMath.ZeroTolerance);
        Assert.Equal(2d, mirrored.Body.Depth, RhinoMath.ZeroTolerance);
        Assert.Equal((state.Body.Ring, state.Body.CrownRing), (mirrored.Body.Ring, mirrored.Body.CrownRing));
    }

    [Fact]
    public void SingularTransformCollapsingBaselineFailsAsDegenerate()
        => Assert.Equal(ArchReason.Degenerate, ArchState.Definition.Transformed(Segmental(3d), Transform.Scale(Plane.WorldXY, 0d, 1d, 1d)).RequireFailure().Single<Fault<ArchReason>>().Reason);

    // --- [FIXTURES]

    private static readonly Tolerances s_tolerance = Tolerances.Validated(0.001, 0.01, double.DegreesToRadians(1d)).ThrowIfFail();

    private static ArchState Segmental(double rise)
        => new(ArchChoice.First(Arch.Segmental), ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail(), rise,
            ArchForm.Body, ArchBody.Validated(1d, -2d, 5, Some(Keystone.Validated(1.4, 0.2).ThrowIfFail())).ThrowIfFail());
}
