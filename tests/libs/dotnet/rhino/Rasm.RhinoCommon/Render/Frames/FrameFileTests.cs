using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rhino.Display;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Frames;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FrameFileTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ReopeningSeparateColorPlanesPreservesTransparencyOnlyWhenAlphaWasRequested() {
        string path = await fixtures.PathAsync("colored.rimage");
        Size size = new(3, 2);
        Vector4[] colors = PixelSamples.Create(size.Width, size.Height,
            static at => new((at.X + 1) / 4f, at.Y / 2f, 0.875f, at.Index / 8f));
        await RhinoHost.RunAsync(IO.lift(() => {
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(size));
            window.SetRGBAChannelColors(size, [.. colors.Select(static pixel => new Color4f(pixel.X, pixel.Y, pixel.Z, pixel.W))]);
            window.SaveRenderImageAs(path, saveAlpha: true);
        }).OnMainThread);
        using FrameFile file = await RhinoHost.RunAsync(FrameFile.Open(FilePath.From(path).ThrowIfFail()));
        Memory2D<float> rgba = await RhinoHost.RunAsync(file.Read(RenderWindow.StandardChannels.RGBA).OnMainThread);
        Memory2D<float> rgb = await RhinoHost.RunAsync(file.Read(RenderWindow.StandardChannels.RGB).OnMainThread);
        Assert.Equal((size.Width * 4, size.Height), (rgba.Width, rgba.Height));
        Assert.Equal((rgba.Width, rgba.Height), (rgb.Width, rgb.Height));
        Assert.All(colors, (pixel, index) => {
            int row = index / size.Width;
            int column = index % size.Width;
            Assert.Equal(pixel, MemoryMarshal.Cast<float, Vector4>(rgba.Span.GetRowSpan(row))[column]);
            Assert.Equal(pixel with { W = 1f }, MemoryMarshal.Cast<float, Vector4>(rgb.Span.GetRowSpan(row))[column]);
        });
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ReadingANarrowRegionReturnsOnlyItsRowsAndColumnsInPixelOrder() {
        string path = await fixtures.PathAsync("region.rimage");
        Size size = new(5, 4);
        Rectangle region = new(1, 1, 3, 2);
        Vector4[] colors = PixelSamples.Create(size.Width, size.Height,
            static at => new(at.X / 8f, at.Y / 8f, at.Index / 32f, 1f));
        await RhinoHost.RunAsync(IO.lift(() => {
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(size));
            window.SetRGBAChannelColors(size, [.. colors.Select(static pixel => new Color4f(pixel.X, pixel.Y, pixel.Z, pixel.W))]);
            window.SaveRenderImageAs(path, saveAlpha: true);
        }).OnMainThread);
        using FrameFile file = await RhinoHost.RunAsync(FrameFile.Open(FilePath.From(path).ThrowIfFail()));
        Memory2D<float> read = await RhinoHost.RunAsync(file.Read(RenderWindow.StandardChannels.RGBA, region).OnMainThread);

        Assert.Equal((region.Width * 4, region.Height), (read.Width, read.Height));
        Assert.All(Enumerable.Range(0, region.Height), row => Assert.Equal(
            colors.AsSpan((region.Y + row) * size.Width + region.X, region.Width).ToArray(),
            MemoryMarshal.Cast<float, Vector4>(read.Span.GetRowSpan(row)).ToArray()));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task LineChannelsReadBackWithTheirOwnTransparency() {
        string path = await fixtures.PathAsync("lines.rimage");
        Size size = new(5, 4);
        Rectangle region = new(2, 1, 3, 2);
        Vector4[] lines = PixelSamples.Create(size.Width, size.Height, static at => new(at.X / 8f, at.Y / 8f, at.Index / 32f, at.Index % 3 / 2f));
        await RhinoHost.RunAsync(IO.lift(() => {
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(size));
            Assert.True(window.AddChannel(RenderWindow.StandardChannels.WireframeCurvesRGBA));
            using (RenderWindow.Channel channel = Assert.IsType<RenderWindow.Channel>(window.OpenChannel(RenderWindow.StandardChannels.WireframeCurvesRGBA)))
                _ = RenderChannel.Written(channel, new Rectangle(System.Drawing.Point.Empty, size), MemoryMarshal.Cast<Vector4, float>(lines).ToArray().AsMemory().AsMemory2D(size.Height, 4 * size.Width)).ThrowIfFail();
            window.SaveRenderImageAs(path, saveAlpha: true);
        }).OnMainThread);
        using FrameFile file = await RhinoHost.RunAsync(FrameFile.Open(FilePath.From(path).ThrowIfFail()));
        Memory2D<float> read = await RhinoHost.RunAsync(file.Read(RenderWindow.StandardChannels.WireframeCurvesRGBA, region).OnMainThread);

        Assert.Contains(RenderWindow.StandardChannels.WireframeCurvesRGBA, file.Available);
        Assert.Equal((region.Width * 4, region.Height), (read.Width, read.Height));
        Assert.All(Enumerable.Range(0, region.Height), row => Assert.Equal(
            lines.AsSpan((region.Y + row) * size.Width + region.X, region.Width).ToArray(),
            MemoryMarshal.Cast<float, Vector4>(read.Span.GetRowSpan(row)).ToArray()));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ReadingARegionOutsideTheFrameIsRefusedBeforeAnyPlaneIsRead() {
        string path = await fixtures.PathAsync("outside.rimage");
        Size size = new(4, 2);
        await RhinoHost.RunAsync(IO.lift(() => {
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(size));
            window.SaveRenderImageAs(path, saveAlpha: true);
        }).OnMainThread);
        using FrameFile file = await RhinoHost.RunAsync(FrameFile.Open(FilePath.From(path).ThrowIfFail()));

        await Expect.FailReasonAsync(file.Read(RenderWindow.StandardChannels.RGBA, new Rectangle(2, 0, size.Width, size.Height)).OnMainThread,
            RhinoReason.OutOfRange);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ReadingAPlaneAfterItsFileWasTruncatedRefusesThePartialFrame() {
        string path = await fixtures.PathAsync("interrupted.rimage");
        await RhinoHost.RunAsync(IO.lift(() => {
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(new Size(8, 4)));
            Assert.True(window.AddChannel(RenderWindow.StandardChannels.DistanceFromCamera));
            window.SaveRenderImageAs(path, saveAlpha: false);
        }).OnMainThread);
        using FrameFile opened = await RhinoHost.RunAsync(FrameFile.Open(FilePath.From(path).ThrowIfFail()));
        await File.WriteAllBytesAsync(path, [], TestContext.Current.CancellationToken);

        await Expect.FailReasonAsync(opened.Read(RenderWindow.StandardChannels.DistanceFromCamera).OnMainThread, RhinoReason.Unreadable);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task SavedDepthKeepsPixelOrderAndWidensToOpaqueGrayscale() {
        string path = await fixtures.PathAsync("depth.rimage");
        Size size = new(3, 2);
        const RenderWindow.StandardChannels Channel = RenderWindow.StandardChannels.DistanceFromCamera;
        float[] depth = [1.25f, 19f, 2f, 8f, 5.5f, 13f];

        (Size extent, Seq<RenderWindow.StandardChannels> available, float[] rgba) = await RhinoHost.RunAsync(
            from saved in IO.lift(() => {
                using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(size));
                Assert.True(window.AddChannel(Channel));
                using (RenderWindow.Channel plane = Assert.IsType<RenderWindow.Channel>(window.OpenChannel(Channel), exactMatch: false))
                    toSeq(depth.Index()).Iter(pixel => plane.SetValue(pixel.Index % size.Width, pixel.Index / size.Width, pixel.Item));
                window.SaveRenderImageAs(path, saveAlpha: false);
            }).OnMainThread
            from image in use(IO.lift(FilePath.From(path)).Bind(FrameFile.Open))
            from pixels in image.Read(Channel).OnMainThread
            select (image.Size, image.Available, Enumerable.Range(0, pixels.Height).SelectMany(row => pixels.Span.GetRowSpan(row).ToArray()).ToArray()));

        Assert.Equal(size, extent);
        Assert.Contains(Channel, available);
        Assert.Equal(depth.SelectMany(static value => (float[])[value, value, value, 1f]), rgba);
    }
}
