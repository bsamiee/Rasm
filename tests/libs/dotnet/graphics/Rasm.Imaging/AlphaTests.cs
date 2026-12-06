using System.Numerics;
using CsCheck;
using Rasm.Imaging.Files;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AlphaTests {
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
}
