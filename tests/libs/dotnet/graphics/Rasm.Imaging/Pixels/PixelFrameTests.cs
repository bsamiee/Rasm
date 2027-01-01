using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CsCheck;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using SixLabors.ImageSharp.PixelFormats;
using Xunit;

namespace Rasm.Imaging.Tests.Pixels;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PixelFrameTests {
    [Fact]
    public void ATableWithoutTexelsOrWithARowCutShortIsRefused() {
        _ = Expect.FailedReason(Picture.Table([]), ImagingReason.Miscounted);
        _ = Expect.FailedReason(Picture.Table([Vector4.One, Vector4.UnitW], -1), ImagingReason.Miscounted);
        _ = Expect.FailedReason(Picture.Table([Vector4.One, Vector4.UnitW], 0), ImagingReason.Miscounted);
        _ = Expect.FailedReason(Picture.Table([Vector4.One, Vector4.UnitW], 3), ImagingReason.Miscounted);
    }

    [Fact]
    public void AnEmptyOrUnaddressableFrameIsRefusedBeforeAllocation() {
        _ = Expect.FailedReason(PixelExtent.Validated(0, 10), ImagingReason.Range);
        PixelExtent poster = PixelExtent.Validated(100_000, 100_000).ThrowIfFail();

        _ = Expect.FailedReason(Try.lift(() => new PixelFrame(default, poster, poster, new PixelContent.Values(), static _ => { })).Run(), ImagingReason.Oversize);
    }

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
    public void AShortSideDistanceScalesWithThePictureInEitherOrientation()
        => Gen.Int[1, 100].Select(Gen.Int[1, 100]).Sample(static sample => {
            (int shortSide, int extra) = sample;
            PixelExtent original = PixelExtent.Validated(shortSide + extra, shortSide).ThrowIfFail();
            ShortSideLength distance = ShortSideLength.Of(3d, original).ThrowIfFail();

            Assert.Equal(9d, distance.Pixels(PixelExtent.Validated(shortSide * 3, original.Width * 3).ThrowIfFail()), 1e-5d);
        });

    [Fact]
    public void ATransparentBorderOnlyDropsTheSamplesOutsideThatAxis() {
        Vector4 left = new(2f, -0.5f, 0.25f, 0.5f);
        Vector4 right = new(0.25f, 1f, 0f, 1f);
        PixelFrame strip = PixelFrame.Row([left, right], new PixelContent.Colors(AlphaConvention.Associated)).ThrowIfFail();
        PixelExtent enlarged = PixelExtent.Validated(4, 2).ThrowIfFail();

        Func<int, Vector4> linear = strip.Resampled(enlarged, (WrapMode.TransparentBlack, WrapMode.Clamp));
        Func<int, Vector4> nearest = strip.Resampled(enlarged, (WrapMode.Periodic, WrapMode.TransparentBlack), blended: false, step: Some((1d, 1d)), origin: (-1, -1));

        int[] pixels = [.. Enumerable.Range(0, enlarged.Width * enlarged.Height)];
        Vector4[] row = [left * 0.75f, left * 0.75f + right * 0.25f, left * 0.25f + right * 0.75f, right * 0.75f];
        Assert.Equal([.. row, .. row], pixels.Select(linear));
        Assert.Equal([Vector4.Zero, Vector4.Zero, Vector4.Zero, Vector4.Zero, right, left, right, left], pixels.Select(nearest));
    }

    [Fact]
    public void SupersamplingSpreadsLightAcrossBothTransparentEdgesWithoutLosingEnergy() {
        Vector4 emission = new(4f, -0.5f, 0.25f, 0f);
        PixelFrame point = PixelFrame.Row([emission], new PixelContent.Colors(AlphaConvention.Associated)).ThrowIfFail();
        PixelExtent tile = PixelExtent.Validated(3, 3).ThrowIfFail();

        Func<int, Vector4> sample = point.Resampled(tile, (WrapMode.TransparentBlack, WrapMode.TransparentBlack), step: Some((1d, 1d)), origin: (-1, -1), samples: 2);

        Vector4 corner = emission / 64f;
        Vector4 edge = 6f * corner;
        Assert.Equal([corner, edge, corner, edge, 36f * corner, edge, corner, edge, corner], Enumerable.Range(0, tile.Width * tile.Height).Select(sample));
    }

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
    public void AnEncodingChangeKeepsSoftEdgesAndLightThatCoversNothing() {
        PixelExtent size = PixelExtent.Validated(3, 1).ThrowIfFail();
        PixelContent.Colors light = new(AlphaConvention.Associated, ColorEncoding.LinearSrgb);
        PixelFrame frame = new(default, size, size, light, PixelSamples.Fill(new Vector4[] { new(0.125f, 0.25f, 0.5f, 0.5f), new(0.5f, 0.5f, 0.5f, 1f), new(0.25f, 0f, 0f, 0f) }));

        PixelFrame signal = frame.Converted(ColorEncoding.Srgb).ThrowIfFail();

        Assert.Equal(light with { Stated = ColorEncoding.Srgb }, signal.Content);
        Expect.Close([new(0.26855f, 0.36768f, 0.5f, 0.5f), new(0.73536f, 0.73536f, 0.73536f, 1f), new(0.5371f, 0f, 0f, 0f)],
            MemoryMarshal.Cast<float, Vector4>(signal.Block), 1e-4f);
    }

    [Fact]
    public void ABottomUpRasterSkipsPaddingWithoutChangingChannelOrderOrClampingLight() {
        PixelExtent size = PixelExtent.Validated(1, 2).ThrowIfFail();
        Vector4 rgba = new(1f, 128f / 255f, 64f / 255f, 192f / 255f);
        Vector4 wide = new(1f, 32768f / 65535f, 16384f / 65535f, 1f);
        Read<Bgra32>([64, 128, 255, 192], rgba);
        Read<Rgba32>([255, 128, 64, 192], rgba);
        Read<Argb32>([192, 255, 128, 64], rgba);
        Read<Bgr24>([64, 128, 255], rgba with { W = 1f }, lastAlpha: 1f);
        Read<Rgb24>([255, 128, 64], rgba with { W = 1f }, lastAlpha: 1f);
        Read<Rgb48>(MemoryMarshal.AsBytes<ushort>([65535, 32768, 16384]), wide, lastAlpha: 1f);
        Read<Rgba64>(MemoryMarshal.AsBytes<ushort>([65535, 32768, 16384, 65535]), wide);
        Read<HalfVector4>(MemoryMarshal.AsBytes([(Half)2f, (Half)0.25f, (Half)0.75f, (Half)1f]), new Vector4(2f, 0.25f, 0.75f, 1f));
        Read<RgbaVector>(MemoryMarshal.AsBytes([-0.5f, 0.25f, 2f, 0.5f]), new Vector4(-0.5f, 0.25f, 2f, 0.5f));

        void Read<TPixel>(ReadOnlySpan<byte> pixel, Vector4 first, float lastAlpha = 0f) where TPixel : unmanaged, IPixel<TPixel> {
            byte[] buffer = [.. new byte[pixel.Length], .. Enumerable.Repeat(byte.MaxValue, 7), .. pixel];
            PixelFrame frame = PixelFrame.From<TPixel>(buffer, pixel.Length - buffer.Length, size, new PixelContent.Values());
            Expect.Close([first, new Vector4(0f, 0f, 0f, lastAlpha)], MemoryMarshal.Cast<float, Vector4>(frame.Block), 1e-5f);
        }
    }
}
