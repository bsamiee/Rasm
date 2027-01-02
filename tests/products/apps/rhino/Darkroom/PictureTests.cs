using System.Drawing;
using System.Globalization;
using System.Numerics;
using Darkroom.Pictures;
using Darkroom.Queue;
using Rasm.Drafting.Sheets;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.AppKit;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Traversals;
using Rhino;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
public sealed class PictureTests(Studio studio, Fixtures fixtures) {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(Studio.Print.Width, Studio.Print.Height).ThrowIfFail();

    private static PixelFrame Painted(Vector4 color)
        => new(default, s_extent, s_extent, FrameImaging.Light(Gamut.StandardRgb), PixelSamples.Fill(s_extent.Width, s_extent.Height, color));

    [Fact]
    public void PaperFramesUseTheRegionsSheetsAndRoundOnlyAfterRotatingAtTheRequestedResolution() {
        Seq<FrameRatio.Paper> metric = FrameRatio.Regional(CultureInfo.GetCultureInfo("de-DE"));
        Seq<FrameRatio.Paper> imperial = FrameRatio.Regional(CultureInfo.GetCultureInfo("en-US"));
        FrameRatio.Paper a2 = Assert.Single(metric, static paper => paper.Size == SheetSize.A2) with { Orientation = SheetOrientation.Landscape };
        FrameRatio.Paper arch = Assert.Single(imperial, static paper => paper.Size == SheetSize.ArchD) with { Orientation = SheetOrientation.Portrait, Dpi = 144d };
        QueuedRender view = Studio.Shot("Plan") with { Region = Some<RenderRegion>(new RenderRegion.Share(Assert.Single(a2.Area(new Size(1024, 768)).ToSeq()))) };

        Assert.DoesNotContain(metric, static paper => paper.Size == SheetSize.ArchD);
        Assert.DoesNotContain(imperial, static paper => paper.Size == SheetSize.A2);
        Assert.Equal((new Size(7016, 4961), new Size(24 * 144, 36 * 144)), (a2.Pixels, arch.Pixels));
        Assert.Equal((view.Region, RegionOutput.Window), (view.Job.Region, view.Job.Output));
        Assert.Equal(RegionOutput.Enlarged, (view with { Size = a2.RenderSize }).Job.Output);
    }

