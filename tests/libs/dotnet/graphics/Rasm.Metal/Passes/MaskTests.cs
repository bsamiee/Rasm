using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaskTests {
    private static float[] Selected(Picture canvas, params Seq<Mask> masks)
        => [.. TestHost.Renderer.Rendered(new Picture.Masked(canvas, masks)).Run().View.Span.ToArray().Select(static pixel => pixel.X)];

    private static Picture Gray(params ReadOnlySpan<float> levels)
        => TextureSamples.Pass([.. levels.ToArray().Select(static level => new Vector4(new Vector3(level), 1f))], PixelExtent.Validated(levels.Length, 1).ThrowIfFail());

    [Fact]
    public void ALongListOfMasksJoinsInTheOrderItIsStated() {
        MaskOperation[] operations = [MaskOperation.Add, MaskOperation.Multiply, MaskOperation.Subtract, MaskOperation.Add, MaskOperation.Subtract];
        (MaskOperation Operation, float First, float Second, bool Inverted)[] rows = [.. Enumerable.Range(0, 24)
            .Select(index => (operations[index % operations.Length], (index * 7 % 11) / 16f, (index * 5 % 13) / 16f, index % 4 is 3))];
        float Joined(Func<(MaskOperation Operation, float First, float Second, bool Inverted), float> level)
            => rows.Aggregate(0f, (held, row) => (row.Inverted ? 1f - level(row) : level(row)) switch {
                var own when row.Operation == MaskOperation.Add => float.Max(held, own),
                var own when row.Operation == MaskOperation.Subtract => float.Max(held - own, 0f),
                var own => held * own,
            });

        float[] selected = Selected(Gray(0f, 0f), toSeq(rows).Map(static row => new Mask(row.Operation, MaskKey.Value, Some(Gray(row.First, row.Second)), row.Inverted)));

        Expect.Close([Joined(static row => row.First), Joined(static row => row.Second)], selected, 1e-3f);
    }

    [Fact]
    public void AMaskWithoutAPictureMeasuresWhatLiesBeneathItsLayer() {
        Picture beneath = Gray(0.2f, 0.8f);
        Mask lit = new(MaskOperation.Multiply, MaskKey.Luminance(Gamut.StandardRgb, new LevelRange(0.5f, float.PositiveInfinity)), None, Inverted: false);
        Picture blackened = BlendingMode.Normal.Composite(beneath, Gray(0f, 0f), 1f, [lit]);

        PixelFrame drawn = TestHost.Renderer.Rendered(BlendingMode.Normal.Composite(blackened, Gray(1f, 1f), 1f, [lit with { Inverted = true }])).Run();

        Expect.Close([Vector4.One, Vector4.One], [.. drawn.View.Span], 1e-5f);
    }

    [Fact]
    public void ClippingFindsAChannelBelowTheLowLevelOrAtTheHighOne() {
        Picture canvas = TextureSamples.Pass([new(0.5f, 0.01f, 0.5f, 1f), new(0.5f, 0.5f, 0.5f, 1f), new(0.25f, 0.95f, 0.5f, 1f), new(0.25f, 0.9375f, 0.5f, 1f)], PixelExtent.Validated(4, 1).ThrowIfFail());

        Expect.Close([1f, 0f, 1f, 1f], Selected(canvas, new Mask(MaskOperation.Multiply, MaskKey.Clipping(new LevelRange(0.02f, 0.9375f)), None, Inverted: false)), 1e-3f);
    }
}
