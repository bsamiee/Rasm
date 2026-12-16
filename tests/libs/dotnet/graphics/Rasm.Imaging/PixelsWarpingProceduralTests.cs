using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CsCheck;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using UnitsNet;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PixelsWarpingProceduralTests {

    // --- [PIXELS_AND_LAYOUTS]

    [Fact]
    public void PixelTableRejectsDefaultAndEmptyStorage() {
        _ = Expect.FailedReason(PixelTable.Validated(default, 1), ImagingReason.Miscounted);
        _ = Expect.FailedReason(PixelTable.Validated([], 1), ImagingReason.Miscounted);
        _ = Expect.FailedReason(PixelTable.Row([]), ImagingReason.Miscounted);
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(0)]
    [InlineData(3)]
    public void PixelTableRejectsWidthsThatCannotDescribeItsStorage(int width)
        => _ = Expect.FailedReason(PixelTable.Validated([Vector4.One, Vector4.UnitW], width), ImagingReason.Miscounted);

    [Fact]
    public void PixelTableRowKeepsTexelsInInputOrder() {
        PixelTable row = PixelTable.Row([Vector4.UnitW, Vector4.One]).ThrowIfFail();
        Assert.Equal(2, row.Width);
        Assert.Equal([Vector4.UnitW, Vector4.One], row.Texels);
    }

    [Fact]
    public void PixelExtentShortSideLengthAndAllNinePixelLayoutsDecodeArbitraryStrides() {
        _ = Expect.FailedReason(PixelExtent.Validated(0, 10), ImagingReason.Range);
        _ = Expect.FailedReason(PixelExtent.Validated(100_000, 100_000), ImagingReason.Range);

        PixelExtent hd = PixelExtent.Validated(1920, 1080).ThrowIfFail();
        PixelExtent fitted = hd.Fitted(PixelExtent.Validated(640, 640).ThrowIfFail());
        Assert.Equal(640, fitted.Width);
        Assert.Equal(360, fitted.Height);
        Assert.Equal(1080, hd.ShortSide);
        Assert.Equal(540d, ShortSideLength.Create(0.5f).Pixels(hd), 1e-6d);
        Assert.False(ShortSideLength.TryCreate(0f, out _, out _));

        VerifyLayout(PixelLayout.Bgra32, [64, 128, 255, 255], new(1f, 128f / 255f, 64f / 255f, 1f), 1e-3f);
        VerifyLayout(PixelLayout.Rgba32, [255, 128, 64, 255], new(1f, 128f / 255f, 64f / 255f, 1f), 1e-3f);
        VerifyLayout(PixelLayout.Argb32, [255, 255, 128, 64], new(1f, 128f / 255f, 64f / 255f, 1f), 1e-3f);
        VerifyLayout(PixelLayout.Bgr24, [64, 128, 255], new(1f, 128f / 255f, 64f / 255f, 1f), 1e-3f);
        VerifyLayout(PixelLayout.Rgb24, [255, 128, 64], new(1f, 128f / 255f, 64f / 255f, 1f), 1e-3f);
        VerifyLayout(PixelLayout.Rgb48, MemoryMarshal.AsBytes<ushort>([65535, 32768, 16384]).ToArray(), new(1f, 32768f / 65535f, 16384f / 65535f, 1f), 1e-4f);
        VerifyLayout(PixelLayout.Rgba64, MemoryMarshal.AsBytes<ushort>([65535, 32768, 16384, 65535]).ToArray(), new(1f, 32768f / 65535f, 16384f / 65535f, 1f), 1e-4f);
        VerifyLayout(PixelLayout.HalfVector4, MemoryMarshal.AsBytes([(Half)0.5f, (Half)0.25f, (Half)0.75f, (Half)1f]).ToArray(), new(0.5f, 0.25f, 0.75f, 1f), 1e-3f);
        VerifyLayout(PixelLayout.RgbaVector, MemoryMarshal.AsBytes([0.5f, 0.25f, 0.75f, 0.5f]).ToArray(), new(0.5f, 0.25f, 0.75f, 0.5f), 1e-6f);
    }

    // --- [CAMERAS_AND_PROJECTIONS]

    [Fact]
    public void LensDistortionTestsTheRoundedSinglePrecisionCoefficient() {
        double roundsToFinite = double.BitIncrement(float.MaxValue);
        Assert.Equal(roundsToFinite, LensDistortion.Validated(0d, 0d, roundsToFinite, -0d, 0d).ThrowIfFail().P1);
        _ = Expect.FailedReason(LensDistortion.Validated(0d, 0d, double.MaxValue, 0d, 0d), ImagingReason.Range);
        _ = Expect.FailedReason(LensDistortion.Validated(0d, 0d, 0d, 0d, double.NaN), ImagingReason.Range);
    }

    [Fact]
    public void LensDistortionFoldChoosesTheEarliestPositiveRootOfFactoredRadialPolynomials()
        => Gen.Int[1, 8].Select(Gen.Int[1, 8], Gen.Int[1, 8]).Sample(static sample => {
            (int first, int separation, int negative) = sample;
            double a = 1d / first;
            double b = 1d / (first + separation);
            double c = 1d / negative;
            LensDistortion lens = LensDistortion.Validated((c - a - b) / 3d, (a * b - a * c - b * c) / 5d, 0d, 0d, a * b * c / 7d).ThrowIfFail();

            Assert.Equal(first, lens.Fold, 1e-6d);
        });

    [Theory]
    [InlineData(-0.2d, 0d, 0d, 1d / 0.6d)]
    [InlineData(-2d / 9d, -1d / 60d, 1d / 84d, 2d)]
    public void LensDistortionFoldDetectsLinearAndRepeatedPositiveRoots(double k1, double k2, double k3, double expected)
        => Assert.Equal(expected, LensDistortion.Validated(k1, k2, 0d, 0d, k3).ThrowIfFail().Fold, 1e-6d);

    [Theory]
    [InlineData(0d, 0d, 0d)]
    [InlineData(1d / 3d, 1d / 5d, 1d / 7d)]
    public void LensDistortionWithNoPositiveRealRootDoesNotFold(double k1, double k2, double k3)
        => Assert.True(double.IsPositiveInfinity(LensDistortion.Validated(k1, k2, 0d, 0d, k3).ThrowIfFail().Fold));

    [Fact]
    public void CameraFrameQuadAndProjectionsValidateGeometryAndInverses() {
        PixelExtent extent = PixelExtent.Validated(1920, 1080).ThrowIfFail();
        ViewWindow window = ViewWindow.Centered(2f, extent).ThrowIfFail().Raised(0.1f).ThrowIfFail();
        Assert.Equal(0.1f, window.Center.Y, 1e-6f);
        _ = Expect.FailedReason(ViewWindow.Validated(Vector2.Zero, new(0f, 1f)), ImagingReason.Range);
        _ = Expect.FailedReason(LensFocus.Validated(UnitsNet.Length.FromMillimeters(50d), UnitsNet.Length.FromMillimeters(40d), 2.8d), ImagingReason.Range);

        FrameQuad quad = FrameQuad.Validated(new(10f, 20f), new(110f, 25f), new(105f, 95f), new(15f, 90f)).ThrowIfFail();
        Assert.False(quad.Mirrored);
        Matrix4x4 product = quad.Homography * quad.Inverse;
        Assert.Equal(1f, product.M11, 1e-4f);
        Assert.Equal(1f, product.M22, 1e-4f);
        _ = Expect.FailedReason(FrameQuad.Validated(new(0f, 0f), new(10f, 0f), new(0f, 10f), new(10f, 10f)), ImagingReason.Degenerate);

        Assert.True(Projection.Equidistant.Validated(extent, Angle.FromDegrees(180d)).IsSucc);
        _ = Expect.FailedReason(Projection.Equidistant.Validated(extent, Angle.Zero), ImagingReason.Range);
        Assert.True(Projection.Stereographic.Validated(extent, Angle.FromDegrees(180d)).IsSucc);
        _ = Expect.FailedReason(Projection.Stereographic.Validated(extent, Angle.FromRadians(double.Tau)), ImagingReason.Range);
        Assert.True(Projection.Panini.Validated(extent, Angle.FromDegrees(120d), 1f, 0.5f).IsSucc);
        _ = Expect.FailedReason(Projection.Panini.Validated(extent, Angle.FromDegrees(360d), 1f, 0f), ImagingReason.Range);
        Assert.Equal((WrapMode.Periodic, WrapMode.Clamp), new Projection.Equirectangular(extent).Wrap);
    }

    // --- [WARPING_AND_PROCEDURAL]

    [Fact]
    public void PoseCoordinateMapNoiseBrickVortexParticlesDistanceFieldAndScopesValidate() {
        Pose pose = Pose.Validated(new(10f, -5f), 0.3f, new(1.5f, 0.8f), new(0.1f, -0.05f), new(50f, 50f)).ThrowIfFail();
        Vector2 point = new(120f, 80f);
        Matrix3x2 forward = Matrix3x2.CreateScale(pose.Scale, pose.Pivot) * Matrix3x2.CreateSkew(pose.Skew.X, 0f, pose.Pivot) * Matrix3x2.CreateSkew(0f, pose.Skew.Y, pose.Pivot) * Matrix3x2.CreateRotation(-pose.Rotation, pose.Pivot) * Matrix3x2.CreateTranslation(pose.Offset);
        Vector2 roundTripped = Vector2.Transform(Vector2.Transform(point, forward), pose.Inverse);
        Assert.Equal(point.X, roundTripped.X, 1e-3f);
        Assert.Equal(point.Y, roundTripped.Y, 1e-3f);
        _ = Expect.FailedReason(Pose.Validated(Vector2.Zero, 0f, new(-1f, 1f), Vector2.Zero, Vector2.Zero), ImagingReason.Range);

        Seq<WarpSample> dispersed = CoordinateMap.Dispersed(new GaussLegendreRule(-1d, 1d, 4), LensDistortion.Validated(-0.1d, 0d, 0d, 0d, 0d).ThrowIfFail(), 0.2d, static lens => new CoordinateMap.Polar(Inverse: false, new((float)lens.K1, 0f), Sampling.Linear, (WrapMode.Black, WrapMode.Black))).ThrowIfFail();
        Vector4 gains = dispersed.Fold(Vector4.Zero, static (sum, sample) => sum + sample.Gains);
        Assert.Equal(0.5f, gains.X, 1e-5f);
        Assert.Equal(1f, gains.Y, 1e-5f);
        Assert.Equal(0.5f, gains.Z, 1e-5f);
        Assert.Equal(2f, gains.W, 1e-5f);
        Assert.InRange(Assert.IsType<CoordinateMap.Polar>(dispersed[0].Map).Center.X, -0.15f, -0.1f);
        Assert.InRange(Assert.IsType<CoordinateMap.Polar>(dispersed[^1].Map).Center.X, -0.1f, -0.05f);

        Assert.False(PerlinNoise.TryCreate(NoiseDimensions.Three, Octaves.Create(15f, 1f, 2f), float.MaxValue, Fractal.Fbm, 0f, 1f, out _, out _));
        Assert.False(VoronoiNoise.TryCreate(NoiseDimensions.Two, Octaves.Create(2f, 0.5f, 2f), VoronoiFeature.F1, 0f, 0.5f, 0f, out _, out _));
        Assert.False(GaborNoise.TryCreate(NoiseDimensions.Two, -1f, 0.5f, Angle.Zero, out _, out _));
        Assert.False(WaveNoise.TryCreate(NoiseDimensions.Two, Octaves.Create(2f, 0.5f, 2f), 2000f, WaveType.Bands, WaveProfile.Sine, Angle.Zero, 1f, out _, out _));
        Assert.False(MagicNoise.TryCreate(11, 1f, out _, out _));

        PixelExtent extent = PixelExtent.Validated(64, 64).ThrowIfFail();
        Assert.True(new BrickPattern(8f, 16f, 0.5f, 2, 1f, 0, 0.05f, 0.02f).Fitted(Matrix3x2.Identity, extent).IsSucc);
        _ = Expect.FailedReason(new BrickPattern(1e-38f, 16f, 0.5f, 2, 1f, 0, 0.05f, 0.02f).Fitted(Matrix3x2.Identity, extent), ImagingReason.Range);

        float turns = VortexField.Default.Turns(1e9d);
        Assert.InRange(turns, 0f, 1f);

        ProceduralField.Particles particles = new(
            new PointScatter(new VaryingNumber(0.5f), new VaryingNumber(0.011f), new VaryingNumber(1f), 0.1f, 0f, 0.15f, 0.1f, 2, 0d, 1d, 0f, new HashSeed(1, 0, 0)), 0.1f, Angle.Zero, 0.5f, NoiseBasis.Perlin.Plain, 0f, 0f, 2f, 0.5f, 0.5f,
            Iris.Create(6, 0d, 1d, 0d, 1d), 0f, 0.04d, 0.1f, Covering: false, RampTable.From(RampSampling.Endpoint, [Vector4.One]).ThrowIfFail(),
            RampTable.From(RampSampling.Endpoint, [Vector4.One]).ThrowIfFail(), RampTable.From(RampSampling.Endpoint, [Vector4.One]).ThrowIfFail(),
            0f, 0f, 0f, 0f, 0.1f, None, new GaussLegendreRule(-1d, 1d, 4), new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()));
        Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> strata = particles.Lattices(extent);
        Assert.NotEmpty(strata);
        Assert.All(strata, static lattice => {
            Assert.True(lattice.Window.X > 0f && lattice.Window.Z > 0f && lattice.Window.W > 0f);
            Assert.True(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(lattice.Window)));
        });

        _ = Expect.FailedReason(DistanceField.Ellipse.Validated(new(0f, 1f), 2f), ImagingReason.Degenerate);
        _ = Expect.FailedReason(DistanceField.Polygon.Validated(Vector2.One, 2, 0f, 0f), ImagingReason.Degenerate);
        Assert.Equal(8L, CellGrid.Fit(extent, 8d, 8d).Columns);
        Assert.Equal(0.25f * float.Cos(float.Pi / 4f), HalftoneScreen.Default.Frame(4d).M11, 1e-6f);

        Scope.Histogram histogram = Scope.Histogram.Validated(8, 4, Gamut.StandardRgb).ThrowIfFail();
        Assert.Equal(41, histogram.Bins);
        Assert.Equal(0.5f, histogram.LowerBound(4), 1e-6f);
        Assert.Equal(1f, histogram.LowerBound(8), 1e-6f);
        Assert.Equal(Some(0.75d), Scope.Histogram.Cumulative([1f, 2f, 1f], 1));
        Assert.True(Scope.Histogram.Cumulative([0f, 0f], 0).IsNone);
        _ = Expect.FailedReason(Scope.Vectorscope.Validated(extent, YbrConfiguration.Rec709, 0f), ImagingReason.Range);
    }

    [Theory]
    [InlineData(0.25d, 1)]
    [InlineData(16.01d, 17)]
    public void GlyphsPreserveEachGraphemeAndDeriveTheirAtlas(double cell, int side) {
        ProceduralField.Glyphs glyphs = ProceduralField.Glyphs.Validated("A😀B", "Menlo", cell).ThrowIfFail();
        Assert.Equal(["A", "😀", "B"], glyphs.Elements);
        Assert.Equal((cell, side, 2, side * 2, side * 2), (glyphs.Cell, glyphs.Side, glyphs.Columns, glyphs.Extent.Width, glyphs.Extent.Height));
    }

    [Theory]
    [InlineData("ABA", 16d)]
    [InlineData("A\nB", 16d)]
    [InlineData("AB", 0d)]
    [InlineData("AB", -1d)]
    [InlineData("AB", double.NaN)]
    [InlineData("AB", double.PositiveInfinity)]
    [InlineData("ABC", 12_000d)]
    [InlineData("AB", 2_147_483_648d)]
    public void GlyphsRejectInvalidGraphemesCellsAndAtlasSizes(string characters, double cell)
        => _ = Expect.FailedReason(ProceduralField.Glyphs.Validated(characters, "Menlo", cell), ImagingReason.Range);

    // --- [FIXTURES]

    private static void VerifyLayout(PixelLayout layout, byte[] pixelBytes, Vector4 expected, float tolerance) {
        int stride = layout.Bytes + 7;
        byte[] buffer = new byte[stride * 2];
        pixelBytes.CopyTo(buffer, 0);
        pixelBytes.CopyTo(buffer, stride);
        PixelExtent size = PixelExtent.Validated(1, 2).ThrowIfFail();
        GCHandle handle = GCHandle.Alloc(buffer, GCHandleType.Pinned);
        try {
            PixelFrame frame = PixelFrame.From(handle.AddrOfPinnedObject(), stride, Point.Empty, size, size, layout, new PixelContent.Values());
            Assert.All(Enumerable.Range(0, 2), y => {
                Vector4 actual = frame.View.Span[y, 0];
                Assert.Equal(expected.X, actual.X, tolerance);
                Assert.Equal(expected.Y, actual.Y, tolerance);
                Assert.Equal(expected.Z, actual.Z, tolerance);
                Assert.Equal(expected.W, actual.W, tolerance);
            });
        } finally {
            handle.Free();
        }
    }
}