    [Fact]
    public async Task IsolatingOneFilmUsesItsObjectMaskEvenWhenAnotherCopyIsOpenOnAMaterial() {
        Seq<Guid> doors = [Guid.NewGuid(), Guid.NewGuid()];
        Effect first = EffectSamples.Entry(SceneExposure.Default) with { Where = new CoverageSource.Objects(doors) };
        Effect last = first with { Id = Guid.NewGuid(), Where = new CoverageSource.Materials([Guid.NewGuid()]) };
        Workspace room = (await Studio.RoomAsync(fixtures)) with {
            Stack = EffectChain.Validated([first, last]).ThrowIfFail(),
            View = new WorkspaceView { Open = [first.Id, last.Id], Tool = Some<PictureTool>(new PictureTool.Part(first.Id, new CoverageSource.Objects())) },
        };

        PictureKind.Isolated shown = Assert.IsType<PictureKind.Isolated>(room.Shown(
            new SessionView(new Stage(SKRect.Create(1280, 800), 1f), PanelState.Docked, PanelInterface.Picture, Hidden: false)));

        Assert.Equal(doors, Assert.IsType<CoverageSource.Objects>(Assert.Single(shown.Mask.Layers).Source).Ids);
        Assert.True(shown.DimOutside);
        Assert.True(shown.Hatch.IsNone);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task MovingTheComparisonLineRevealsThePriorRenderOnlyOnItsSide() {
        const int Signal = 137;
        Size size = Studio.Print.Size;
        SessionView session = new(new Stage(SKRect.Create(size.Width, size.Height), 1f), PanelState.Docked, PanelInterface.Picture, Hidden: false);

        Seq<Seq<SKColor>> samples = await RhinoHost.InDocumentAsync(fixtures, doc => (
            from camera in CameraView.Read(doc, ViewportTarget.Active)
            from tolerances in Tolerances.Read(doc)
            from frames in Seq(new Vector4(0.25f, 0f, 0f, 1f), new Vector4(0f, 0.25f, 0f, 1f)).MapM(color => IO.lift(FrameSource.Of(Painted(color)))
                .Bind(source => use(GradedFrame.Open(new StackRun(Some(doc), EffectChain.Empty), new RenderedView(source, doc, camera)))))
            select (Current: frames[0], Picture: new PictureReading(Some(frames[0])) { Previous = Some(frames[1]), Tolerance = Some(tolerances) }))
            .Bind(pair => Seq(0.25f, 0.75f).MapM(position => IO.lift(Fraction.Validated(position)).Bind(x => {
                FrameKey.Line split = new(new UnitLine(UnitPoint.Bottom with { X = x }, UnitPoint.Top with { X = x }));
                WorkspaceView view = new() { Tool = Some<PictureTool>(new PictureTool.Compare(split, new CompareSide.Prior())) };
                Workspace room = Studio.Room(doc) with { Stack = EffectChain.Empty, Picture = pair.Picture, View = view };
                return use(RenderPicture.Shown(room, pair.Current, room.Shown(session))(size)).Bind(Sampled);
            }))));

        IO<Seq<SKColor>> Sampled(CameraFrame drawn)
            => from source in use(IO.lift(drawn.Retain().ToFin(Errors.Cancelled).Bind(static held => MetalImages.Backed(held.Texture, held))))
               from image in use(IO.lift(Assert.IsType<ImageSource.Backed>(source).Open(new PaintDevice.Raster())))
               from pixels in use(() => SKBitmap.FromImage(image))
               select Seq(1, 4, 7).Map(i => pixels.GetPixel(i * size.Width / 8, size.Height / 2)).Strict();

        Assert.Equal<int>([-1, 1, 1], samples[0].Map(static color => int.Sign(color.Green - color.Red)));
        Assert.Equal<int>([-1, -1, 1], samples[1].Map(static color => int.Sign(color.Green - color.Red)));
        Assert.All(samples[0] + samples[1], static color => Assert.InRange(int.Max(color.Red, color.Green), Signal - 1, Signal + 1));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task SimultaneousReadersShareOneRenderAndAnotherSourceOrRevisionTakesItsOwn() {
        using MetalRenderer renderer = await RhinoHost.RunAsync(MetalRenderer.Default);
        using TextureLease texture = renderer.Textures.Leased(Painted(Vector4.One)).ThrowIfFail();
        using PictureCache cache = new();
        PictureKey picture = new(Guid.NewGuid(), 1, new PictureKind.Graded(EffectChain.Empty), UnitRect.Unit, s_extent);
        Atom<int> renders = Atom(0);
        TaskCompletionSource<Unit> ready = new(TaskCreationOptions.RunContinuationsAsynchronously);

        Task<int> first = ReadAsync(picture);
        Task<int> second = ReadAsync(picture);
        ready.SetResult(unit);
        int[] together = await Task.WhenAll(first, second);
        Assert.Equal([1, 1], together);
        Assert.Equal(2, await ReadAsync(picture with { SourceId = Guid.NewGuid() }));
        Assert.Equal(3, await ReadAsync(picture with { SourceRevision = 2 }));
        Assert.Equal(3, await ReadAsync(picture));

        async Task<int> ReadAsync(PictureKey key) {
            using TextureLease lease = await RhinoHost.RunAsync(cache.GetOrRender(key, () =>
                from count in renders.SwapIO(static prior => prior + 1)
                from released in IO.liftAsync(env => ready.Task.WaitAsync(env.Token))
                select Assert.Single(texture.Retain().ToSeq())));
            using TextureLease shared = Assert.Single(lease.Retain().ToSeq());
            return renders.Value;
        }
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ClosingThePictureCacheReleasesReadersBeforeAnUninterruptibleRenderReturns() {
        CancellationToken token = TestContext.Current.CancellationToken;
        TaskCompletionSource<Unit> started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<TextureLease> render = new(TaskCreationOptions.RunContinuationsAsynchronously);
        PictureKey picture = new(Guid.NewGuid(), 1, new PictureKind.Graded(EffectChain.Empty), UnitRect.Unit, s_extent);
        Task<Fin<TextureLease>> reading;
        using (PictureCache cache = new()) {
            reading = RhinoHost.RunSafeAsync(cache.GetOrRender(picture, () => IO.liftAsync(() => {
                started.SetResult(unit);
                return render.Task.WaitAsync(token);
            })));
            await started.Task.WaitAsync(token);
        }

        try {
            Assert.True((await reading.WaitAsync(token)).RequireFailure().IsCancellation);
        } finally {
            render.SetCanceled(token);
        }
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ReturningFromAnOrbitRestoresTheOffCenterTargetAndCameraThatMadeTheKeptPrint() {
        (RhinoDoc doc, _, Seq<KeptGeneration> kept) = await studio.PhotographAsync(Studio.Shot("Bay"));

        (Point3d start, Point3d target, Point3d away, Point3d location, Point3d aim) = await RhinoHost.RunAsync((
            from viewport in Calls.Of(() => doc.Views.ActiveView).Map(static active => active.ActiveViewport)
            let origin = viewport.CameraLocation
            let focus = viewport.CameraTarget
            from orbit in IO.lift(() => viewport.SetCameraLocations(new Point3d(3, 2, 1), new Point3d(-25, 20, 30)))
            let orbited = viewport.CameraLocation
            from print in Studio.Opened(doc, kept[0])
            from returned in RhinoHost.Observed(
                Viewports.Changed(doc).Choose(_ => viewport.CameraLocation.DistanceTo(origin) <= RhinoMath.SqrtEpsilon ? Some(unit) : None),
                new PictureReading(Some(print)).Approach(doc))
            select (origin, focus, orbited, viewport.CameraLocation, viewport.CameraTarget)).OnMainThread);

        Assert.NotEqual(start, away);
        RhinoHost.PointsClose(start, location, RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(target, aim, RhinoMath.SqrtEpsilon);
    }
}
