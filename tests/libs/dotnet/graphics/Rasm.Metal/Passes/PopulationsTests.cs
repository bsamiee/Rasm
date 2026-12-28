using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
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
        Picture dark = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, Vector4.UnitW), extent);
        Fin<PixelFrame> Drawn(float members)
            => EffectSamples.Chain(Flakes.Default with { Clusters = Clustering.At(UnitPoint.Center, ShortSideLength.Create(0.3f), members) })
                .Graph(dark, new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create())
                .Bind(graph => TestHost.Renderer.Rendered(graph.Root, extent)).RunSafe();

        Assert.True(Drawn(400f).IsSucc);
        Assert.Contains($"{nameof(metal_population_parameters.clusters)}.{nameof(metal_scatter_parameters.gain)}", Expect.FailedReason(Drawn(2_000_000f), MetalReason.Invalid).Message, StringComparison.Ordinal);
    }
}
