using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Pipelines;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PopulationsTests {
    [Fact]
    public void ADenseClusterIsRefusedByItsMembers() {
        PixelExtent extent = PixelExtent.Validated(640, 360).ThrowIfFail();
        Picture dark = extent.Solid(Vector4.UnitW);
        Fin<PixelFrame> Drawn(float members)
            => TestHost.Rendered(dark, EffectSamples.Context with { Extent = extent },
                EffectSamples.Chain(Flakes.Default with { Clusters = Clustering.At(UnitPoint.Center, ShortSideLength.Create(0.3f), members) })).RunSafe();

        Assert.True(Drawn(400f).IsSucc);
        Assert.Contains($"{nameof(effect_population_scatter.clusters)}.{nameof(shading_scatter_settings.gain)}", Expect.FailedReason(Drawn(2_000_000f), MetalReason.Invalid).Message, StringComparison.Ordinal);
    }
}
