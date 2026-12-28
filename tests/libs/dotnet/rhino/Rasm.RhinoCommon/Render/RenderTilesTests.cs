using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Render;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderTilesTests(Fixtures fixtures) {
    private const int TileCount = 6;
    private static readonly RenderJob s_tiled = new() { Size = Some<RenderSize>(new RenderSize.Fixed(new Size(240, 150))), Tiles = Some(new PictureTiles(100) { Border = 6 }) };

    // --- [BACKGROUNDS]

    [Theory]
    [InlineData(1f, 191)]
    [InlineData(1.8f, 217)]
    public async Task ATileStartsAtTheLightTheWholeGradientHasThereAndKeepsColorsThatDoNotChange(float gamma, int red)
        => Assert.Equal((Color.FromArgb(red, 16, 25), Color.FromArgb(0, 16, 25)), await RhinoHost.RunAsync(Backed(static () => new RenderSettings {
            BackgroundStyle = BackgroundStyle.Gradient, BackgroundColorTop = Color.FromArgb(255, 16, 25), BackgroundColorBottom = Color.FromArgb(0, 16, 25),
        }, gamma)));

    [Fact]
    public async Task AWallpaperIsRefusedUnlessTheBackgroundIsTransparent() {
        _ = await RhinoHost.RunAsync(Backed(static () => new RenderSettings { BackgroundStyle = BackgroundStyle.WallpaperImage, TransparentBackground = true }));
        _ = await Expect.FailReasonAsync(Backed(static () => new RenderSettings { BackgroundStyle = BackgroundStyle.WallpaperImage }), RhinoReason.Unsupported);
    }

    private static IO<(Color Top, Color Bottom)> Backed(Func<RenderSettings> stated, float gamma = 1f) {
        Rectangle lower = new(0, 20, 100, 60);
        return (from settings in use(stated)
                from backed in RenderSettingsSource.Edit(new RenderSettingsSource.Detached(settings), RenderJob.Backdrop(new PictureTile(lower, lower), new Size(100, 80), gamma))
                select (settings.BackgroundColorTop, settings.BackgroundColorBottom)).Bracket().OnMainThread;
    }

    // --- [CONTINUING]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AnInterruptedPictureContinuesAtItsMissingTilesAndMatchesOneRenderedWhole() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FolderPath kept = await FolderAsync();
        Atom<int> drawn = Atom(0);
        RenderJob tiled = s_tiled with { Camera = Some(await CameraAsync(doc)), Renderer = Sights(drawn) };

        Memory2D<float> expected = await RhinoHost.RunAsync(RhinoHost.Native((tiled with { Tiles = None }).Render(doc, Pixels)));
        _ = drawn.Swap(static _ => 0);
        _ = await Expect.FailReasonAsync(RhinoHost.Native((tiled with { Renderer = Sights(drawn, limit: 2) }).Render(doc, Pixels, kept)), RhinoReason.Unfinished);
        Memory2D<float> joined = await RhinoHost.RunAsync(RhinoHost.Native(tiled.Render(doc, Pixels, kept)));

        Assert.Equal(TileCount + 1, drawn.Value);
        Assert.Equal((expected.Width, expected.Height), (joined.Width, joined.Height));
        Assert.All(Enumerable.Range(0, expected.Height), row => Expect.Close(expected.Span.GetRowSpan(row), joined.Span.GetRowSpan(row), 1e-5f));

        static IO<Memory2D<float>> Pixels(RenderedView view) => view.Frame.Read(RenderWindow.StandardChannels.RGBA);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AQueueReusesTheTilesOfAnInterruptedFrameAndRemovesThemOnceItIsSaved() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FolderPath kept = await FolderAsync();
        FolderPath saved = await FolderAsync();
        RenderQueue queue = RenderQueue.In(await FolderAsync());
        Atom<int> drawn = Atom(0);
        RenderJob tiled = s_tiled with { Camera = Some(await CameraAsync(doc)) };
        FileOutput output = new(new OutputFolder.Absolute(saved), Stem.Validated("tiled").ThrowIfFail());

        _ = Assert.IsType<JobState.Failed>((await RunAsync(Sights(drawn, limit: 2))).State);
        Assert.Equal(2, Directory.GetFiles(kept.To(), "*", SearchOption.AllDirectories).Length);
        _ = Assert.IsType<JobState.Finished>((await RunAsync(Sights(drawn))).State);

        Assert.Equal(TileCount + 1, drawn.Value);
        Assert.Empty(Directory.EnumerateFileSystemEntries(kept.To()));
        Assert.Equal((byte)240, Assert.Single(await File.ReadAllBytesAsync(Assert.Single(Directory.GetFiles(saved.To(), "*.raw")), TestContext.Current.CancellationToken)));

        async Task<QueuedJob> RunAsync(Renderer renderer) {
            RenderProgram<int, int> program = new("Tiles", 1, RhinoJson.Info<int>(), RhinoJson.Info<int>(), (_, _) => IO.pure(new JobPlan(
                tiled with { Renderer = renderer }, output, static (_, view) => IO.pure(Seq(new FrameSave.Encoded(FileExtension.Create(".raw"), static (frame, stream) =>
                    frame.Size.Bind(size => IO.lift(() => stream.WriteByte((byte)size.Width)))).Staged(view.Frame))))));
            RenderWorker worker = new(queue, [program]) { Clock = TimeProvider.System, Failure = new JobFailure.Skip(), Tiles = Some(kept), Open = _ => new DocumentSource.Live(doc) };
            return Assert.Single((await RhinoHost.RunAsync(
                from held in queue.Read(program)
                from sent in held.Jobs.IsEmpty ? IO.lift(program.Job("tiled", 1, 0)).Bind(job => queue.Submit(doc, job)).Map(unit) : held.Jobs.IterM(job => queue.Resume(job.Id).Map(unit))
                from ran in RhinoHost.Native(worker.Run)
                from reading in queue.Read(program)
                select reading)).Jobs);
        }
    }

    // --- [FIXTURES]

    private async Task<FolderPath> FolderAsync() => FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();

    private static Task<CameraView> CameraAsync(RhinoDoc doc) => RhinoHost.RunAsync(new CameraSource.Port(new ViewportTarget.Active()).Read(doc).OnMainThread);

    private static Renderer Sights(Atom<int> drawn, int limit = int.MaxValue)
        => new Renderer.Own(new RenderEngine(new LocalizeStringPair(nameof(Sights), nameof(Sights)), TimeProvider.System, start => IO.pure(new RenderWork(pass =>
            from count in drawn.SwapIO(static held => held + 1)
            from allowed in IO.lift(Fault.Unless(count <= limit, RhinoReason.Declined, count))
            from written in start.Frame.Write(RenderWindow.StandardChannels.RGBA, pass.Area, Sight(pass))
            select Some(1d)))));

    private static Memory2D<float> Sight(RenderPass pass) {
        Rectangle3d sheet = pass.Camera.SheetAt(1d);
        return PixelSamples.Create(pass.Area.Width, pass.Area.Height, at => {
            Vector3d sight = sheet.PointAt((pass.Area.X + at.X + 0.5d) / pass.Camera.Pixels.Width, 1d - (pass.Area.Y + at.Y + 0.5d) / pass.Camera.Pixels.Height)
                - pass.Camera.Pose.Frame.Origin;
            _ = sight.Unitize();
            return new Vector4((float)sight.X, (float)sight.Y, (float)sight.Z, 1f);
        }).AsMemory().Cast<Vector4, float>().AsMemory2D(pass.Area.Height, 4 * pass.Area.Width);
    }
}
