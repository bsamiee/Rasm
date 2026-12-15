using System.Drawing;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FrameFileTests(Fixtures fixtures) {
    [Fact]
    public async Task SavedDepthKeepsPixelOrderAndWidensToOpaqueGrayscale() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string path = Path.Join(folder.FullName, "depth.rimage");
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
