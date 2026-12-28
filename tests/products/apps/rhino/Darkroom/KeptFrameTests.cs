using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Darkroom.Pictures;
using Darkroom.Queue;
using Darkroom.Queue.Planning;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.AppKit;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

file sealed record SecondFrame : IEffect<SecondFrame> {
    public static SecondFrame Default { get; } = new();

    public EffectNeeds Needs => new() { Time = true, Shot = true };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.At(NodaTime.Duration.FromSeconds(1d / 24d)).Map(static held => Some<EffectResult>(held.Input));
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class KeptFrameTests(Studio studio) {
    [Fact]
    public async Task UndoingShotRemovalRestoresItsMomentsAndPinnedPrints() {
        QueuedRender keep = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Day") };
        QueuedRender remove = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Dusk") };
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(keep, remove);
        StateSource<ViewList> queue = ViewList.Of(doc);
        (Seq<Guid> remaining, Seq<Guid> restored, Seq<int> moments, Seq<CameraPose> survivors) = await RhinoHost.RunAsync((
            from enabled in Scopes.Changed(() => doc.UndoRecordingEnabled, value => doc.UndoRecordingEnabled = value, value: true)
            from scheduled in queue.Write(new Commit<ViewList>("Queue both", current => current.Added(keep, remove)))
            from pinned in KeptFrames.At(remove.Id, 0).Map(static found => Assert.Single(found.ToSeq()))
            from found in KeptFrames.Find(doc, pinned, KeptSize.Print)
            from print in use(IO.lift(found.ToFin(Error.New("No dusk print"))))
            from later in KeptFrames.Keep(remove.Id, 1, print, 32)
            from replaced in KeptFrames.Keep(remove.Id, 0, print, 32)
            from replacedAgain in KeptFrames.Keep(remove.Id, 0, print, 32)
            from removed in queue.Write(new Commit<ViewList>("Remove Dusk", current => current.Removed(remove.Id)))
            from afterRemoval in ViewList.Read(doc)
            from undone in IO.lift(doc.Undo)
            from afterUndo in ViewList.Read(doc)
            from index in KeptFrames.Index(remove.Id)
            from poses in toSeq(KeptSize.Items).MapM(size =>
                from saved in KeptFrames.Find(doc, pinned, size)
                from frame in use(IO.lift(saved.ToFin(Error.New($"Missing pinned {size}"))))
                select frame.Camera.Pose)
            select (afterRemoval.Entries.Map(static entry => entry.Id), afterUndo.Entries.Map(static entry => entry.Id),
                index.Map(static image => image.Moment.To()), poses)).OnMainThread);

        Assert.Equal(Seq(keep.Id), remaining);
        Assert.Equal(Seq(keep.Id, remove.Id), restored);
        Assert.Equal(Seq(0, 1), moments);
        Assert.Equal(Seq(camera.Pose, camera.Pose), survivors);
    }

    [Fact]
    public async Task TheViewerAndTheFileReadOneShotAndASecondRunGoesOnFromTheFirst() {
        QueuedRender entry = QueuedRender.Of(new RenderView.Active()) with {
            Series = Some(new AnimationSeries(new AnimationSequence(new AnimationKind.Orbit(Point3d.Origin, Vector3d.ZAxis, double.Tau), 4, None, None, None, AnimationQuality.Draft))),
        };
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(entry);
        EffectChain chain = EffectChain.Validated([EffectKind.Of<SecondFrame>("second-frame", EffectStage.SceneLight, EffectFamily.Film).First]).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(48, 32).ThrowIfFail();
        IO<KeptGeneration> Rendered(int moment, float level)
            => from source in IO.lift(FrameSource.Of(new PixelFrame(default, extent, extent, FramePlanes.Light(Gamut.StandardRgb),
                   PixelSamples.Fill(extent.Width, extent.Height, _ => new Vector4(new Vector3(level), 1f)))))
               from number in IO.lift(SequenceNumber.From(moment))
               from kept in KeptFrames.Capture(new RenderedView(source, doc, camera) { Time = Some(NodaTime.Duration.FromSeconds(moment / 24d)) }, entry.Id, number, 16, EffectChain.Empty)
               select kept;
        IO<float> Viewed(KeptGeneration kept)
            => (from found in KeptFrames.Find(doc, kept, KeptSize.Print)
                from frame in use(IO.lift(found.ToFin(Error.New($"Missing {kept}"))))
                from shown in new StackRun(Some(doc), chain).Rendered(frame)
                select shown[0].X).Bracket();
        IO<float> Filed(KeptGeneration kept)
            => KeptFrames.Reading(doc, kept, KeptSize.Print, print =>
                from drawn in new StackRun(Some(doc), chain).Streams(print, static graph => Fin.Succ((Seq((graph.Root, graph.Context.Encoding)), unit)))
                from pixels in drawn.Pictures[0].Read(drawn.Pictures[0].Window)
                select pixels[0].X);

        float[] levels = await RhinoHost.RunAsync((
            from queued in ViewList.Of(doc).Write(new Commit<ViewList>("Queue the shot", current => current.Added(entry)))
            from first in Seq((0, 0.125f), (1, 0.25f), (2, 0.375f)).MapM(row => Rendered(row.Item1, row.Item2))
            from viewed in Viewed(first[2])
            from filed in Filed(first[2])
            from again in Rendered(1, 0.5f)
            from last in Rendered(3, 0.75f)
            from viewedLast in Viewed(last)
            from filedLast in Filed(last)
            from replaced in Viewed(first[1])
            select new[] { viewed, filed, viewedLast, filedLast, replaced }).OnMainThread);

        Assert.Equal([0.25f, 0.25f, 0.5f, 0.5f, 0.25f], levels);
    }

    [Fact]
    public async Task KeptGuidePlanesPreserveScalarIdentifiersAndEveryVectorLane() {
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(entry);
        Size size = camera.Pixels;
        Rectangle area = new(System.Drawing.Point.Empty, size);
        RenderChannel.Standard normal = new(RenderWindow.StandardChannels.NormalXYZ);
        RenderChannel.Standard material = new(RenderWindow.StandardChannels.MaterialIds);
        float[] vectors = [.. Enumerable.Range(0, size.Width * size.Height)
            .SelectMany(static pixel => new[] { pixel / 16f, pixel / 32f, -pixel / 64f })];
        float[] ids = [.. Enumerable.Range(0, size.Width * size.Height).Select(static pixel => (float)(pixel + 1))];
        (Memory2D<float> Normal, Memory2D<float> Material) reopened = await RhinoHost.RunAsync((
            from found in KeptFrames.Find(doc, entry.Id, 0, KeptSize.Print)
            from source in use(IO.lift(found.ToFin(Error.New("Missing source print"))))
            from tile in RenderFrame.Create(doc, camera)
            from channels in tile.Add(source.Channels)
            from beauty in source.Read(RenderWindow.StandardChannels.RGBA)
            from copied in tile.Write(RenderWindow.StandardChannels.RGBA, area, beauty)
            from written in tile.Write(normal.Channel, area, new ReadOnlyMemory2D<float>(vectors, size.Height, size.Width * normal.Components.Count))
            from identified in tile.Write(material.Channel, area, new ReadOnlyMemory2D<float>(ids, size.Height, size.Width))
            from patched in use(source.Patched(tile, area, feather: 0))
            from saved in KeptFrames.Save(entry.Id, SequenceNumber.MinValue, patched, int.Max(size.Width, size.Height))
            from stored in KeptFrames.Find(doc, saved, KeptSize.Print)
            from frame in use(IO.lift(stored.ToFin(Error.New("Missing patched print"))))
            from normals in frame.Read(normal.Channel)
            from materials in frame.Read(material.Channel)
            select (Normal: normals, Material: materials)).OnMainThread);

        Assert.All(Enumerable.Range(0, ids.Length), pixel => {
            (int row, int column) = int.DivRem(pixel, size.Width);
            Assert.Equal(new Vector4(vectors[pixel * 3], vectors[pixel * 3 + 1], vectors[pixel * 3 + 2], 1f),
                new Vector4(reopened.Normal.Span.GetRowSpan(row).Slice(column * 4, 4)));
            Assert.Equal(new Vector4(ids[pixel], ids[pixel], ids[pixel], 1f),
                new Vector4(reopened.Material.Span.GetRowSpan(row).Slice(column * 4, 4)));
        });
    }

    [Fact]
    public async Task AFeatheredRepairKeepsThePriorPrintAndSplicesTheGuideWithoutColorBlending() {
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(entry);
        Rectangle region = new(13, 11, 48, 36);
        Rectangle tileBounds = new(System.Drawing.Point.Empty, region.Size);
        ReadOnlyMemory<Vector4> colors = PixelSamples.Create(region.Width, region.Height,
            static p => new Vector4(8f + p.X / 16f, 4f + p.Y / 16f, 2f, 1f));
        ReadOnlyMemory2D<float> patch = colors.Cast<Vector4, float>().AsMemory2D(region.Height, region.Width * 4);
        float[] distances = [.. Enumerable.Range(0, region.Width * region.Height).Select(static pixel => 64f + pixel / 64f)];
        ReadOnlyMemory2D<float> distancePatch = new(distances, region.Height, region.Width);
        const RenderWindow.StandardChannels Depth = RenderWindow.StandardChannels.DistanceFromCamera;
        const int Feather = 8;
        (Guid id, Memory2D<float> original, Memory2D<float> originalDepth, Memory2D<float> thumbnail, Memory2D<float> thumbnailDepth) = await RhinoHost.RunAsync((
            from generation in KeptFrames.At(entry.Id, 0).Map(static found => Assert.Single(found.ToSeq()))
            from found in KeptFrames.Find(doc, generation, KeptSize.Print)
            from prior in use(IO.lift(found.ToFin(Error.New("No original print"))))
            from printed in prior.Read(RenderWindow.StandardChannels.RGBA)
            from depth in prior.Read(Depth)
            from small in KeptFrames.Find(doc, generation, KeptSize.Picture)
            from proxy in use(IO.lift(small.ToFin(Error.New("No original proxy"))))
            from shrunk in proxy.Read(RenderWindow.StandardChannels.RGBA)
            from shrunkDepth in proxy.Read(Depth)
            from added in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from stamp in DocumentStamp.Of(doc)
            from sized in IO.lift(prior.Camera.Cropped(region))
            from tile in RenderFrame.Create(doc, sized)
            from channels in tile.Add(prior.Channels)
            from painted in tile.Write(RenderWindow.StandardChannels.RGBA, tileBounds, patch)
            from ranged in tile.Write(Depth, tileBounds, distancePatch)
            from repaired in KeptFrames.Patch(generation, prior, tile, region, 32, Some(stamp), feather: Feather)
            select (added, printed, depth, shrunk, shrunkDepth)).OnMainThread);

        Seq<(KeptSize Size, Memory2D<float> Earlier, Memory2D<float> Later, Memory2D<float> EarlierDepth, Memory2D<float> LaterDepth,
            Option<DocumentStamp> Old, Option<DocumentStamp> New, Option<DocumentStamp> Stamp)> reopened = await RhinoHost.RunAsync(toSeq(KeptSize.Items).MapM(size => (
            from old in KeptFrames.Find(doc, entry.Id, 0, size, previous: true)
            from previous in use(IO.lift(old.ToFin(Error.New($"No previous {size}"))))
            from earlier in previous.Read(RenderWindow.StandardChannels.RGBA)
            from earlierDepth in previous.Read(Depth)
            from fresh in KeptFrames.Find(doc, entry.Id, 0, size)
            from current in use(IO.lift(fresh.ToFin(Error.New($"No current {size}"))))
            from later in current.Read(RenderWindow.StandardChannels.RGBA)
            from laterDepth in current.Read(Depth)
            from stamp in KeptFrames.Stamp(entry.Id, 0, size)
            select (Size: size, Earlier: earlier, Later: later, EarlierDepth: earlierDepth, LaterDepth: laterDepth, Old: previous.Stamp, New: current.Stamp, Stamp: stamp))
            .Bracket()).OnMainThread);

        Assert.All(reopened, row => {
            Assert.False(Assert.Single(row.Old.ToSeq()).Objects.ContainsKey(id));
            Assert.True(Assert.Single(row.New.ToSeq()).Objects.ContainsKey(id));
            Assert.True(Assert.Single(row.Stamp.ToSeq()).Objects.ContainsKey(id));
            (Memory2D<float> before, Memory2D<float> beforeDepth) = row.Size == KeptSize.Picture ? (thumbnail, thumbnailDepth) : (original, originalDepth);
            Assert.Equal(before.ToArray(), row.Earlier.ToArray());
            Assert.Equal(beforeDepth.ToArray(), row.EarlierDepth.ToArray());
        });
        Assert.NotEqual(thumbnail.ToArray(), Assert.Single(reopened, static row => row.Size == KeptSize.Picture).Later.ToArray());
        (_, _, Memory2D<float> print, _, Memory2D<float> currentDepth, _, _, _) = Assert.Single(reopened, static row => row.Size == KeptSize.Print);
        int middle = region.Height / 2;
        float[] ramp = [.. Enumerable.Range(0, Feather + 1).Select(x => {
            int lane = (region.X + x) * 4;
            float old = original.Span[region.Y + middle, lane];
            return (print.Span[region.Y + middle, lane] - old) / (patch.Span[middle, x * 4] - old);
        })];
        Assert.Equal(0f, ramp[0], 1e-5f);
        Assert.Equal(1f, ramp[Feather], 1e-5f);
        Assert.All(Enumerable.Range(1, Feather), i => {
            Assert.True(ramp[i] > ramp[i - 1]);
            Assert.Equal(1f, ramp[i] + ramp[Feather - i], 1e-4f);
        });
        Assert.All(Enumerable.Range(1, Feather / 2 - 1), i => Assert.True(ramp[i] < (float)i / Feather));

        Assert.Equal((original.Width, original.Height), (print.Width, print.Height));
        Assert.Equal((original.Width, original.Height), (currentDepth.Width, currentDepth.Height));
        Assert.All(Enumerable.Range(0, original.Height * original.Width / 4), pixel => {
            (int y, int x) = int.DivRem(pixel, original.Width / 4);
            int inset = int.Min(int.Min(x - region.Left, region.Right - 1 - x), int.Min(y - region.Top, region.Bottom - 1 - y));
            Vector4 prior = new(original.Span.GetRowSpan(y).Slice(x * 4, 4));
            Vector4 actual = new(print.Span.GetRowSpan(y).Slice(x * 4, 4));
            Vector4 paint = inset <= 0 ? prior : colors.Span[(y - region.Top) * region.Width + x - region.Left];
            Vector4 expected = inset is <= 0 or >= Feather ? paint : Vector4.Lerp(prior, paint, ramp[inset]);
            Expect.Close(expected, actual, inset <= 0 ? 0f : 1e-5f);
            Assert.Equal(region.Contains(x, y) ? distances[(y - region.Top) * region.Width + x - region.Left] : originalDepth.Span[y, x * 4],
                currentDepth.Span[y, x * 4]);
        });
    }

    [Fact]
    public async Task MovingTheComparisonLineRevealsThePriorRenderOnlyOnItsSide() {
        const float Light = 0.25f;
        const int Signal = 137;
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(entry);
        Seq<Seq<SKColor>> samples = await RhinoHost.RunAsync((
            from held in KeptFrames.Find(doc, entry.Id, 0, KeptSize.Print)
            from original in use(IO.lift(held.ToFin(Error.New("No source frame"))))
            let size = new Size(original.Extent.Width, original.Extent.Height)
            let area = new Rectangle(System.Drawing.Point.Empty, size)
            from sized in IO.lift(camera.Sized(size))
            from canvas in RenderFrame.Create(doc, sized)
            from channels in canvas.Add(original.Channels)
            from colors in Seq(Light * Vector4.UnitX + Vector4.UnitW, Light * Vector4.UnitY + Vector4.UnitW).MapM(color =>
                canvas.Write(RenderWindow.StandardChannels.RGBA, area, PixelSamples.Create(size.Width, size.Height, color)
                    .AsMemory().Cast<Vector4, float>().AsMemory2D(size.Height, size.Width * 4))
                    .Bind(_ => use(original.Patched(canvas, area, feather: 0))))
            from tolerances in Tolerances.Read(doc)
            let picture = new PictureReading(Some(colors[0])) { Previous = Some(colors[1]), Tolerance = Some(tolerances) }
            let session = new SessionView(new Stage(SKRect.Create(size.Width, size.Height), 1f), PanelState.Docked, PanelInterface.Picture, Hidden: false)
            from pairs in Seq(0.25f, 0.75f).MapM(position =>
                from x in IO.lift(Fraction.Validated(position))
                let split = new FrameKey.Line(new UnitLine(UnitPoint.Bottom with { X = x }, UnitPoint.Top with { X = x }))
                let view = new WorkspaceView { Entry = Some(entry.Id), Tool = Some<PictureTool>(new PictureTool.Compare(split, new CompareSide.Prior())) }
                let workspace = Studio.Room(doc) with { Stack = EffectChain.Empty, Picture = picture, View = view }
                from shown in use(RenderPicture.Shown(PictureCache.Of(doc), workspace, colors[0], workspace.Shown(session))(size))
                from source in use(IO.lift(shown.Retain().ToFin(Errors.Cancelled).Bind(static held => MetalImages.Backed(held.Texture, held))))
                from image in use(IO.lift(Assert.IsType<ImageSource.Backed>(source).Open(new PaintDevice.Raster())))
                from pixels in use(() => SKBitmap.FromImage(image))
                select Seq(1, 4, 7).Map(i => pixels.GetPixel(i * size.Width / 8, size.Height / 2)).Strict())
            select pairs).OnMainThread);

        Assert.Equal<int>([-1, 1, 1], samples[0].Map(static color => int.Sign(color.Green - color.Red)));
        Assert.Equal<int>([-1, -1, 1], samples[1].Map(static color => int.Sign(color.Green - color.Red)));
        Assert.All(samples[0] + samples[1], static color => Assert.InRange(int.Max(color.Red, color.Green), Signal - 1, Signal + 1));
    }

    [Fact]
    public async Task SimultaneousReadersShareOneEncodeAndInvalidatingOneSourceKeepsOtherLeasesAlive() {
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, _) = await studio.PhotographAsync(entry);
        PictureCache cache = PictureCache.Of(doc);
        using TextureLease texture = await RhinoHost.RunAsync((
            from found in KeptFrames.Find(doc, entry.Id, 0, KeptSize.Picture)
            from frame in use(IO.lift(found.ToFin(Error.New("No kept preview"))))
            from rendered in frame.Run(EffectChain.Empty, frame.Extent)
            select rendered.Picture).OnMainThread);
        PictureKey key = new(entry.Id, 1, new PictureKind.Plain(), new UnitRect(UnitPoint.Start, UnitPoint.BottomTrailing), texture.Shape.Extent);
        PictureKey other = key with { SourceId = Guid.NewGuid() };
        Atom<int> encodes = Atom(0);
        TaskCompletionSource<Unit> ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
        IO<TextureLease> Render()
            => from count in encodes.SwapIO(static prior => prior + 1)
               from released in IO.liftAsync(env => ready.Task.WaitAsync(env.Token))
               select Assert.Single(texture.Retain().ToSeq());

        async Task<int> ReadAsync(PictureKey request) {
            using TextureLease lease = await RhinoHost.RunAsync(cache.GetOrRender(request, Render));
            using TextureLease shared = Assert.Single(lease.Retain().ToSeq());
            return encodes.Value;
        }

        Task<int> first = ReadAsync(key);
        Task<int> second = ReadAsync(key);
        ready.SetResult(unit);
        Assert.All(await Task.WhenAll(first, second), static count => Assert.Equal(1, count));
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
            from viewport in Calls.Of(() => doc.Views.ActiveView).Map(static active => active.ActiveViewport)
            let origin = viewport.CameraLocation
            let focus = viewport.CameraTarget
            from orbit in IO.lift(() => viewport.SetCameraLocations(new Point3d(3, 2, 1), new Point3d(-25, 20, 30)))
            let orbited = viewport.CameraLocation
            from found in KeptFrames.Find(doc, entry.Id, 0, KeptSize.Picture)
            from proxy in use(IO.lift(found.ToFin(Error.New("No kept preview"))))
            from returned in RhinoHost.Observed(
                Viewports.Changed(doc).Choose(_ => viewport.CameraLocation.DistanceTo(origin) <= RhinoMath.SqrtEpsilon ? Some(unit) : None),
                new PictureReading(Some(proxy)).Approach(doc))
            select (origin, focus, orbited, viewport.CameraLocation, viewport.CameraTarget)).OnMainThread);

        Assert.NotEqual(start, away);
        RhinoHost.PointsClose(start, location, RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(target, aim, RhinoMath.SqrtEpsilon);
    }
}
