using System.Buffers.Binary;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QuantizationAndDitherTests {

    // --- [DEPTHS_AND_PACKING]

    [Fact]
    public void QuantizerAndOutputDepthEncodeExactCodesBitPackingAndBigEndianByteOrder() {
        _ = Expect.FailedReason(Quantizer.Validated(1), ImagingReason.Range);
        _ = Expect.FailedReason(Quantizer.Validated(0), ImagingReason.Range);
        Quantizer eightBit = Quantizer.Validated(256).ThrowIfFail();
        Assert.Equal(255f, eightBit.MaxCode);

        float[] samples = [-0.5f, 0f, 0.5f, 1f, 1.5f];
        byte[] u8 = new byte[5];
        OutputDepth.UInt8.Encode(samples, u8);
        Assert.Equal([0, 0, 128, 255, 255], u8);

        byte[] u16 = new byte[10];
        OutputDepth.UInt16.Encode(samples, u16);
        Assert.Equal((ushort)32768, BinaryPrimitives.ReadUInt16LittleEndian(u16.AsSpan(4)));
        OutputDepth.UInt16.ToBigEndian(u16);
        Assert.Equal((ushort)32768, BinaryPrimitives.ReadUInt16BigEndian(u16.AsSpan(4)));

        byte[] f32 = new byte[8];
        OutputDepth.Float32.Encode([0.25f, -1.5f], f32);
        OutputDepth.Float32.ToBigEndian(f32);
        Assert.Equal(0.25f, BinaryPrimitives.ReadSingleBigEndian(f32));
        Assert.Equal(-1.5f, BinaryPrimitives.ReadSingleBigEndian(f32.AsSpan(4)));

        byte[] f16 = new byte[4];
        OutputDepth.Float16.Encode([0.5f, 2f], f16);
        Assert.Equal((Half)0.5f, BitConverter.ToHalf(f16, 0));
        Assert.Equal((Half)2f, BitConverter.ToHalf(f16, 2));

        VerifyBitPacking(OutputDepth.UInt10, [0f, 1f, 0.5f, 0.25f], [0u, 1023u, 512u, 256u]);
        VerifyBitPacking(OutputDepth.UInt12, [1f, 0.5f, 0f], [4095u, 2048u, 0u]);
        VerifyBitPacking(OutputDepth.UInt14, [0.25f, 0.75f, 1f], [4096u, 12287u, 16383u]);
    }

    // --- [DITHER_AND_SCHEMES]

    [Fact]
    public void AllDitherPresetsBlueNoiseTextureAndQuantizationSchemesAreValid() {
        Assert.NotEmpty(Dither.Items);
        Assert.All(Dither.Items, static preset => {
            _ = preset.Pattern.Match(
                Left: static threshold => threshold.Switch(
                    rounding: static _ => unit,
                    ordered: CheckOrdered,
                    whiteNoise: static _ => unit,
                    blueNoise: static _ => unit),
                Right: static diffusion => {
                    Assert.True(diffusion.Weights.Width > 0 && diffusion.Weights.Height > 0);
                    Assert.InRange(diffusion.Offset, 0, diffusion.Weights.Width - 1);
                    float sum = diffusion.Weights.Span.ToArray().Cast<float>().Sum();
                    Assert.InRange(sum, 0.5f, 1.01f);
                    return unit;
                });
        });

        PixelPass.Data blueNoise = Assert.IsType<PixelPass.Data>(ThresholdMap.BlueNoise.Texture);
        PixelFrame texture = Assert.IsType<ImageSource.Frame>(blueNoise.Source).Data;
        Assert.Equal(256, texture.Size.Width);
        Assert.Equal(256, texture.Size.Height);

        Assert.Equal(256, new PaletteSource.Reduced(None).Count);
        Assert.Equal(256, new PaletteSource.Reduced(Some(999)).Count);
        Assert.Equal(1, new PaletteSource.Reduced(Some(0)).Count);

        Quantizer q = Quantizer.Validated(8).ThrowIfFail();
        Assert.Equal(2f, QuantizationScheme.Posterized.Validated(q, 1f, 0.5f, 2f).ThrowIfFail().Cell);
        _ = Expect.FailedReason(QuantizationScheme.Posterized.Validated(q, 1f, 0.5f, 0f), ImagingReason.Range);
        _ = Expect.FailedReason(QuantizationScheme.Posterized.Validated(q, 1f, 0.5f, float.NaN), ImagingReason.Range);
    }

    // --- [FIXTURES]

    private static Unit CheckOrdered(ThresholdMap.Ordered ordered) {
        Assert.True(ordered.Thresholds.Width >= 2 && ordered.Thresholds.Height >= 2);
        float[] values = [.. ordered.Thresholds.Span.ToArray().Cast<float>()];
        Assert.All(values, static value => Assert.InRange(value, -0.5f, 0.5f));
        Assert.Equal(0f, values.Sum() / values.Length, 1e-5f);
        return unit;
    }

    private static void VerifyBitPacking(OutputDepth depth, float[] samples, uint[] expectedCodes) {
        int bits = depth.Bits;
        byte[] packed = new byte[((samples.Length * bits) + 7) / 8];
        depth.Encode(samples, packed);

        Assert.All(Enumerable.Range(0, samples.Length), sampleIndex => {
            uint actual = Enumerable.Range(0, bits).Aggregate(0u, (acc, bit) => {
                int cursor = (sampleIndex * bits) + bit;
                return (acc << 1) | (uint)((packed[cursor >> 3] >> (7 - (cursor & 7))) & 1);
            });
            Assert.Equal(expectedCodes[sampleIndex], actual);
        });
    }
}
