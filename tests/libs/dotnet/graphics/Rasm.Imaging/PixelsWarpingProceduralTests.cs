using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CsCheck;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Imaging.Tests;

public sealed class PixelsWarpingProceduralTests {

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
    public void PixelTableRejectsWidthsThatCannotDescribeItsStorage(int width) => _ = Expect.FailedReason(PixelTable.Validated([Vector4.One, Vector4.UnitW], width), ImagingReason.Miscounted);

    [Theory]
    [InlineData(0, 10)]
    [InlineData(100_000, 100_000)]
    public void AnEmptyOrUnaddressableFrameIsRefusedBeforeAllocation(int width, int height) => Expect.FailedReason(PixelExtent.Validated(width, height), ImagingReason.Range);

    [Fact]
    public void FittingAnImageKeepsTheLastPartialPixelInEitherOrientation()
        => Gen.Int[1, 200].Select(Gen.Int[1, 200], Gen.Int[1, 200], Gen.Int[1, 200]).Sample(static sizes => {
            (int width, int height, int across, int down) = sizes;
            PixelExtent source = PixelExtent.Validated(width, height).ThrowIfFail();
            PixelExtent bounds = PixelExtent.Validated(across, down).ThrowIfFail();
            PixelExtent scaled = source.Fitted(bounds);

            Assert.Equal(scaled.Transposed, source.Transposed.Fitted(bounds.Transposed));
            Assert.InRange(scaled.Width, 1, int.Min(width, across));
            Assert.InRange(scaled.Height, 1, int.Min(height, down));
            Assert.True(scaled.Width == across || scaled.Height == down || scaled == source);
            Assert.InRange(scaled.Width * height - scaled.Height * width, 1 - width, height - 1);
        });

    [Fact]
    public void AClippedTileClearsUncoveredRowsAndUnassociatesOnlyVisibleColors() {
        PixelExtent size = PixelExtent.Validated(3, 2).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(4, 3).ThrowIfFail();
        Vector4 emission = new(7f, 3f, 1f, 0f);
        Vector4[] tile = [Vector4.One, new(0.5f, 0.125f, 0f, 0.25f), emission, Vector4.UnitY, Vector4.UnitW, new(0f, 0.5f, 0f, 0.5f)];
        PixelFrame frame = new(new Point(-1, 1), size, extent, new PixelContent.Colors(AlphaConvention.Associated), PixelSamples.Fill(tile));
        Vector4[] canvas = PixelSamples.Create(extent.Width, extent.Height, static _ => new Vector4(float.NaN));

        frame.CopyTo(canvas, AlphaConvention.Straight);

        Assert.Equal([
            Vector4.Zero, Vector4.Zero, Vector4.Zero, Vector4.Zero,
            new(2f, 0.5f, 0f, 0.25f), emission, Vector4.Zero, Vector4.Zero,
            Vector4.UnitW, new(0f, 1f, 0f, 0.5f), Vector4.Zero, Vector4.Zero,
        ], canvas);
    }

    [Fact]
    public void AShortSideDistanceScalesWithThePictureInEitherOrientation()
        => Gen.Int[1, 100].Select(Gen.Int[1, 100]).Sample(static sample => {
            (int shortSide, int extra) = sample;
            PixelExtent original = PixelExtent.Validated(shortSide + extra, shortSide).ThrowIfFail();
            ShortSideLength distance = ShortSideLength.Of(3d, original).ThrowIfFail();
            PixelExtent rotated = PixelExtent.Validated(shortSide * 3, original.Width * 3).ThrowIfFail();

            Assert.Equal(9d, distance.Pixels(rotated), 1e-6d);
        });

    public static TheoryData<string, byte[], float[], float> Rows
        => [
            (PixelLayout.Bgra32.Key, [64, 128, 255, 192], [1f, 128f / 255f, 64f / 255f, 192f / 255f], 0f),
            (PixelLayout.Rgba32.Key, [255, 128, 64, 192], [1f, 128f / 255f, 64f / 255f, 192f / 255f], 0f),
            (PixelLayout.Argb32.Key, [192, 255, 128, 64], [1f, 128f / 255f, 64f / 255f, 192f / 255f], 0f),
            (PixelLayout.Bgr24.Key, [64, 128, 255], [1f, 128f / 255f, 64f / 255f, 1f], 1f),
            (PixelLayout.Rgb24.Key, [255, 128, 64], [1f, 128f / 255f, 64f / 255f, 1f], 1f),
            (PixelLayout.Rgb48.Key, MemoryMarshal.AsBytes<ushort>([65535, 32768, 16384]).ToArray(), [1f, 32768f / 65535f, 16384f / 65535f, 1f], 1f),
            (PixelLayout.Rgba64.Key, MemoryMarshal.AsBytes<ushort>([65535, 32768, 16384, 65535]).ToArray(), [1f, 32768f / 65535f, 16384f / 65535f, 1f], 0f),
            (PixelLayout.HalfVector4.Key, MemoryMarshal.AsBytes([(Half)2f, (Half)0.25f, (Half)0.75f, (Half)1f]).ToArray(), [2f, 0.25f, 0.75f, 1f], 0f),
            (PixelLayout.RgbaVector.Key, MemoryMarshal.AsBytes([-0.5f, 0.25f, 2f, 0.5f]).ToArray(), [-0.5f, 0.25f, 2f, 0.5f], 0f),
        ];

