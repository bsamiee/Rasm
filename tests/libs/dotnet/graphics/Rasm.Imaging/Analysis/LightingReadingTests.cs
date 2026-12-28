using System.Numerics;
using CsCheck;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LightingReadingTests {
    [Fact]
    public void SplittingALightIntoExposuresPreservesItsTotalShareAndRank()
        => Gen.Int[-6, 6].Select(Gen.Int[1, 7]).Sample(static sample => {
            (int stops, int eighths) = sample;
            Vector3 warm = new(0.8f, 0.2f, 0.1f);
            Vector3 cool = new(0.1f, 0.2f, 0.9f);
            float split = 0.75f * eighths / 8f;
            Seq<PaletteEntry> merged = PaletteEntry.Merge([
                new(warm, Vector2.Zero, split),
                new(cool, Vector2.One, 0.25f),
                new(warm * float.Exp2(stops), Vector2.UnitX, 0.75f - split),
            ], Gamut.StandardRgb);

            Assert.Collection(merged,
                static first => {
                    Assert.Equal(0.75f, first.Share, 1e-6f);
                    Assert.True(first.Color.X > first.Color.Z);
                },
                static second => Assert.Equal(0.25f, second.Share, 1e-6f));
        });
}
