using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class KernelRunTests {
    private static readonly PixelExtent s_row = PixelExtent.Validated(3, 1).ThrowIfFail();
    private static readonly PixelKernel s_pairs = new(typeof(KernelRunTests).Assembly, "column_pairs");

    private static KernelRun Sums()
        => new(PixelKernel.Of<column_sums_parameters>(static bind => new() { weights = bind(PixelTable.Row([new(0.5f), new(2f)]).ThrowIfFail()), gain = 2f, lift = 1f }) with {
            Reads = [TextureSamples.Pass(
                [new(1f, 2f, 3f, 1f), new(2f, 4f, 6f, 1f), new(3f, 6f, 9f, 1f), new(4f, 1f, 0f, 1f), new(5f, 1f, 0f, 1f), new(6f, 1f, 2f, 1f)], PixelExtent.Validated(3, 2).ThrowIfFail())],
        }, new KernelOutput.Picture(s_row), KernelOutput.Rows.Of<Vector4>(s_row.Width));

    private static KernelRun Raised(KernelRows rows) => new(PixelKernel.Of(new column_gains_parameters { gain = 3f }), new KernelOutput.Updated(rows)) { Grid = KernelGrid.Threads(rows.Count) };

    // --- [OUTPUTS]

    [Fact]
    public void OneRunAnswersAPictureAndRowsWithTheTextureOfItsRecord() {
        KernelRun sums = Sums();

        PixelFrame peaks = TestHost.Renderer.Rendered(sums.Picture()).Run();
        ReadOnlyMemory<Vector4> rows = TestHost.Renderer.Measured(sums.Rows(1).Read<Vector4>()).Run();

        Expect.Close([new Vector4(4f, 2f, 3f, 1f), new Vector4(5f, 4f, 6f, 1f), new Vector4(6f, 6f, 9f, 1f)], [.. peaks.View.Span], 1e-5f);
        Expect.Close([new Vector4(18f, 7f, 4f, 6f), new Vector4(23f, 9f, 7f, 6f), new Vector4(28f, 11f, 18f, 6f)], rows.Span, 1e-5f);
    }

    [Fact]
    public void AVolumeOfOneKernelIsReadByTheNextThroughItsRecord() {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        KernelRun colors = new(PixelKernel.Of(new color_volume_parameters { origin = new(0.5f, 0.25f, 0.125f, 1f) }), new KernelOutput.Volume(extent, Depth: 3));
        Picture slice = PixelKernel.Of<volume_slice_parameters>(bind => new() { volume = bind(colors.Volume()), depth = 2 }).Drawn(extent);

        PixelFrame rendered = TestHost.Renderer.Rendered(slice).Run();

        Expect.Close([new Vector4(0.5f, 0.25f, 2.125f, 1f), new Vector4(1.5f, 0.25f, 2.125f, 1f), new Vector4(0.5f, 1.25f, 2.125f, 1f), new Vector4(1.5f, 1.25f, 2.125f, 1f)],
            [.. rendered.View.Span], 1e-5f);
    }

    // --- [CHANGES]

    [Fact]
    public void RowsChangedInPlaceKeepTheirEarlierValuesForWhoReadsThose() {
        KernelRows before = Sums().Rows(1);

        PixelFrame rendered = TestHost.Renderer.Rendered(s_pairs.Drawn(s_row, before, Raised(before).Rows())).Run();

        Expect.Close([new Vector4(18f, 7f, 54f, 21f), new Vector4(23f, 9f, 69f, 27f), new Vector4(28f, 11f, 84f, 33f)], [.. rendered.View.Span], 1e-4f);
    }

    [Fact(Timeout = 15000)]
    public async Task ARunThatDrawsNoPictureChangesOnlyTheStatedRowsOfItsCallersBuffer() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using BufferLease held = TestHost.Renderer.Textures.Leased<Vector4>([new(1f, 2f, 3f, 4f), new(5f, 6f, 7f, 8f), new(-1f, 0f, 0.5f, 9f)]).ThrowIfFail();

        using Submission submission = await TestHost.Renderer.Submit(Raised(new KernelRows.Held(held, count: 2, stride: 16, offset: 16L))).RunAsync(token);
        _ = await submission.Completed.RunAsync(token);

        ReadOnlyMemory<Vector4> rows = await TestHost.Renderer.Measured(new KernelRows.Held(held, count: 3, stride: 16).Read<Vector4>()).RunAsync(token);
        Expect.Close([new Vector4(1f, 2f, 3f, 4f), new Vector4(15f, 18f, 21f, 24f), new Vector4(-3f, 0f, 1.5f, 27f)], rows.Span, 1e-5f);
    }

    // --- [COLORS]

    [Fact]
    public void AColorStepOfAnotherLibraryRunsInTheProgramOfItsNeighbors() {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([new(0.25f, 0.5f, 0.75f, 1f)], extent);
        Picture graded = new Picture.Point(
            new Picture.Point(source, new ColorTransform.Affine(Matrix4x4.CreateScale(2f, 1f, 1f))).Drawn(PixelKernel.Of(new color_rotation_parameters { gain = 0.5f })),
            new ColorTransform.Exponent(ExponentStyle.Basic, new(2f)));

        PixelFrame rendered = TestHost.Renderer.Rendered(graded).Run();
        Seq<Node> passes = PictureGraph.Lowered(graded, [], MetalRenderer.Contents, static _ => true, TestHost.Renderer.Support).ThrowIfFail()
            .Compiled([], static _ => None).Filter(static node => node.Work is not Work.Data);

        Expect.Close([new Vector4(0.0625f, 0.140625f, 0.0625f, 1f)], [.. rendered.View.Span], 1e-5f);
        _ = Assert.IsType<Work.FusedChain>(Assert.Single(passes).Work);
    }

    // --- [REFUSALS]

    [Fact]
    public void AKernelGivenFewerBuffersThanItReadsIsRefusedByName() {
        Fault<MetalReason> refusal = Expect.FailedReason(TestHost.Renderer.Rendered(s_pairs.Drawn(s_row, Sums().Rows(1))).RunSafe(), MetalReason.Mismatch);

        Assert.Contains(s_pairs.Entry, refusal.Message, StringComparison.Ordinal);
    }
}
