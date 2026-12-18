using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Darkroom.Interface;
using Darkroom.Queue;
using Rasm.Imaging.Effects;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Rendering;
using Rhino;
using Rhino.Render;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

[Collection<Renders>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class KeptFrameTests(Studio studio) {
    [Fact]
    public async Task RemovingOneOfTwoShotsOfTheSameCameraDropsEveryMomentAndGenerationOfOnlyThatShot() {
        QueuedRender keep = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Day") };
        QueuedRender remove = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Dusk") };
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(keep, remove);
        StateSource<RenderQueue> queue = RenderQueue.Of(doc);
        (Seq<Guid> remaining, Seq<CameraPose> survivors) = await RhinoHost.RunAsync((
            from scheduled in queue.Write(new Commit<RenderQueue>("Queue both", current => current.Added(keep, remove)))
            from found in KeptFrames.Find(doc, remove.Id, 0, KeptSize.Print)
            from print in use(IO.lift(found.ToFin(Error.New("No dusk print"))))
            from later in KeptFrames.Keep(remove.Id, 1, print, 32)
            from replaced in KeptFrames.Keep(remove.Id, 0, print, 32)
            from removed in queue.Write(new Commit<RenderQueue>("Remove Dusk", current => current.Removed(remove.Id)))
            from kept in KeptFrames.Held([remove.Id, keep.Id])
            from poses in toSeq(KeptSize.Items).MapM(size =>
                from saved in KeptFrames.Find(doc, keep.Id, 0, size)
                from frame in use(IO.lift(saved.ToFin(Error.New($"Missing day {size}"))))
                select frame.Camera.Pose)
            select (kept, poses)).Bracket().OnMainThread);

        Assert.Equal(Seq(keep.Id), remaining);
        Assert.Equal(Seq(camera.Pose, camera.Pose), survivors);
    }

    [Fact]
    public async Task AFeatheredRepairKeepsThePriorPrintAndProxyAndPublishesTheNewStampWithTheNewPixels() {
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(entry);
        Rectangle region = new(13, 11, 48, 36);
        ReadOnlyMemory<Vector4> colors = PixelSamples.Create(region.Width, region.Height,
            static p => new Vector4(8f + p.X / 16f, 4f + p.Y / 16f, 2f, 1f));
        ReadOnlyMemory2D<float> patch = colors.Cast<Vector4, float>().AsMemory2D(region.Height, region.Width * 4);
        (Guid id, Memory2D<float> original, Memory2D<float> thumbnail) = await RhinoHost.RunAsync((
            from found in KeptFrames.Find(doc, entry.Id, 0, KeptSize.Print)
            from prior in use(IO.lift(found.ToFin(Error.New("No original print"))))
            from printed in prior.Read(RenderWindow.StandardChannels.RGBA)
            from small in KeptFrames.Find(doc, entry.Id, 0, KeptSize.Picture)
            from proxy in use(IO.lift(small.ToFin(Error.New("No original proxy"))))
            from shrunk in proxy.Read(RenderWindow.StandardChannels.RGBA)
            from added in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from stamp in DocumentEvents.Stamp(doc)
            from sized in IO.lift(camera.Sized(region.Size))
            from tile in RenderFrame.Create(doc, sized)
            from painted in tile.Write(RenderWindow.StandardChannels.RGBA, new Rectangle(System.Drawing.Point.Empty, region.Size), patch)
            from repaired in use(KeptFrames.Patch(entry.Id, 0, prior, tile, region, 32, Some(stamp), feather: 8))
            select (added, printed, shrunk)).Bracket().OnMainThread);

        Seq<(KeptSize size, Memory2D<float> earlier, Memory2D<float> later, Option<DocumentStamp> Old, Option<DocumentStamp> New, Option<DocumentStamp> stamp)> reopened =
            await RhinoHost.RunAsync(toSeq(KeptSize.Items).MapM(size => (
            from old in KeptFrames.Find(doc, entry.Id, 0, size, KeptSlot.Previous)
            from previous in use(IO.lift(old.ToFin(Error.New($"No previous {size}"))))
            from earlier in previous.Read(RenderWindow.StandardChannels.RGBA)
            from fresh in KeptFrames.Find(doc, entry.Id, 0, size)
            from current in use(IO.lift(fresh.ToFin(Error.New($"No current {size}"))))
            from later in current.Read(RenderWindow.StandardChannels.RGBA)
            from stamp in KeptFrames.Stamp(entry.Id, 0, size)
            select (size, earlier, later, Old: previous.Stamp, New: current.Stamp, stamp)).Bracket()).OnMainThread);

        Assert.All(reopened, row => {
            Assert.False(Assert.Single(row.Old.ToSeq()).Objects.ContainsKey(id));
            Assert.True(Assert.Single(row.New.ToSeq()).Objects.ContainsKey(id));
            Assert.True(Assert.Single(row.stamp.ToSeq()).Objects.ContainsKey(id));
        });
        (KeptSize size, Memory2D<float> earlier, Memory2D<float> later, Option<DocumentStamp> Old, Option<DocumentStamp> New, Option<DocumentStamp> stamp) smallPrint =
            Assert.Single(reopened, static row => row.size == KeptSize.Picture);
        Assert.Equal(thumbnail.ToArray(), smallPrint.earlier.ToArray());
        Assert.NotEqual(thumbnail.ToArray(), smallPrint.later.ToArray());
        (KeptSize size, Memory2D<float> earlier, Memory2D<float> later, Option<DocumentStamp> Old, Option<DocumentStamp> New, Option<DocumentStamp> stamp) print =
            Assert.Single(reopened, static row => row.size == KeptSize.Print);
        Assert.Equal(original.ToArray(), print.earlier.ToArray());
        Assert.All(Enumerable.Range(0, original.Height), y => {
            ReadOnlySpan<float> old = original.Span.GetRowSpan(y);
            ReadOnlySpan<float> current = print.later.Span.GetRowSpan(y);
            bool inside = y >= region.Top && y < region.Bottom;
            Expect.Close(old[..(inside ? region.Left * 4 : old.Length)], current[..(inside ? region.Left * 4 : old.Length)], 0f);
            Expect.Close(old[(region.Right * 4)..], current[(region.Right * 4)..], 0f);
        });
        Assert.All(Enumerable.Range(8, region.Height - 16), y =>
            Expect.Close(patch.Span.GetRowSpan(y)[32..^32], print.later.Span.GetRowSpan(y + region.Top).Slice((region.Left + 8) * 4, (region.Width - 16) * 4), 1e-5f));
        int middle = region.Top + region.Height / 2;
        float Weight(int inset) {
            int red = (region.Left + inset) * 4;
            float old = original.Span[middle, red];
            return (print.later.Span[middle, red] - old) / (patch.Span[region.Height / 2, inset * 4] - old);
        }

        Assert.InRange(Weight(2), 0.10f, 0.24f);
        Assert.InRange(Weight(4), 0.49f, 0.61f);
        Assert.InRange(Weight(6), 0.84f, 0.93f);
    }

    [Fact]
    public async Task MovingTheComparisonLineRevealsThePriorRenderOnlyOnItsSide() {
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(entry);
        Seq<Seq<SKColor>> samples = await RhinoHost.RunAsync((
            from held in KeptFrames.Find(doc, entry.Id, 0, KeptSize.Print)
            from original in use(IO.lift(held.ToFin(Error.New("No source frame"))))
            let size = new Size(original.Extent.Width, original.Extent.Height)
            let area = new Rectangle(System.Drawing.Point.Empty, size)
            from sized in IO.lift(camera.Sized(size))
            from canvas in RenderFrame.Create(doc, sized)
            from colors in Seq(Vector4.UnitX + Vector4.UnitW, Vector4.UnitY + Vector4.UnitW).MapM(color =>
                canvas.Write(RenderWindow.StandardChannels.RGBA, area, PixelSamples.Create(size.Width, size.Height, _ => color)
                    .AsMemory().Cast<Vector4, float>().AsMemory2D(size.Height, size.Width * 4))
                    .Bind(_ => use(original.Patched(canvas, area, feather: 0))))
            let picture = new PictureReading(Some(colors[0])) { Previous = Some(colors[1]) }
            let session = new SessionView(new Stage(SKRect.Create(size.Width, size.Height), 1f), PanelState.Docked, DarkroomInterface.Picture, Hidden: false)
            from pairs in Seq(0.25f, 0.75f).MapM(position =>
                from x in IO.lift(Fraction.Validated(position))
                let split = new FrameKey.Line(new UnitLine(UnitPoint.Top with { X = x }, UnitPoint.Bottom with { X = x }))
                let view = new DarkroomView { Entry = Some(entry.Id), Tool = Some<PictureTool>(new PictureTool.Compare(split, new CompareSide.Prior())) }
                let room = Studio.Room(doc) with { Stack = EffectChain.Empty, Picture = picture, View = view }
                from shown in use(RenderPicture.Shown(PictureCache.Of(doc), room, colors[0], room.Shown(session))(size))
                from source in use(IO.lift(() => Assert.IsType<ImageSource.Backed>(MetalImages.Backed(shown.Texture).ThrowIfFail())))
                from image in use(IO.lift(source.Open(new PaintDevice.Raster())))
                from pixels in use(() => SKBitmap.FromImage(image))
                select Seq(1, 4, 7).Map(i => pixels.GetPixel(i * size.Width / 8, size.Height / 2)).Strict())
            select pairs).Bracket().OnMainThread);

        Assert.Equal<bool>([false, true, true], samples[0].Map(static color => color.Green > color.Red));
        Assert.Equal<bool>([true, true, false], samples[1].Map(static color => color.Red > color.Green));
    }

    [Fact]
    public async Task SimultaneousReadersShareOneEncodeAndInvalidatingOneSourceKeepsOtherLeasesAlive() {
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, _) = await studio.PhotographAsync(entry);
        PictureCache cache = PictureCache.Of(doc);
        using GradedFrame frame = Assert.Single((await RhinoHost.RunAsync(KeptFrames.Find(doc, entry.Id, 0, KeptSize.Picture).OnMainThread)).ToSeq());
        using TextureLease texture = await RhinoHost.RunAsync(frame.Run(EffectChain.Empty, frame.Extent).Map(static rendered => rendered.Picture).OnMainThread);
        PictureKey key = new(entry.Id, 1, new PictureKind.Plain(), new UnitRect(UnitPoint.Start, UnitPoint.BottomTrailing), frame.Extent);
        PictureKey other = key with { SourceId = Guid.NewGuid() };
        Atom<int> encodes = Atom(0);
        IO<TextureLease> Render() => encodes.SwapIO(static count => count + 1).Map(_ => Assert.Single(texture.Retain().ToSeq()));
        async Task<int> ReadAsync(PictureKey request) {
            using TextureLease lease = await RhinoHost.RunAsync(cache.GetOrRender(request, Render));
            using TextureLease shared = Assert.Single(lease.Retain().ToSeq());
            return encodes.Value;
        }

        Assert.All(await Fixtures.TogetherAsync(() => ReadAsync(key), () => ReadAsync(key)), static count => Assert.Equal(1, count));
        using TextureLease held = await RhinoHost.RunAsync(cache.GetOrRender(key, Render));
        Assert.Equal(2, await ReadAsync(other));
        Assert.Equal(3, await ReadAsync(key with { SourceRevision = 2 }));
        cache.InvalidateSource(entry.Id);
        using TextureLease retained = Assert.Single(held.Retain().ToSeq());
        Assert.Equal(3, await ReadAsync(other));
        Assert.Equal(4, await ReadAsync(key));
        Assert.Equal(5, await ReadAsync(key with { SourceRevision = 2 }));
    }

    [Fact]
    public async Task ReturningFromAnOrbitRestoresTheOffCenterTargetAndCameraThatMadeTheKeptPrint() {
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, _) = await studio.PhotographAsync(entry);
        (Point3d start, Point3d target, Point3d away, Point3d location, Point3d aim) = await RhinoHost.RunAsync((
            from viewport in IO.lift(() => doc.Views.ActiveView.ActiveViewport)
            let origin = viewport.CameraLocation
            let focus = viewport.CameraTarget
            from orbit in IO.lift(() => viewport.SetCameraLocations(new Point3d(3, 2, 1), new Point3d(-25, 20, 30)))
            let orbited = viewport.CameraLocation
            from found in KeptFrames.Find(doc, entry.Id, 0, KeptSize.Picture)
            from proxy in use(IO.lift(found.ToFin(Error.New("No kept preview"))))
            from returned in new PictureReading(Some(proxy)).Approach(doc)
            select (origin, focus, orbited, viewport.CameraLocation, viewport.CameraTarget)).Bracket().OnMainThread);

        Assert.NotEqual(start, away);
        RhinoHost.PointsClose(start, location, RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(target, aim, RhinoMath.SqrtEpsilon);
    }
}
