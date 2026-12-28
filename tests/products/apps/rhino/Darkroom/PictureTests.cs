using System.Drawing;
using System.Numerics;
using Darkroom.Pictures;
using Darkroom.Queue;
using Rasm.Drafting.Sheets;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.AppKit;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Traversals;
using Rhino;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class PictureTests(Studio studio, Fixtures fixtures) {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(96, 64).ThrowIfFail();

    private static PixelFrame Painted(Vector4 color)
        => new(default, s_extent, s_extent, FrameImaging.Light(Gamut.StandardRgb), PixelSamples.Fill(s_extent.Width, s_extent.Height, color));

    [Fact]
    public void APaperFrameHasThePixelsItsSheetTakesAtTheStatedDensity() {
        Assert.Equal(new Size(7016, 4961), new FrameRatio.Paper(SheetSize.Standard.A2, SheetOrientation.Landscape).Pixels);
        Assert.Equal(new Size(3456, 5184), new FrameRatio.Paper(SheetSize.Standard.ArchD, SheetOrientation.Portrait, 144d).Pixels);
    }

    [Fact]
    public async Task MovingTheComparisonLineRevealsThePriorRenderOnlyOnItsSide() {
        const int Signal = 137;
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size size = new(s_extent.Width, s_extent.Height);
        SessionView session = new(new Stage(SKRect.Create(size.Width, size.Height), 1f), PanelState.Docked, PanelInterface.Picture, Hidden: false);

        Seq<Seq<SKColor>> samples = await RhinoHost.RunAsync((
            from camera in new CameraSource.Port(new ViewportTarget.Active()).Read(doc)
            from tolerances in Tolerances.Read(doc)
            from frames in Seq(new Vector4(0.25f, 0f, 0f, 1f), new Vector4(0f, 0.25f, 0f, 1f)).MapM(color => IO.lift(FrameSource.Of(Painted(color)))
                .Bind(source => use(GradedFrame.Open(new StackRun(Some(doc), EffectChain.Empty), new RenderedView(source, doc, camera)))))
            let picture = new PictureReading(Some(frames[0])) { Previous = Some(frames[1]), Tolerance = Some(tolerances) }
            from shown in Seq(0.25f, 0.75f).MapM(position =>
                from x in IO.lift(Fraction.Validated(position))
                let split = new FrameKey.Line(new UnitLine(UnitPoint.Bottom with { X = x }, UnitPoint.Top with { X = x }))
                let view = new WorkspaceView { Tool = Some<PictureTool>(new PictureTool.Compare(split, new CompareSide.Prior())) }
                let room = Studio.Room(doc) with { Stack = EffectChain.Empty, Picture = picture, View = view }
                from drawn in use(RenderPicture.Shown(PictureCache.Of(doc), room, frames[0], room.Shown(session))(size))
                from source in use(IO.lift(drawn.Retain().ToFin(Errors.Cancelled).Bind(static held => MetalImages.Backed(held.Texture, held))))
                from image in use(IO.lift(Assert.IsType<Rasm.Skia.Media.ImageSource.Backed>(source).Open(new PaintDevice.Raster())))
                from pixels in use(() => SKBitmap.FromImage(image))
                select Seq(1, 4, 7).Map(i => pixels.GetPixel(i * size.Width / 8, size.Height / 2)).Strict())
            select shown).OnMainThread);

        Assert.Equal<int>([-1, 1, 1], samples[0].Map(static color => int.Sign(color.Green - color.Red)));
        Assert.Equal<int>([-1, -1, 1], samples[1].Map(static color => int.Sign(color.Green - color.Red)));
        Assert.All(samples[0] + samples[1], static color => Assert.InRange(int.Max(color.Red, color.Green), Signal - 1, Signal + 1));
    }

    [Fact]
    public async Task SimultaneousReadersShareOneRenderAndDroppingItsSourceKeepsOtherPicturesAndHeldTextures() {
        using PictureCache cache = new();
        using TextureLease texture = await RhinoHost.RunAsync(MetalRenderer.Default.Bind(static renderer => IO.lift(renderer.Textures.Leased(Painted(Vector4.One)))));
        PictureKey picture = new(Guid.NewGuid(), 1, new PictureKind.Plain(), UnitRect.Unit, s_extent);
        PictureKey other = picture with { SourceId = Guid.NewGuid() };
        Atom<int> renders = Atom(0);
        TaskCompletionSource<Unit> ready = new(TaskCreationOptions.RunContinuationsAsynchronously);

        Task<int> first = ReadAsync(picture);
        Task<int> second = ReadAsync(picture);
        ready.SetResult(unit);
        Assert.Equal([1, 1], await Task.WhenAll(first, second));
        using TextureLease held = await RhinoHost.RunAsync(cache.GetOrRender(picture, Render));
        Assert.Equal(2, await ReadAsync(other));
        cache.InvalidateSource(picture.SourceId);
        using TextureLease retained = Assert.Single(held.Retain().ToSeq());
        Assert.Equal(2, await ReadAsync(other));
        Assert.Equal(3, await ReadAsync(picture));

        IO<TextureLease> Render()
            => from count in renders.SwapIO(static prior => prior + 1)
               from released in IO.liftAsync(env => ready.Task.WaitAsync(env.Token))
               select Assert.Single(texture.Retain().ToSeq());

        async Task<int> ReadAsync(PictureKey key) {
            using TextureLease lease = await RhinoHost.RunAsync(cache.GetOrRender(key, Render));
            return renders.Value;
        }
    }

    [Fact]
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
