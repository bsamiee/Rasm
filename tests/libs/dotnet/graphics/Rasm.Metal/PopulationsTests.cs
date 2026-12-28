using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Metal.Passes;
using Rasm.Skia.Editing.Values;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PopulationsTests {
    [Fact]
    public void ADenseClusterIsRefusedByItsMembers() {
        PixelExtent extent = PixelExtent.Validated(640, 360).ThrowIfFail();
        Picture dark = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb);
        Fin<long> Visits(float members)
            => from points in context.Populated<Flakes>(dark, Flakes.Default.Elements, Clustering.At(UnitPoint.Center, ShortSideLength.Create(0.3f), members), NodaTime.Duration.Zero)
               from colors in context.Ramp(Flakes.Default.Colors)
               from visits in Populations.Visits(new ProceduralField.PopulationLayer(points, Matrix3x2.CreateScale(1f / extent.ShortSide), Matrix3x2.Identity, colors, context.Encoding))
               select visits;

        Assert.True(Visits(200f).ThrowIfFail() < Visits(400f).ThrowIfFail());
        Assert.Contains(nameof(Clustering.Members), Visits(2_000_000f).FailSpan()[0].Message, StringComparison.Ordinal);
    }
}
