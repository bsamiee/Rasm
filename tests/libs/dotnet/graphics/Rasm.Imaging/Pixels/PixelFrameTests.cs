using System.Collections.Generic;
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
        _ = Expect.FailedReason(Picture.Table([Vector4.One, Vector4.UnitW], 0), ImagingReason.Miscounted);
        _ = Expect.FailedReason(Picture.Table([Vector4.One, Vector4.UnitW], 3), ImagingReason.Miscounted);
    }

    [Fact]
    public void AFrameLargerThanAnArrayIsRefusedBeforeMemoryIsTaken() {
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
    public void RowsReadInBandsAreTheCanvasCopiedWhole() {
        PixelExtent size = PixelExtent.Validated(2_040, 1_090).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(2_048, 1_100).ThrowIfFail();
        Vector4[] tile = PixelSamples.Create(size.Width, size.Height, static sample => new Vector4(sample.X, sample.Y, 1f, 0.5f));
        PixelFrame frame = new(new Point(5, 7), size, extent, new PixelContent.Colors(AlphaConvention.Associated), PixelSamples.Fill(tile));
        Vector4[] whole = new Vector4[extent.Width * extent.Height];
        Vector4[] read = new Vector4[whole.Length];
        List<int> tops = [];

        frame.CopyTo(whole, AlphaConvention.Straight);
        frame.Read(AlphaConvention.Straight, (top, rows) => {
            tops.Add(top);
            rows.CopyTo(read.AsSpan(top * extent.Width));
        }).ThrowIfFail();

        Assert.True(tops.Count > 1);
        Assert.Equal(whole, read);
    }

    [Fact]
    public void ADigestTellsFramesApartByPixelsPlaceAndWhatColorsMean() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelContent.Colors colors = new(AlphaConvention.Associated);
        PixelFrame Framed(float red, int left = 0, PixelContent? content = null) => new(new Point(left, 0), extent, extent, content ?? colors, PixelSamples.Fill([new(red), Vector4.One]));
        UInt128 digest = Framed(0.25f).Digest;

        Assert.Equal(digest, Framed(0.25f).Digest);
        Assert.DoesNotContain(digest, new[] { Framed(0.5f), Framed(0.25f, left: 1), Framed(0.25f, content: new PixelContent.Values()) }.Select(static frame => frame.Digest));
    }

    [Fact]
    public void AnEncodingChangeKeepsSoftEdgesAndLightThatCoversNothing() {
        PixelExtent size = PixelExtent.Validated(3, 1).ThrowIfFail();
        PixelContent.Colors light = new(AlphaConvention.Associated, ColorEncoding.Linear(Gamut.StandardRgb));
        PixelFrame frame = new(default, size, size, light, PixelSamples.Fill([new(0.125f, 0.25f, 0.5f, 0.5f), new(0.5f, 0.5f, 0.5f, 1f), new(0.25f, 0f, 0f, 0f)]));

        PixelFrame signal = frame.Converted(ColorEncoding.Srgb).ThrowIfFail();

        Assert.Equal(light with { Stated = ColorEncoding.Srgb }, signal.Content);
        Expect.Close([new(0.26855f, 0.36768f, 0.5f, 0.5f), new(0.73536f, 0.73536f, 0.73536f, 1f), new(0.5371f, 0f, 0f, 0f)],
            MemoryMarshal.Cast<float, Vector4>(signal.Block), 1e-4f);
    }

    [Fact]
    public void ABottomUpRasterSkipsPaddingWithoutChangingChannelOrderOrClampingLight() {
        PixelExtent size = PixelExtent.Validated(1, 2).ThrowIfFail();
        Read<Bgra32>([64, 128, 255, 192], new Vector4(1f, 128f / 255f, 64f / 255f, 192f / 255f));
        Read<RgbaVector>(MemoryMarshal.AsBytes([-0.5f, 0.25f, 2f, 0.5f]), new Vector4(-0.5f, 0.25f, 2f, 0.5f));

        void Read<TPixel>(ReadOnlySpan<byte> pixel, Vector4 first) where TPixel : unmanaged, IPixel<TPixel> {
            byte[] buffer = [.. new byte[pixel.Length], .. Enumerable.Repeat(byte.MaxValue, 7), .. pixel];
            PixelFrame frame = PixelFrame.From<TPixel>(buffer, pixel.Length - buffer.Length, size, new PixelContent.Values());
            Expect.Close([first, Vector4.Zero], MemoryMarshal.Cast<float, Vector4>(frame.Block), 1e-5f);
        }
    }
}
