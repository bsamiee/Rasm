using System.Numerics;
using CsCheck;
using Rasm.Imaging.Files;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AlphaTests {

    // --- [PROPERTIES]

    [Fact]
    public void UnassociatedColorRestoresStraightSamplesWithoutChangingOpacity() =>
        Gen.Int[-8, -1].Select(Gen.Int[1, 255], Gen.Int[-255, -1], Gen.Int[256, 511]).Sample(static sample => {
            (int exponent, int red, int green, int blue) = sample;
            float alpha = float.ScaleB(1f, exponent);
            Vector4[] pixels = [
                new(float.ScaleB(red, exponent), float.ScaleB(green, exponent), float.ScaleB(blue, exponent), alpha),
                new(17f, -9f, 3f, 0f),
                new(-1f, 4f, 0.125f, 1f),
            ];

            ImageFile.Unassociated(pixels);

            Assert.Equal([new(red, green, blue, alpha), new(17f, -9f, 3f, 0f), new(-1f, 4f, 0.125f, 1f)], pixels);
        });

    [Fact]
    public void UnassociatedDividesNonDyadicFractionalAlphaWithinSinglePrecisionTolerance() =>
        Gen.Float[0.01f, 0.99f].Select(Gen.Float[-100f, 100f], Gen.Float[-100f, 100f], Gen.Float[-100f, 100f]).Sample(static sample => {
            (float alpha, float red, float green, float blue) = sample;
            Vector4[] pixels = [new(red * alpha, green * alpha, blue * alpha, alpha)];

            ImageFile.Unassociated(pixels);

            float tolerance = 1e-4f * float.Max(1f, float.Max(float.Abs(red), float.Max(float.Abs(green), float.Abs(blue))));
            Assert.Equal(red, pixels[0].X, tolerance);
            Assert.Equal(green, pixels[0].Y, tolerance);
            Assert.Equal(blue, pixels[0].Z, tolerance);
            Assert.Equal(alpha, pixels[0].W);
        });

    // --- [BOUNDARIES]

    [Theory]
    [InlineData(0x00000000)]
    [InlineData(unchecked((int)0x80000000))]
    [InlineData(0x3F800000)]
    [InlineData(unchecked((int)0xBE800000))]
    [InlineData(0x3FC00000)]
    [InlineData(0x7FC00000)]
    [InlineData(0x7F800000)]
    [InlineData(unchecked((int)0xFF800000))]
    public void UnassociatedLeavesZeroOpaqueOutOfRangeAndNonFiniteAlphaPixelsUnchanged(int alphaBits) {
        Vector4 original = new(3.5f, -2.25f, 0.75f, BitConverter.Int32BitsToSingle(alphaBits));
        Vector4[] pixels = [original];

        ImageFile.Unassociated(pixels);

        Assert.Equal(BitConverter.SingleToInt32Bits(original.X), BitConverter.SingleToInt32Bits(pixels[0].X));
        Assert.Equal(BitConverter.SingleToInt32Bits(original.Y), BitConverter.SingleToInt32Bits(pixels[0].Y));
        Assert.Equal(BitConverter.SingleToInt32Bits(original.Z), BitConverter.SingleToInt32Bits(pixels[0].Z));
        Assert.Equal(BitConverter.SingleToInt32Bits(original.W), BitConverter.SingleToInt32Bits(pixels[0].W));
    }

    [Fact]
    public void UnassociatedHandlesEmptySubnormalAndLongPrimeSpans() {
        Vector4[] empty = [];
        ImageFile.Unassociated(empty);
        Assert.Empty(empty);

        Vector4[] subnormal = [new(1f, -2f, 0f, float.Epsilon)];
        ImageFile.Unassociated(subnormal);
        Assert.True(float.IsPositiveInfinity(subnormal[0].X));
        Assert.True(float.IsNegativeInfinity(subnormal[0].Y));
        Assert.Equal(0f, subnormal[0].Z);
        Assert.Equal(float.Epsilon, subnormal[0].W);

        Vector4[] longSpan = [.. Enumerable.Range(0, 67).Select(static index => new Vector4(index * 0.25f, -index * 0.125f, 0.5f, 0.25f))];
        ImageFile.Unassociated(longSpan);
        Assert.All(Enumerable.Range(0, 67), index => Assert.Equal(new Vector4(index, -index * 0.5f, 2f, 0.25f), longSpan[index]));
    }
}
