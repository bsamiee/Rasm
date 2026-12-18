using System.Drawing;
using System.Runtime.InteropServices;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Frames;

public sealed class FrameFileTests(Fixtures fixtures) {
    [Fact]
    public async Task ReopeningSeparateColorPlanesPreservesTransparencyOnlyWhenAlphaWasRequested() {
        string path = await fixtures.PathAsync("colored.rimage");
        Size size = new(3, 2);
        System.Numerics.Vector4[] colors = PixelSamples.Create(size.Width, size.Height,
            static at => new((at.X + 1) / 4f, at.Y / 2f, 0.875f, at.Index / 8f));
        await RhinoHost.RunAsync(IO.lift(() => {
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(size));
            float[] samples = GC.AllocateArray<float>(4 * colors.Length, pinned: true);
            MemoryMarshal.Cast<System.Numerics.Vector4, float>(colors).CopyTo(samples);
            using (RenderWindow.Channel plane = Assert.IsType<RenderWindow.Channel>(window.OpenChannel(RenderWindow.StandardChannels.RGBA), exactMatch: false))
                plane.SetValues(new Rectangle(System.Drawing.Point.Empty, size), size, new PixelBuffer(Marshal.UnsafeAddrOfPinnedArrayElement(samples, 0)));
            window.SaveRenderImageAs(path, saveAlpha: true);
        }).OnMainThread);
        FrameFile file = await RhinoHost.RunAsync(FrameFile.Open(FilePath.From(path).ThrowIfFail()));
        CommunityToolkit.HighPerformance.Memory2D<float> rgba = await RhinoHost.RunAsync(file.Read(RenderWindow.StandardChannels.RGBA).OnMainThread);
        CommunityToolkit.HighPerformance.Memory2D<float> rgb = await RhinoHost.RunAsync(file.Read(RenderWindow.StandardChannels.RGB).OnMainThread);
        Assert.All(Enumerable.Range(0, size.Height), row => {
            ReadOnlySpan<System.Numerics.Vector4> expected = colors.AsSpan(row * size.Width, size.Width);
            Expect.Close(expected, MemoryMarshal.Cast<float, System.Numerics.Vector4>(rgba.Span.GetRowSpan(row)), 0f);
            Expect.Close(expected.ToArray().Select(static pixel => pixel with { W = 1f }).ToArray(),
                MemoryMarshal.Cast<float, System.Numerics.Vector4>(rgb.Span.GetRowSpan(row)), 0f);
        });
    }

    [Fact]
    public async Task ReadingAPlaneAfterItsFileWasTruncatedRefusesThePartialFrame() {
        string path = await fixtures.PathAsync("interrupted.rimage");
        await RhinoHost.RunAsync(IO.lift(() => {
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(new Size(8, 4)));
            Assert.True(window.AddChannel(RenderWindow.StandardChannels.DistanceFromCamera));
            window.SaveRenderImageAs(path, saveAlpha: false);
        }).OnMainThread);
        FrameFile opened = await RhinoHost.RunAsync(FrameFile.Open(FilePath.From(path).ThrowIfFail()));
        await File.WriteAllBytesAsync(path, [], TestContext.Current.CancellationToken);

        await Expect.FailReasonAsync(opened.Read(RenderWindow.StandardChannels.DistanceFromCamera).OnMainThread, RhinoReason.Unreadable);
    }

    [Fact]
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
            from image in IO.lift(FilePath.From(path)).Bind(FrameFile.Open)
            from pixels in image.Read(Channel).OnMainThread
            select (image.Size, image.Available, Enumerable.Range(0, pixels.Height).SelectMany(row => pixels.Span.GetRowSpan(row).ToArray()).ToArray()));

        Assert.Equal(size, extent);
        Assert.Contains(Channel, available);
        Assert.Equal(depth.SelectMany(static value => (float[])[value, value, value, 1f]), rgba);
    }
}
