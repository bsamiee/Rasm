using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Storage.Files;
using Rhino.Display;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Frames;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
public sealed class FrameFileTests(Fixtures fixtures) {
    private const RenderWindow.StandardChannels Depth = RenderWindow.StandardChannels.DistanceFromCamera;
    private const RenderWindow.StandardChannels Lines = RenderWindow.StandardChannels.WireframeCurvesRGBA;

    private static readonly Size s_size = new(5, 4);
    private static readonly Rectangle s_region = new(1, 1, 3, 2);

    [Fact]
    public async Task ColorsReadBackByRegionAndKeepTheirTransparencyOnlyWhereItIsAsked() {
        Vector4[] colors = PixelSamples.Create(s_size.Width, s_size.Height, static at => new((at.X + 1) / 8f, at.Y / 8f, 0.875f, at.Index / 32f));
        using FrameFile file = await SavedAsync(await fixtures.FileAsync("colored.rimage"), window => IO.lift(() =>
            window.SetRGBAChannelColors(s_size, [.. colors.Select(static pixel => new Color4f(pixel.X, pixel.Y, pixel.Z, pixel.W))])));

        Assert.Equal(Samples(colors, s_region).ToArray(), (await RhinoHost.RunAsync(file.Read(RenderWindow.StandardChannels.RGBA, s_region).OnMainThread)).ToArray());
        Assert.Equal(Samples([.. colors.Select(static pixel => pixel with { W = 1f })], new Rectangle(default, s_size)).ToArray(),
            (await RhinoHost.RunAsync(file.Read(RenderWindow.StandardChannels.RGB).OnMainThread)).ToArray());
    }

    [Fact]
    public async Task DepthWidensToAnOpaqueGrayAndLinesKeepATransparencyOfTheirOwn() {
        float[] depth = [.. Enumerable.Range(0, s_size.Width * s_size.Height).Select(static index => 1f + index * index / 8f)];
        Vector4[] lines = PixelSamples.Create(s_size.Width, s_size.Height, static at => new(at.X / 8f, at.Y / 8f, at.Index / 32f, at.Index % 3 / 2f));
        using FrameFile file = await SavedAsync(await fixtures.FileAsync("planes.rimage"), window =>
            RenderFrame.Of(window).Add(new RenderChannel.Standard(Depth), new RenderChannel.Standard(Lines)) >> IO.lift(() => {
                using RenderWindow.Channel distances = Assert.IsType<RenderWindow.Channel>(window.OpenChannel(Depth), exactMatch: false);
                using RenderWindow.Channel strokes = Assert.IsType<RenderWindow.Channel>(window.OpenChannel(Lines), exactMatch: false);
                _ = toSeq(depth.Index()).Iter(pixel => distances.SetValue(pixel.Index % s_size.Width, pixel.Index / s_size.Width, pixel.Item));
                _ = RenderChannel.Written(strokes, new Rectangle(default, s_size), Samples(lines, new Rectangle(default, s_size))).ThrowIfFail();
            }));

        Assert.Equal(s_size, file.Size);
        Assert.All(Seq(Depth, Lines), channel => Assert.Contains(channel, file.Available));
        Assert.Equal(Samples([.. depth.Select(static value => new Vector4(value, value, value, 1f))], new Rectangle(default, s_size)).ToArray(),
            (await RhinoHost.RunAsync(file.Read(Depth).OnMainThread)).ToArray());
        Assert.Equal(Samples([.. lines.Select(static line => Vector4.Round(line * byte.MaxValue) / byte.MaxValue)], s_region).ToArray(),
            (await RhinoHost.RunAsync(file.Read(Lines, s_region).OnMainThread)).ToArray());
    }

    [Fact]
    public async Task ARegionOutsideTheFrameAndAFileCutShortAreRefused() {
        FilePath path = await fixtures.FileAsync("interrupted.rimage");
        using FrameFile file = await SavedAsync(path, static window => RenderFrame.Of(window).Add(new RenderChannel.Standard(Depth)));

        _ = await Expect.FailReasonAsync(file.Read(Depth, new Rectangle(new System.Drawing.Point(1, 0), s_size)).OnMainThread, RhinoReason.OutOfRange);
        await File.WriteAllBytesAsync(path, [], TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(file.Read(Depth).OnMainThread, RhinoReason.Unreadable);
    }

    private static Task<FrameFile> SavedAsync(FilePath path, Func<RenderWindow, IO<Unit>> draw)
        => RhinoHost.RunAsync((
            from window in use(() => Assert.IsType<RenderWindow>(RenderWindow.Create(s_size)))
            from drawn in draw(window)
            from saved in IO.lift(() => window.SaveRenderImageAs(path, saveAlpha: true))
            select unit).Bracket().OnMainThread >> FrameFile.Open(path));

    private static Memory2D<float> Samples(Vector4[] pixels, Rectangle region)
        => pixels.AsMemory().Cast<Vector4, float>().AsMemory2D(s_size.Height, 4 * s_size.Width).Slice(region.Y, 4 * region.X, region.Height, 4 * region.Width);
}
