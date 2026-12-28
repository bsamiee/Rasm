using System.Drawing;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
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
    private static readonly Size s_picture = new(240, 150);

    [Theory]
    [InlineData(1f)]
    [InlineData(2.2f)]
    public Task TilesShowTheirShareOfAGradientBackground(float gamma)
        => RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from tiles in IO.lift(new PictureTiles(100) { Border = 6 }.Of(s_picture))
            from shown in tiles.MapM(tile => (from settings in use(() => new RenderSettings {
                BackgroundStyle = BackgroundStyle.Gradient, BackgroundColorTop = Color.FromArgb(240, 128, 16), BackgroundColorBottom = Color.FromArgb(16, 32, 200),
            })
                                              from backed in RenderSettingsSource.Edit(new RenderSettingsSource.Detached(settings), RenderJob.Backdrop(tile, s_picture, gamma))
                                              select (tile.Drawn, Top: Linear(settings.BackgroundColorTop, gamma), Bottom: Linear(settings.BackgroundColorBottom, gamma))).Bracket())
            from compared in IO.lift(() => Assert.All(shown, share => Assert.All(shown.Filter(other => other.Drawn.Top <= share.Drawn.Bottom && other.Drawn.Bottom >= share.Drawn.Top), other => {
                int row = int.Max(share.Drawn.Top, other.Drawn.Top);
                Assert.Equal(At(share, row), At(other, row), 0.01f);
            })))
            select unit).OnMainThread);

    private static float Linear(Color color, float gamma) => Color4f.ApplyGamma(new Color4f(color), gamma).R;

    private static float At((Rectangle Drawn, float Top, float Bottom) share, int row)
        => float.Lerp(share.Top, share.Bottom, (float)(row - share.Drawn.Top) / share.Drawn.Height);

    [Fact]
    public Task AWallpaperIsRefusedUnlessTheBackgroundIsTransparent()
        => RhinoHost.RunAsync(RhinoHost.Headless(static _ =>
            from tiles in IO.lift(new PictureTiles(100) { Border = 6 }.Of(s_picture))
            from settings in use(static () => new RenderSettings { BackgroundStyle = BackgroundStyle.WallpaperImage, TransparentBackground = true })
            from accepted in RenderSettingsSource.Edit(new RenderSettingsSource.Detached(settings), RenderJob.Backdrop(tiles[0], s_picture, 1f))
            from shown in IO.lift(() => settings.TransparentBackground = false)
            from refused in RenderSettingsSource.Edit(new RenderSettingsSource.Detached(settings), RenderJob.Backdrop(tiles[0], s_picture, 1f))
                .Map(static _ => false) | @catch(static error => error.Only(RhinoReason.Unsupported), static _ => IO.pure(value: true))
            from held in IO.lift(() => Assert.True(refused))
            select unit).OnMainThread);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AnInterruptedPictureContinuesAtItsMissingTilesAndMatchesOneRenderedWhole() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        CameraView camera = await RhinoHost.RunAsync(new CameraSource.Port(new ViewportTarget.Active()).Read(doc).OnMainThread);
        Atom<int> drawn = Atom(0);
        RenderJob whole = new() { Renderer = new Renderer.Own(Sights(drawn, int.MaxValue)), Camera = Some(camera), Size = Some<RenderSize>(new RenderSize.Fixed(s_picture)) };
        RenderJob cut = whole with { Tiles = Some(new PictureTiles(100) { Border = 6 }) };
        int tiles = cut.Tiles.Bind(static held => held.Of(s_picture).ToOption()).Map(static held => held.Count).IfNone(0);
        FolderPath kept = FolderPath.From(folder.FullName).ThrowIfFail();

        Memory2D<float> expected = await RhinoHost.RunAsync(RhinoHost.Native(whole.Render(doc, Pixels)));
        ignore(drawn.Swap(static _ => 0));
        await Expect.FailReasonAsync(RhinoHost.Native((cut with { Renderer = new Renderer.Own(Sights(drawn, 2)) }).Render(doc, Pixels, kept)), RhinoReason.Unfinished);
        Memory2D<float> joined = await RhinoHost.RunAsync(RhinoHost.Native(cut.Render(doc, Pixels, kept)));

        Assert.Equal(tiles + 1, drawn.Value);
        Assert.Equal((expected.Width, expected.Height), (joined.Width, joined.Height));
        Assert.All(Enumerable.Range(0, expected.Height), row => Expect.Close(expected.Span.GetRowSpan(row), joined.Span.GetRowSpan(row), 1e-5f));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AQueueReusesTheTilesOfAnInterruptedFrameAndRemovesThemOnceItIsSaved() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FolderPath kept = FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();
        FolderPath saved = FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();
        RenderQueue queue = RenderQueue.In(FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail());
        CameraView camera = await RhinoHost.RunAsync(new CameraSource.Port(new ViewportTarget.Active()).Read(doc).OnMainThread);
        Atom<int> drawn = Atom(0);
        PictureTiles tiles = new(100) { Border = 6 };
        int count = tiles.Of(s_picture).ThrowIfFail().Count;
        IO<QueueReading> Run(int limit) {
            RenderProgram<int, int> program = new("Tiles", 1, DictionaryCodec.Info<int>(), DictionaryCodec.Info<int>(), (_, _) => IO.pure(new JobPlan(new RenderJob {
                Renderer = new Renderer.Own(Sights(drawn, limit)), Camera = Some(camera), Size = Some<RenderSize>(new RenderSize.Fixed(s_picture)), Tiles = Some(tiles),
            }, new FileOutput(new OutputFolder.Absolute(saved), Stem.Validated("tiled").ThrowIfFail()), static (_, view) =>
                IO.pure(Seq(new FrameSave.Encoded(FileExtension.Create(".raw"), static (frame, stream) => frame.Size.Bind(size => IO.lift(() => stream.WriteByte((byte)size.Width)))).Staged(view.Frame))))));
            RenderWorker worker = new(queue, [program]) { Clock = TimeProvider.System, Failure = new JobFailure.Skip(), Tiles = Some(kept), Open = _ => new DocumentSource.Live(doc) };
            return from held in queue.Read(program)
                   from sent in held.Jobs.IsEmpty ? IO.lift(program.Job("tiled", 1, 0)).Bind(job => queue.Submit(doc, job)).Map(unit) : held.Jobs.IterM(job => queue.Resume(job.Id).Map(unit))
                   from ran in RhinoHost.Native(worker.Run)
                   from reading in queue.Read(program)
                   select reading;
        }

        Assert.IsType<JobState.Failed>(Assert.Single((await RhinoHost.RunAsync(Run(2))).Jobs).State);
        int left = Directory.GetFiles(kept.To(), "*", SearchOption.AllDirectories).Length;
        QueuedJob done = Assert.Single((await RhinoHost.RunAsync(Run(int.MaxValue))).Jobs);

        Assert.Equal(2, left);
        Assert.Equal(count + 1, drawn.Value);
        Assert.Equal((typeof(JobState.Finished), 1), (done.State.GetType(), done.Saved));
        Assert.Empty(Directory.EnumerateFileSystemEntries(kept.To()));
        Assert.Equal((byte)s_picture.Width, Assert.Single(await File.ReadAllBytesAsync(Assert.Single(Directory.GetFiles(saved.To(), "*.raw")), TestContext.Current.CancellationToken)));
    }

    private static IO<Memory2D<float>> Pixels(RenderedView view) => view.Frame.Read(RenderWindow.StandardChannels.RGBA);

    private static RenderEngine Sights(Atom<int> drawn, int limit)
        => new(new LocalizeStringPair(nameof(Sights), nameof(Sights)), [], TimeProvider.System, start => IO.pure(new RenderWork(pass =>
            from count in drawn.SwapIO(static held => held + 1)
            from allowed in IO.lift(Fault.Unless(count <= limit, RhinoReason.Declined, count))
            from written in start.Frame.Write(RenderWindow.StandardChannels.RGBA, pass.Area, Sight(pass))
            select (PassOutcome)new PassOutcome.Converged())));

    private static float[,] Sight(RenderPass pass) {
        Rectangle3d sheet = pass.Camera.SheetAt(1d);
        float[,] pixels = new float[pass.Area.Height, 4 * pass.Area.Width];
        toSeq(Range(0, pass.Area.Height)).Iter(row => toSeq(Range(0, pass.Area.Width)).Iter(column => {
            Vector3d sight = sheet.PointAt((pass.Area.X + column + 0.5d) / pass.Camera.Pixels.Width, 1d - (pass.Area.Y + row + 0.5d) / pass.Camera.Pixels.Height)
                - pass.Camera.Pose.Frame.Origin;
            ignore(sight.Unitize());
            (pixels[row, 4 * column], pixels[row, 4 * column + 1], pixels[row, 4 * column + 2], pixels[row, 4 * column + 3])
                = ((float)sight.X, (float)sight.Y, (float)sight.Z, 1f);
        }));
        return pixels;
    }
}
