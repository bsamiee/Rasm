using System.Drawing;
using CommunityToolkit.HighPerformance;
using Darkroom.Interface;
using Darkroom.Queue;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Geometry;
using Rhino.Render;
using Xunit;

namespace Darkroom.Tests;

[Collection<RenderCollection>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class KeptFrameTests(Fixtures fixtures) {
    [Fact]
    public async Task ARegionRepairKeepsThePriorPixelsAndSceneStampInBothSizesAndChangesOnlyTheRequestedArea() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Studio.Prints([entry]));
        CameraView camera = await RhinoHost.RunAsync(Studio.Photograph(doc, shots).OnMainThread);
        Rectangle region = new(13, 11, 48, 36);
        ReadOnlyMemory2D<float> patch = new(Enumerable.Repeat(new[] { 8f, 4f, 2f, 1f }, region.Width * region.Height)
            .SelectMany(static pixel => pixel).ToArray(), region.Height, region.Width * 4);

        (Guid added, Memory2D<float> original) = await RhinoHost.RunAsync((
            from found in KeptFrames.Find(doc, entry.Id, 0, KeptSize.Print)
            from prior in use(IO.lift(found.ToFin(Error.New("No original print"))))
            from before in prior.Read(RenderWindow.StandardChannels.RGBA)
            from id in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from stamp in DocumentEvents.Stamp(doc)
            from tile in RenderFrame.Create(doc, camera.Sized(region.Size))
            from painted in tile.Write(RenderWindow.StandardChannels.RGBA, new Rectangle(System.Drawing.Point.Empty, region.Size), patch)
            from repaired in use(KeptFrames.Patch(doc, entry.Id, 0, prior, tile, region, 32, Some(stamp), feather: 8))
            select (id, before)).Bracket().OnMainThread);

        Seq<(KeptSize Size, KeptSlot Slot, DocumentStamp Stamp, Memory2D<float> Pixels)> reopened = await RhinoHost.RunAsync(
            Seq(KeptSize.Print, KeptSize.Picture).Bind(size => Seq(KeptSlot.Current, KeptSlot.Previous).Map(slot => (Size: size, Slot: slot)))
                .MapM(key => (
                    from saved in KeptFrames.Find(doc, entry.Id, 0, key.Size, key.Slot)
                    from frame in use(IO.lift(saved.ToFin(Error.New($"Missing {key.Slot} {key.Size}"))))
                    from pixels in frame.Read(RenderWindow.StandardChannels.RGBA)
                    select (key.Size, key.Slot, Assert.Single(frame.Stamp.ToSeq()), pixels)).Bracket()).OnMainThread);

        Assert.All(reopened, row => Assert.Equal(row.Slot == KeptSlot.Current, row.Stamp.Objects.ContainsKey(added)));
        Memory2D<float> previous = Assert.Single(reopened, static row => row.Size == KeptSize.Print && row.Slot == KeptSlot.Previous).Pixels;
        Memory2D<float> current = Assert.Single(reopened, static row => row.Size == KeptSize.Print && row.Slot == KeptSlot.Current).Pixels;
        Assert.Equal(original.ToArray(), previous.ToArray());
        Assert.All(Enumerable.Range(0, original.Height), y =>
            Assert.All(Enumerable.Range(0, original.Width), lane => {
                int x = lane / 4;
                int inset = int.Min(int.Min(x - region.Left, region.Right - 1 - x), int.Min(y - region.Top, region.Bottom - 1 - y));
                float old = original.Span[y, lane];
                float replacement = patch.Span[0, lane % 4];
                float value = current.Span[y, lane];
                (float low, float high) = inset switch {
                    < 0 => (old, old),
                    >= 8 => (replacement, replacement),
                    _ => (float.Min(old, replacement), float.Max(old, replacement)),
                };
                Assert.InRange(value, low, high);
            }));
        int middle = region.Top + region.Height / 2;
        int red = (region.Left + 4) * 4;
        float change = (current.Span[middle, red] - original.Span[middle, red]) / (patch.Span[0, 0] - original.Span[middle, red]);
        Assert.InRange(change, 0.25f, 0.75f);
    }

    [Fact]
    public async Task ReturningFromAnOrbitRestoresTheCameraThatMadeTheKeptPrint() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Studio.Prints([entry]));
        _ = await RhinoHost.RunAsync(Studio.Photograph(doc, shots).OnMainThread);

        (Point3d original, Point3d moved, Point3d restored, Point3d target) = await RhinoHost.RunAsync((
            from viewport in IO.lift(() => doc.Views.ActiveView.ActiveViewport)
            let start = viewport.CameraLocation
            from orbit in IO.lift(() => viewport.SetCameraLocations(new Point3d(1, 2, 3), new Point3d(-25, 20, 30)))
            let away = viewport.CameraLocation
            from found in KeptFrames.Find(doc, entry.Id, 0, KeptSize.Picture)
            from proxy in use(IO.lift(found.ToFin(Error.New("No kept preview"))))
            from returned in new PictureReading(Some(proxy)).Approach(doc)
            select (start, away, viewport.CameraLocation, viewport.CameraTarget)).Bracket().OnMainThread);

        Assert.NotEqual(original, moved);
        Assert.True(original.EpsilonEquals(restored, RhinoMath.SqrtEpsilon));
        Assert.True(Point3d.Origin.EpsilonEquals(target, RhinoMath.SqrtEpsilon));
    }
}
