using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialPatternTests(TestHost host) {
    [Fact]
    public async Task RectangularWeaveKeepsAuthoredCrossingsAcrossPackedWordsAndRepeatedPeriods() {
        bool[] weave = [
            false, true, false, true, false,
            true, false, false, false, true,
            false, true, false, true, false,
            true, true, false, false, false,
            false, false, false, true, true,
            false, true, false, false, true,
            true, false, true, false, false,
        ];
        const int TexelsPerCell = 8;
        PixelExtent extent = PixelExtent.Validated(8 * TexelsPerCell, 14 * TexelsPerCell).ThrowIfFail();
        Vector4 warp = new(0.75f, 0.125f, 0.25f, 1f);
        Vector4 weft = new(0.125f, 0.5f, 0.75f, 1f);
        MaterialPattern pattern = MaterialPattern.Fabric(new shader_fabric {
            finish = new() { scale = 1f / TexelsPerCell, opacity = 1f, roughness = 0.25f },
            warp = warp.AsVector128(),
            weft = weft.AsVector128(),
            threads = Vector64<float>.One,
            thread_height = 0.125f,
        }, weave.AsSpan().AsSpan2D(7, 5)).ThrowIfFail();
        CancellationToken token = TestContext.Current.CancellationToken;
        PassEncoder encoder = await PassEncoder.For(host.Device).RunAsync(token);
        MaterialPlanes<PixelFrame> maps = await pattern.ReadBack(encoder, extent).RunAsync(token);

        Assert.Equal(0f, Crossing(1, 6));
        Assert.Equal(1f, Crossing(2, 6));
        Assert.Equal(1f, Crossing(7, 6));
        Assert.Equal(1f, Crossing(2, 13));
        Expect.Close(warp, Texel(maps.BaseColor, 2, 6), 1e-5);
        Expect.Close(weft, Texel(maps.BaseColor, 1, 6), 1e-5);

        float Crossing(int x, int y) => Texel(maps.Features, x, y).X;
        Vector4 Texel(PixelFrame plane, int x, int y)
            => MemoryMarshal.Cast<float, Vector4>(plane.Block)[(y * TexelsPerCell + TexelsPerCell / 2) * extent.Width + x * TexelsPerCell + TexelsPerCell / 2];
    }

    [Fact]
    public async Task SourceDrivenFilmUsesStraightLightAndKeepsOpacitySeparateFromSurfaceCoverage() {
        PixelFrame source = PixelFrame.Row([new Vector4(0.125f, 0.125f, 0.125f, 0.25f)],
            new PixelContent.Colors(AlphaConvention.Associated, ColorMetadata.LinearSrgb.Encoding)).ThrowIfFail();
        MaterialPattern pattern = MaterialPattern.ThinFilm(new shader_thin_film {
            finish = new() {
                scale = 1f,
                opacity = 0.5f,
                roughness = 0.25f,
                film = new() { thickness = 0.25f, refractive_index = 1.5f, substrate_index = 1.125f, strength = 0.75f },
            },
            variation = 0.25f,
            sourced = 1,
        }).ThrowIfFail();
        CancellationToken token = TestContext.Current.CancellationToken;
        PassEncoder encoder = await PassEncoder.For(host.Device).RunAsync(token);
        MaterialPlanes<PixelFrame> maps = await pattern.ReadBack(encoder, source).RunAsync(token);

        Assert.Equal(AlphaConvention.Straight, Assert.IsType<PixelContent.Colors>(maps.BaseColor.Content).Alpha);
        Expect.Close([0.5f, 0.5f, 0.5f, 0.125f], maps.BaseColor.Block, 1e-5f);
        Expect.Close([0f, 0.25f, 0f, 1f], maps.Properties.Block, 1e-5f);
        Expect.Close([0.375f, 1.5f, 1.125f, 0.75f], maps.Features.Block, 1e-5f);
    }
}
