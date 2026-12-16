using System.Collections.Concurrent;
using System.Drawing;
using System.Text.Json;
using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Geometry;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

[Collection<RenderCollection>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class DeliveryTests(Fixtures fixtures) {
    [Fact]
    public async Task LinearPrintsKeepSceneExposureButSkipImageFormationAndPrintEffects() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputCapture capture = new([new OutputTarget.Exr(OutputDepth.Float32, Alpha: true)],
            new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()), new Stem.Literal(NamePart.Create("Study")), Overwrite: false);
        EffectKind<SceneExposure> exposure = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>());
        Effect posterize = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
        Look.Stack bright = new(Guid.NewGuid(), "Bright", LookPlace.Document, EffectCatalog.Standard.Initial.Applied(
            new EffectEdit.Insert(new Effect<SceneExposure>(Guid.NewGuid(), exposure, new SceneExposure(1f))),
            new EffectEdit.Insert(posterize)).ThrowIfFail());
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, bright], hasStudioFolder: false).ThrowIfFail();
        QueuedRender raw = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Raw") };
        QueuedRender lit = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Light"), Look = Some(bright.Id) };
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Studio.Prints([raw, lit]));
        CameraView camera = await RhinoHost.RunAsync(Studio.Photograph(doc, shots).OnMainThread);
        _ = await RhinoHost.RunAsync(IO.lift(() => doc.Views.ActiveView.ActiveViewport.SetCameraLocations(Point3d.Origin, new Point3d(-8, 16, 5))).OnMainThread);

        Seq<(QueuedRender Print, Fin<Seq<FilePath>> Written)> results = await RhinoHost.RunAsync(
            capture.Delivered(doc, library, None, EffectChain.Empty, shots).OnMainThread);
        FilePath negative = Assert.Single(Assert.Single(results, row => row.Print.Id == raw.Id).Written.ThrowIfFail());
        FilePath positive = Assert.Single(Assert.Single(results, row => row.Print.Id == lit.Id).Written.ThrowIfFail());
        PixelFrame before = await RhinoHost.RunAsync(ImageFile.Read(negative.To()));
        PixelFrame after = await RhinoHost.RunAsync(ImageFile.Read(positive.To()));

        Assert.Equal(new Size(96, 64), before.Window.Size);
        Assert.Equal(before.Window, after.Window);
        Assert.Contains(Enumerable.Range(0, before.Block.Length), index => index % 4 != 3 && before.Block[index] > 0.01f);
        Assert.All(Enumerable.Range(0, before.Block.Length), index => {
            float expected = before.Block[index] * (index % 4 == 3 ? 1f : 2f);
            Assert.Equal(expected, after.Block[index], 0.002f * float.Max(1, float.Abs(expected)));
        });
        FileMetadata metadata = await RhinoHost.RunAsync(ImageFile.Metadata(positive.To()));
        string json = Assert.Single(metadata.Fields.Find(nameof(CameraView)).ToSeq());
        Assert.Equal(camera, JsonSerializer.Deserialize(json, DictionaryCodec.Info<CameraView>()));
    }

    [Fact]
    public async Task LayeredTiffsWithTheSameSuffixKeepDistinctSheetsAndOnlyOmitTheChosenFilmOrStage() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Studio.Prints([QueuedRender.Of(new RenderView.Active())]));
        CameraView view = await RhinoHost.RunAsync(Studio.Photograph(doc, shots).OnMainThread);
        Effect grain = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<FilmGrain>>()).First;
        Effect poster = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(grain), new EffectEdit.Insert(poster)).ThrowIfFail();
        OutputCapture capture = new([
            new OutputTarget.Layered(OutputDepth.Float32) { Mode = LayeredMode.ByEffect }.ToggledLayer(new LayerKey.Effect(grain.Id)),
            new OutputTarget.Layered(OutputDepth.UInt16) { Mode = LayeredMode.ByStage }.ToggledLayer(new LayerKey.Stage(EffectStage.Display)),
            new OutputTarget.Layered(OutputDepth.UInt8) { Mode = LayeredMode.MattesOnly },
        ], new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()), new Stem.Literal(NamePart.Create("Layers")), Overwrite: false);

        Seq<FilePath> files = Assert.Single(await RhinoHost.RunAsync(
            capture.Delivered(doc, LookLibrary.Empty, None, stack, shots).OnMainThread)).Written.ThrowIfFail();
        Assert.Distinct(files);
        Seq<ImageFile.Document> documents = await RhinoHost.RunAsync(files.MapM(static path => ImageFile.Document.Read(path.To())));
        Assert.Equal(Seq(OutputDepth.Float32, OutputDepth.UInt16, OutputDepth.UInt8), documents.Map(static file => file.Depth));
        Assert.All(documents, static file => Assert.Equal(new Size(96, 64), file.Merged.Window.Size));
        Seq<string> films = await RhinoHost.RunAsync(ImageFile.Layers(files[0].To()));
        Assert.Contains(poster.Kind.Name, films);
        Assert.DoesNotContain(grain.Kind.Name, films);
        Seq<ExplodedLayer> stages = await RhinoHost.RunAsync(FileRows.InspectLayers(files[1], view).OnMainThread);
        Assert.Contains(stages, static layer => layer.Key == new LayerKey.Stage(EffectStage.SceneLight));
        Assert.DoesNotContain(stages, static layer => layer.Key == new LayerKey.Stage(EffectStage.Display));
        Seq<ExplodedLayer> mattes = await RhinoHost.RunAsync(FileRows.InspectLayers(files[2], view).OnMainThread);
        Assert.Contains(mattes, static layer => layer.Key is LayerKey.Raw);
        Assert.Contains(mattes, static layer => layer.Key == new LayerKey.Matte(MatteKind.Objects));
        Assert.DoesNotContain(mattes, static layer => layer.Key is LayerKey.Stage or LayerKey.Effect or LayerKey.Beauty);
    }

    [Fact]
    public async Task AMissingPrintDoesNotSuppressLaterFilesOrCountAsWritten() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        QueuedRender missing = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Roof") };
        QueuedRender ready = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Court") };
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Studio.Prints([ready]));
        _ = await RhinoHost.RunAsync(Studio.Photograph(doc, shots).OnMainThread);
        OutputCapture capture = new([new OutputTarget.Png(), new OutputTarget.Jpeg()],
            new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()), new Stem.Literal(NamePart.Create("House")), Overwrite: false);
        ConcurrentQueue<(FilePath Path, long Bytes)> reported = new();

        Seq<(QueuedRender Print, Fin<Seq<FilePath>> Written)> results = await RhinoHost.RunAsync(capture.Delivered(
            doc, LookLibrary.Empty, None, EffectCatalog.Standard.Initial, [missing, ready],
            Some<Func<FilePath, long, IO<Unit>>>((path, bytes) => IO.lift(() => reported.Enqueue((path, bytes))))).OnMainThread);

        Assert.Equal(Seq(missing.Id, ready.Id), results.Map(static row => row.Print.Id));
        Expect.FailedReason(results[0].Written, DarkroomReason.Missing);
        Seq<FilePath> files = results[1].Written.ThrowIfFail();
        Assert.Equal(2, files.Count);
        Assert.Equal(files.Map(static path => (path, new FileInfo(path.To()).Length)).ToArray(), reported.ToArray());
        Assert.All(files, static path => {
            using SKBitmap bitmap = SKBitmap.Decode(path.To());
            Assert.Equal((96, 64), (bitmap.Width, bitmap.Height));
        });
    }

    [Fact]
    public async Task CancellingAfterTheFirstPublishedPrintLeavesItReadableAndNeverStartsTheNextOne() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        QueuedRender first = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Garden") };
        QueuedRender next = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Court") };
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Studio.Prints([first, next]));
        _ = await RhinoHost.RunAsync(Studio.Photograph(doc, shots).OnMainThread);
        OutputCapture capture = new([new OutputTarget.Png()], new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()),
            new Stem.Literal(NamePart.Create("Study")), Overwrite: false);
        ConcurrentQueue<FilePath> written = new();

        Fin<Seq<(QueuedRender Print, Fin<Seq<FilePath>> Written)>> cancelled = await RhinoHost.RunSafeAsync(capture.Delivered(
            doc, LookLibrary.Empty, None, EffectCatalog.Standard.Initial, shots, Some<Func<FilePath, long, IO<Unit>>>((path, _) =>
                IO.lift(() => written.Enqueue(path)).Bind(static _ => IO.fail<Unit>(Errors.Cancelled)))).OnMainThread);

        Assert.True(cancelled.RequireFailure().Is(Errors.Cancelled));
        string path = Assert.Single(Directory.EnumerateFiles(folder.FullName, "*.png"));
        Assert.Equal(path, Assert.Single(written).To());
        Assert.Contains("Garden", Path.GetFileName(path), StringComparison.OrdinalIgnoreCase);
        using SKBitmap print = SKBitmap.Decode(path);
        Assert.Equal((96, 64), (print.Width, print.Height));
    }

    [Fact]
    public async Task DeliveryPublishesOnlyTheMarkedPrintAndItsCompanionsAndAccountsForEveryByte() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        QueuedRender chosen = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Pool") };
        QueuedRender other = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Roof") };
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Studio.Prints([chosen, other]));
        _ = await RhinoHost.RunAsync(Studio.Photograph(doc, shots).OnMainThread);
        OutputCapture capture = new([new OutputTarget.Png()], new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()),
            new Stem.Literal(NamePart.Create("Model")), Overwrite: false) { ExportLut = true, ExportStMap = true };
        DarkroomState room = new(doc, EffectCatalog.Standard.Initial, None, LookLibrary.Empty, new RenderQueue(shots, capture),
            new RunReading(None, false, None, new RenderFindings([])) { Kept = [chosen.Id, other.Id] }, DeliveryReading.Idle,
            new PictureReading(None), new DarkroomView { LeftOut = [other.Id] });

        (DeliveryPlan plan, DeliveryReading report) = await RhinoHost.RunAsync((
            from planned in DeliveryPlan.Of(room)
            from sent in DeliveryReading.Deliver(doc, planned, capture, room.Looks, room.ActiveLook, room.Stack, room.Deliverable)
            from status in DeliveryReading.Of(doc).Read
            select (planned, Assert.Single(status))).OnMainThread);

        Assert.Equal(Seq(chosen.Id), plan.Files.Choose(static file => file.Entry));
        Assert.True(report.Active.IsNone);
        Assert.True(report.Failure.IsNone);
        Assert.True(report.AllWritten(plan));
        Assert.Equal([".cube", ".exr", ".png"], folder.EnumerateFiles().Select(static file => file.Extension).Order(StringComparer.Ordinal).ToArray());
        Assert.Equal(plan.Files.Map(static file => file.Path.To()).Order(), folder.EnumerateFiles().Select(static file => file.FullName).Order());
        Assert.All(plan.Files, file => Assert.Equal(Some(new FileInfo(file.Path.To()).Length), report.Written.Find(file.Path)));
    }

    [Fact]
    public async Task SimultaneousKeepBesideDeliveriesCannotOverwriteEachOtherOrAnEarlierPrint() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Studio.Prints([QueuedRender.Of(new RenderView.Active())]));
        _ = await RhinoHost.RunAsync(Studio.Photograph(doc, shots).OnMainThread);
        OutputCapture capture = new([new OutputTarget.Png()],
            new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()), new Stem.Literal(NamePart.Create("Gate")), Overwrite: false);
        IO<Seq<(QueuedRender Print, Fin<Seq<FilePath>> Written)>> deliver = capture.Delivered(doc, LookLibrary.Empty, None, EffectCatalog.Standard.Initial, shots);
        FilePath prior = Assert.Single(Assert.Single(await RhinoHost.RunAsync(deliver.OnMainThread)).Written.ThrowIfFail());
        byte[] original = await File.ReadAllBytesAsync(prior.To(), TestContext.Current.CancellationToken);

        Seq<(QueuedRender Print, Fin<Seq<FilePath>> Written)>[] pair = await Task.WhenAll(
            RhinoHost.RunAsync(deliver.OnMainThread), RhinoHost.RunAsync(deliver.OnMainThread));

        string[] paths = [prior.To(), .. pair.Select(static rows => Assert.Single(Assert.Single(rows).Written.ThrowIfFail()).To())];
        Assert.Distinct(paths);
        Assert.Equal(paths.Order(), Directory.EnumerateFiles(folder.FullName, "*.png").Order());
        Assert.Equal(original, await File.ReadAllBytesAsync(prior.To(), TestContext.Current.CancellationToken));
    }
}
