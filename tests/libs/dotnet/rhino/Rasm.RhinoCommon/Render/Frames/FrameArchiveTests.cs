#if !WINDOWS
using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Frames;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class FrameArchiveTests(Fixtures fixtures) {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(96, 64).ThrowIfFail();

    private static PixelFrame Plane(PixelContent content, Func<(int X, int Y, int Index), Vector4> sample)
        => new(default, s_extent, s_extent, content, PixelSamples.Fill(s_extent.Width, s_extent.Height, sample));

    [Fact]
    public async Task AKeptFrameReadsBackByRegionWithItsOwnColorsAndNeverMixesTheIdsOfItsSmallCopy() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FilePath print = FilePath.From(await fixtures.PathAsync("print.exr")).ThrowIfFail();
        FilePath small = FilePath.From(await fixtures.PathAsync("small.exr")).ThrowIfFail();
        Rectangle region = new(17, 9, 40, 30);
        Rectangle window = new(8, 8, 80, 48);
        PixelFrame light = Plane(FramePlanes.Light(Gamut.Rec2020), static at => new Vector4(at.X / 8f, at.Y / 8f, at.Index % 13, 1f));
        PixelFrame ids = Plane(new PixelContent.Values(), static at => new Vector4(new Vector3(at.X < 50 ? 7f : 4011f), 1f));
        Guid owner = Guid.NewGuid();
        FrameSource source = FrameSource.Of(light, [(RenderGuide.ObjectId, ids)], window,
            HashMap(((RenderWindow.StandardChannels.ObjectIds, (ushort)7), Seq(owner)))).ThrowIfFail();

        await RhinoHost.RunAsync(RhinoHost.Native(
            from camera in new CameraSource.Port(new ViewportTarget.Active()).Read(doc)
            from kept in FrameArchive.Keep(new RenderedView(source, doc, camera) { Window = Some(window), Time = Some(NodaTime.Duration.FromSeconds(3)) },
                Gamut.StandardRgb, TimeProvider.System, [(print, None), (small, Some(24))])
            from whole in FrameArchive.Open(print, archive =>
                from colors in archive.Plane(RenderChannel.Rgba, FramePlanes.Light(archive.Working), region)
                from planes in archive.Channels
                from held in IO.lift(() => {
                    Assert.Equal((Gamut.Rec2020, window, Some(NodaTime.Duration.FromSeconds(3))), (archive.Working, archive.Window, archive.Time));
                    Assert.True(planes.Holds(RenderGuide.ObjectId.Channel) && !planes.Holds(RenderGuide.Depth.Channel));
                    Assert.Equal(region, colors.Window);
                    Assert.All(Enumerable.Range(0, region.Height), row => Assert.Equal(
                        light.View.Span.GetRowSpan(region.Y + row).Slice(region.X, region.Width).ToArray(), colors.View.Span.GetRowSpan(row).ToArray()));
                    Assert.Equal((ushort)7, Assert.Single(RenderOwnerId.Unique(archive.Owners), row => row.Key == owner).Value);
                })
                select unit)
            from reduced in FrameArchive.Open(small, archive =>
                from size in archive.Size
                from values in archive.Plane(RenderGuide.ObjectId.Channel, new PixelContent.Values())
                from held in IO.lift(() => {
                    Assert.Equal(new Size(24, 16), size);
                    Assert.Equal(new Rectangle(2, 2, 20, 12), archive.Window);
                    Assert.Equal(size, archive.Camera.Pixels);
                    Assert.All(Enumerable.Range(0, 24 * 16), index => Assert.Contains(values[index].X, new[] { 7f, 4011f }));
                })
                select unit)
            select unit));
    }
}
#endif