    [Theory]
    [MemberData(nameof(Rows))]
    public void ABottomUpRasterSkipsPaddingWithoutChangingChannelOrderOrClampingLight(string layoutKey, byte[] pixel, float[] first, float lastAlpha) {
        Assert.True(PixelLayout.TryGet(layoutKey, out PixelLayout? layout));
        byte[] buffer = [.. new byte[pixel.Length], .. Enumerable.Repeat(byte.MaxValue, 7), .. pixel];
        int stride = buffer.Length - pixel.Length;
        PixelExtent size = PixelExtent.Validated(1, 2).ThrowIfFail();
        GCHandle handle = GCHandle.Alloc(buffer, GCHandleType.Pinned);
        try {
            PixelFrame frame = PixelFrame.From(handle.AddrOfPinnedObject() + stride, -stride, Point.Empty, size, size, layout, new PixelContent.Values());

            Expect.Close([new Vector4(first), new Vector4(0f, 0f, 0f, lastAlpha)], MemoryMarshal.Cast<float, Vector4>(frame.Block), 1e-5f);
        } finally {
            handle.Free();
        }
    }

    [Fact]
    public void NonFiniteShaderCoefficientsAreRefusedEvenWhenTheDoubleIsFinite() {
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
    [InlineData(-2d / 3d, 2d / 5d, 0d)]
    public void LensDistortionWithNoPositiveRealRootDoesNotFold(double k1, double k2, double k3)
        => Assert.True(double.IsPositiveInfinity(LensDistortion.Validated(k1, k2, 0d, 0d, k3).ThrowIfFail().Fold));

    [Fact]
    public void AProjectedFrameCenterFallsAtTheIntersectionOfItsDiagonals()
        => Gen.Int[2, 80].Select(Gen.Int[2, 80]).Sample(static sample => {
            (int top, int bottom) = sample;
            Vector2 origin = new(120f, -80f);
            FrameQuad frame = FrameQuad.Validated(origin + new Vector2(-top, 0f), origin + new Vector2(top, 0f),
                origin + new Vector2(bottom, 100f), origin + new Vector2(-bottom, 100f)).ThrowIfFail();
            Vector4 center = Vector4.Transform(new Vector4(0.5f, 0.5f, 0f, 1f), frame.Homography);

            Assert.Equal(origin.X, center.X / center.W, 1e-3f);
            Assert.Equal(origin.Y + 100f * top / (top + bottom), center.Y / center.W, 1e-3f);
        });

    [Fact]
    public void CrossingTheFrameEdgesCannotFoldThePictureInTwo() => Expect.FailedReason(FrameQuad.Validated(new(0f, 0f), new(10f, 0f), new(0f, 10f), new(10f, 10f)), ImagingReason.Degenerate);

    [Theory]
    [InlineData(40d, 2.8d, false)]
    [InlineData(50d, 2.8d, false)]
    [InlineData(100d, 0d, false)]
    [InlineData(100d, double.PositiveInfinity, false)]
    [InlineData(850d, 2.8d, true)]
    [InlineData(null, 2.8d, true)]
    public void OpticalDefocusUsesTheEditedFocusAndRefusesSingularSettings(double? focus, double aperture, bool accepted) {
        PixelExtent extent = PixelExtent.Validated(320, 180).ThrowIfFail();
        Camera camera = new(Matrix4x4.Identity, new Projection.Rectilinear(extent, ViewWindow.Centered(1f, extent).ThrowIfFail()), None);
        UnitsNet.Length lensFocus = UnitsNet.Length.FromMeters(2d);
        Option<UnitsNet.Length> distance = focus is double millimeters ? Some(UnitsNet.Length.FromMillimeters(millimeters)) : None;
        Fin<Option<PixelPass>> adjusted =
            from optics in LensFocus.Validated(UnitsNet.Length.FromMillimeters(50d), lensFocus, aperture)
            from moved in Bokeh.Depth(new PixelPass.Frame(), new PixelPass.Frame(), Iris.Create(6, 0d, 1d, 0d, 1d), 0d, camera, new VaryingNumber(8f),
                distance, Some(optics))
            select moved;

        double? focused = adjusted.Match<double?>(
            Succ: picture => {
                ImageFilter.BokehGather gather = Assert.IsType<ImageFilter.BokehGather>(Assert.IsType<PixelPass.Filtered>(Assert.Single(picture.ToSeq())).Filter);
                return Assert.IsType<PositionalOperation.BokehDepth>(Assert.IsType<PixelPass.Positional>(gather.Radius).Operation).FocusDistance;
            },
            Fail: error => {
                _ = Expect.FailedReason(Fin.Fail<Option<PixelPass>>(error), ImagingReason.Range);
                return null;
            });

        Assert.Equal(accepted ? (double)distance.IfNone(lensFocus).Meters : (double?)null, focused);
    }

    [Fact]
    public void AFullTurnHasNoFiniteStereographicFrame() => Expect.FailedReason(Projection.Stereographic.Validated(PixelExtent.Reference, Angle.FromRadians(double.Tau)), ImagingReason.Range);

    [Fact]
    public void SubframeSpinSurvivesBillionsOfForwardOrBackwardTurns()
        => Gen.Int[-1_000_000_000, 1_000_000_000].Select(Gen.Int[0, 255]).Sample(static sample => {
            (int whole, int fraction) = sample;
            VortexField vortex = VortexField.Default with { Spin = 0.25f };

            Assert.Equal(fraction / 256f, vortex.Turns(whole * 4d + fraction / 64d));
        });

    [Fact]
    public void ASubnormalBrickPitchCannotIndexThePicture() {
        Matrix3x2 rowless = new(1f, 0f, 0f, 0f, 0f, 0f);
        PixelExtent extent = PixelExtent.Validated(64, 64).ThrowIfFail();
        BrickPattern normal = new(1.2e-38f, 16f, 0.5f, 2, 1f, 0, 0.05f, 0.02f);

        _ = Expect.FailedReason((normal with { RowHeight = 1e-38f }).Fitted(rowless, extent), ImagingReason.Range);
        Assert.Equal(normal, normal.Fitted(rowless, extent).ThrowIfFail());
    }

    [Fact]
    public void HistogramMassIncludesTheSelectedBinAndIgnoresExposureOfTheCounts()
        => Gen.Int[1, 200].Sample(static weight => {
            double share = Assert.Single(Scope.Histogram.Cumulative([weight, weight * 3, weight * 4], 1).ToSeq());

            Assert.Equal(0.5d, share);
        });

    [Fact]
    public void AHistogramWithoutLightHasNoPercentile() => Assert.True(Scope.Histogram.Cumulative([0f, 0f], 0).IsNone);

    [Theory]
    [InlineData(0.25d, 1)]
    [InlineData(16.01d, 17)]
    [InlineData(11_585d, 11_585)]
    public void GlyphsPreserveEachGraphemeAndDeriveTheirAtlas(double cell, int side) {
        ProceduralField.Glyphs glyphs = ProceduralField.Glyphs.Validated("A👩‍🔬e\u0301", cell).ThrowIfFail();
        Assert.Equal(["A", "👩‍🔬", "e\u0301"], glyphs.Elements);
        Assert.Equal((side * 2, side * 2), (glyphs.Extent.Width, glyphs.Extent.Height));
    }

    [Theory]
    [InlineData("", 16d)]
    [InlineData("A\u2028", 16d)]
    [InlineData("👩‍🔬A👩‍🔬", 16d)]
    [InlineData("A\nB", 16d)]
    [InlineData("AB", 0d)]
    [InlineData("AB", -1d)]
    [InlineData("AB", double.NaN)]
    [InlineData("AB", double.PositiveInfinity)]
    [InlineData("ABC", 11_585.5d)]
    [InlineData("AB", 2_147_483_648d)]
    public void GlyphsRejectInvalidGraphemesCellsAndAtlasSizes(string characters, double cell) => _ = Expect.FailedReason(ProceduralField.Glyphs.Validated(characters, cell), ImagingReason.Range);

    [Theory]
    [InlineData(double.NaN)]
    [InlineData(-1d)]
    [InlineData(double.NegativeInfinity)]
    public void CellMeansRefusesAnUndefinedOrNegativePitch(double pitch)
        => _ = Expect.FailedReason(ProceduralField.CellMeans.Fit(new PixelPass.Frame(), PixelExtent.Validated(8, 4).ThrowIfFail(), pitch, 1d), ImagingReason.Range);

    [Theory]
    [InlineData(double.PositiveInfinity, 1)]
    [InlineData(0d, 8)]
    [InlineData(3d, 3)]
    [InlineData(16d, 1)]
    public void CellMeansRoundsPixelsPerPitchIntoTheFrame(double pitch, int across)
        => Assert.Equal(PixelExtent.Validated(across, 4).ThrowIfFail(),
            ProceduralField.CellMeans.Fit(new PixelPass.Frame(), PixelExtent.Validated(8, 4).ThrowIfFail(), pitch, 1d).ThrowIfFail().Extent);
}
