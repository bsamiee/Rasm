using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Pictures;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class KernelRunTests(Fixtures fixtures) {
    private static readonly PixelExtent s_row = PixelExtent.Validated(3, 1).ThrowIfFail();
    private static readonly PixelKernel s_pairs = new(typeof(KernelRunTests).Assembly, "column_pairs");

    private static KernelRun Sums()
        => Sums(TextureSamples.Pass(
            [new(1f, 2f, 3f, 1f), new(2f, 4f, 6f, 1f), new(3f, 6f, 9f, 1f), new(4f, 1f, 0f, 1f), new(5f, 1f, 0f, 1f), new(6f, 1f, 2f, 1f)], PixelExtent.Validated(3, 2).ThrowIfFail()));

    private static KernelRun Sums(Picture read)
        => new(PixelKernel.Of<column_sums_parameters>(static bind => new() { weights = bind(Picture.Table([new(0.5f), new(2f)]).ThrowIfFail()), gain = 2f, lift = 1f }) with {
            Reads = [read],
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
    public async Task ARenderIsHeldAgainstTheOneBeforeItFromTheirFilesInOneReadingWithAKernelOfTheCaller() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Picture now = await Filed("now", 0.625f);
        Picture before = await Filed("before", 0.375f);
        Picture sky = Picture.Table([Vector4.One, Vector4.One, Vector4.One, Vector4.UnitW, Vector4.UnitW, Vector4.UnitW], 3).ThrowIfFail();
        Measurement.Scope waveform = new(new VideoScope.Waveform(PixelExtent.Validated(3, 4).ThrowIfFail()));
        Measurement.Palette colors = new(2);

        (PictureDifference apart, ClippedPixels clipped, Seq<Seq<ReadOnlyMemory2D<float>>> scopes, Seq<Palette> palettes, ReadOnlyMemory<Vector4> sums) = await TestHost.Renderer.Measured((
                now.Read(new Measurement.Difference(before)), now.Read(new Measurement.Clipping(new LevelRange(0f, 0.875f)) { Within = sky }),
                now.Read(waveform), before.Read(waveform), now.Read(colors), before.Read(colors), Sums(now).Rows(1).Read<Vector4>())
            .Apply(static (apart, clipped, levels, earlier, palette, former, sums) => (apart, clipped, Seq(levels, earlier), Seq(palette, former), sums)).As()).RunAsync(token);

        Expect.Close(new Vector2(2.5f / 3f, 0.75f), apart.Place.Vector, 1e-5);
        Assert.Equal(0.25f, apart.Peak);
        Assert.Equal(3, clipped.Count);
        Assert.Equal(1f / 3f, clipped.Above.W, 1e-5f);
        Assert.All(scopes[0].Map(static float[] (plane) => [.. plane.Span]), static cells => Assert.Equal([0f, 0f, 0f, 1f, 0f, 0f, 1f, 2f, 1f, 0f, 0f, 1f], cells));
        Assert.All(scopes[1].Map(static float[] (plane) => [.. plane.Span]), static cells => Assert.Equal([0f, 0f, 0f, 1f, 0f, 1f, 1f, 2f, 0f, 0f, 0f, 1f], cells));
        Assert.All(palettes, static palette => Assert.Equal(1f, Assert.Single(palette.Colors).Share, 1e-5f));
        Expect.Close([new Vector4(new Vector3(3.875f), 6f), new Vector4(new Vector3(4.125f), 6f), new Vector4(new Vector3(4.375f), 6f)], sums.Span, 1e-5f);

        async Task<Picture> Filed(string name, float last) {
            string path = await fixtures.PathAsync($"{name}.exr");
            await PixelFrame.Row(
                    [.. new[] { 0.375f, 0.625f, 0.875f, 0.625f, 0.625f, last }.Select(static level => new Vector4(new Vector3(level), 1f))],
                    new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.LinearSrgb), 3).ThrowIfFail()
                .Save(path, OutputDepth.Float32).RunAsync(token);
            return await ImageFile.Deferred(path).RunAsync(token);
        }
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
