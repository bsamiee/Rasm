using System.Drawing;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Interfaces;
using Rhino;
using SkiaSharp;
using TinyEXR;
using Xunit;

namespace Darkroom.Tests;

[Collection<Renders>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class DeliveryTests(Studio studio, Fixtures fixtures) {
    [Fact]
    public async Task ThePhoneJpegFollowsTheSuppliedGradeAndNeverSubstitutesAnotherMoment() {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, _) = await studio.PhotographAsync(shot);
        EffectKind<SceneExposure> kind = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>());
        Guid film = Guid.NewGuid();
        EffectChain Grade(float stops)
            => EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(new Effect<SceneExposure>(film, kind, new SceneExposure(stops)))).ThrowIfFail();

        (Option<(string Filename, ReadOnlyMemory<byte> Picture)> low, Option<(string Filename, ReadOnlyMemory<byte> Picture)> missing,
            Option<(string Filename, ReadOnlyMemory<byte> Picture)> high) = await RhinoHost.RunAsync((
            from lower in KeptFrames.PhonePicture(doc, shot, Grade(-4))
            from absent in KeptFrames.PhonePicture(doc, shot, Grade(4), moment: 1)
            from higher in KeptFrames.PhonePicture(doc, shot, Grade(4))
            select (lower, absent, higher)).OnMainThread);

        Assert.True(missing.IsNone);
        using SKData bytes = SKData.CreateCopy(Assert.Single(high.ToSeq()).Picture.Span);
        using SKCodec codec = SKCodec.Create(bytes);
        Assert.Equal(SKEncodedImageFormat.Jpeg, codec.EncodedFormat);
        using SKBitmap bright = SKBitmap.Decode(codec);
        using SKBitmap dark = SKBitmap.Decode(Assert.Single(low.ToSeq()).Picture.Span);
        Assert.Equal((dark.Width, dark.Height), (bright.Width, bright.Height));
        Assert.True(bright.Pixels.Average(static c => c.Green) > dark.Pixels.Average(static c => c.Green));
    }

    [Fact]
    public async Task TheAssignedStopDoublesLinearLightInsideThePrintWindowWithoutBakingTheDisplayGrade() {
        EffectKind<SceneExposure> exposure = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>());
        Effect posterize = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
        Look.Stack bright = new(Guid.NewGuid(), "Bright", LookPlace.Document, EffectCatalog.Standard.Initial.Applied(
            new EffectEdit.Insert(new Effect<SceneExposure>(Guid.NewGuid(), exposure, new SceneExposure(1f))),
            new EffectEdit.Insert(posterize)).ThrowIfFail());
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, bright], hasStudioFolder: false).ThrowIfFail();
        QueuedRender shot = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Light"), Look = Some(bright.Id) };
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(shot);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputCapture capture = new([new OutputTarget.Exr(OutputDepth.Float32, Alpha: true)],
            new OutputFolder.Absolute(FolderPath.Create(folder.FullName)), new Stem.Literal(NamePart.Create("Study")), Overwrite: false);
        Memory2D<float> raw = await RhinoHost.RunAsync((
            from moved in IO.lift(() => doc.Views.ActiveView.ActiveViewport.SetCameraLocations(Point3d.Origin, new Point3d(-8, 16, 5)))
            from found in KeptFrames.Find(doc, shot.Id, 0, KeptSize.Print)
            from frame in use(IO.lift(found.ToFin(Error.New("Missing negative"))))
            from pixels in frame.Read(Rhino.Render.RenderWindow.StandardChannels.RGBA, Some(new Rectangle(12, 8, 96, 64)))
            select pixels).Bracket().OnMainThread);

        (QueuedRender _, Fin<Seq<FilePath>> written) =
            Assert.Single(await RhinoHost.RunAsync(capture.Delivered(doc, library, None, EffectChain.Empty, [shot]).OnMainThread));
        FilePath file = Assert.Single(written.ThrowIfFail());
        Assert.Equal(ExrResult.Success, Exr.LoadEXR(file.To(), out float[] rgba, out int width, out int height));
        Assert.Equal((96, 64), (width, height));
        Assert.Equal((width * 4, height), (raw.Width, raw.Height));
        Assert.Contains(Enumerable.Range(0, raw.Width * raw.Height), i => i % 4 is not 3 && raw.Span[i / raw.Width, i % raw.Width] > 0.01f);
        Assert.All(Enumerable.Range(0, raw.Height), y => {
            ReadOnlySpan<float> row = raw.Span.GetRowSpan(y);
            float[] expected = [.. row.ToArray().Select(static (value, lane) => lane % 4 is 3 ? value : value * 2f)];
            Expect.Close(expected, rgba.AsSpan(y * row.Length, row.Length), 0.002f);
        });
        Header header = Assert.Single(Assert.IsType<TinyEXR.Image>((await ExrFile.LoadFromFileAsync(file.To(), TestContext.Current.CancellationToken)).Value).Parts).Header;
        HeaderAttribute pose = Assert.Single(header.Attributes, static field => string.Equals(field.Name, nameof(CameraView), StringComparison.Ordinal));
        Assert.Equal(camera, JsonSerializer.Deserialize(pose.Data, DictionaryCodec.Info<CameraView>()));
    }

    [Fact]
    public async Task ThreeTiffsInOneDeliveryKeepTheirOwnPrecisionAndSheetSelection() {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, _) = await studio.PhotographAsync(shot);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        Effect<FilmGrain> grain = new(Guid.NewGuid(), Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<FilmGrain>>()),
            FilmGrain.Default with { Intensity = 0.25f });
        Effect poster = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(grain), new EffectEdit.Insert(poster)).ThrowIfFail();
        OutputCapture capture = new([
            new OutputTarget.Layered(OutputDepth.Float32) { Omitted = [new LayerKey.Effect(grain.Id)] },
            new OutputTarget.Layered(OutputDepth.UInt16) { Mode = LayeredMode.ByStage, Omitted = [new LayerKey.Stage(EffectStage.Display)] },
            new OutputTarget.Layered(OutputDepth.UInt8) { Mode = LayeredMode.MattesOnly, Omitted = [new LayerKey.Matte(MatteKind.Materials)] },
        ], new OutputFolder.Absolute(FolderPath.Create(folder.FullName)), new Stem.Literal(NamePart.Create("Layers")), Overwrite: false);

        OutputCapture complete = capture with {
            Stem = new Stem.Literal(NamePart.Create("Complete")),
            Targets = [new OutputTarget.Layered(OutputDepth.Float32),
                new OutputTarget.Layered(OutputDepth.UInt16) { Mode = LayeredMode.ByStage },
                new OutputTarget.Layered(OutputDepth.UInt8) { Mode = LayeredMode.MattesOnly }],
        };
        (QueuedRender _, Fin<Seq<FilePath>> referenced) = Assert.Single(await RhinoHost.RunAsync(complete.Delivered(doc, LookLibrary.Empty, None, stack, [shot]).OnMainThread));
        Seq<ImageFile.Document> before = await RhinoHost.RunAsync(referenced.ThrowIfFail().MapM(static path => ImageFile.Document.Read(path.To())));
        (QueuedRender _, Fin<Seq<FilePath>> written) =
            Assert.Single(await RhinoHost.RunAsync(capture.Delivered(doc, LookLibrary.Empty, None, stack, [shot]).OnMainThread));
        Seq<FilePath> files = written.ThrowIfFail();
        Assert.Distinct(files);
        Seq<ImageFile.Document> documents = await RhinoHost.RunAsync(files.MapM(static path => ImageFile.Document.Read(path.To())));
        Assert.Equal(Seq(OutputDepth.Float32, OutputDepth.UInt16, OutputDepth.UInt8), documents.Map(static file => file.Depth));
        Assert.All(documents, static file => Assert.Equal(new Size(96, 64), file.Merged.Window.Size));

        Seq<string> films = documents[0].Layers.Map(static layer => layer.Name);
        Assert.Contains(poster.Kind.Name, films, StringComparer.Ordinal);
        Assert.Contains("Light", documents[1].Layers.Map(static layer => layer.Name), StringComparer.Ordinal);
        Seq<string> mattes = documents[2].Layers.Map(static layer => layer.Name);
        Assert.Equal(["Distance", nameof(MatteKind.Objects), "Render"], mattes.Order(StringComparer.Ordinal), StringComparer.Ordinal);
        string[] excluded = [grain.Kind.Name, "Print", nameof(MatteKind.Materials)];
        Assert.All(documents, (document, index) => {
            Seq<string> original = before[index].Layers.Map(static layer => layer.Name);
            Assert.Single(original, name => string.Equals(name, excluded[index], StringComparison.Ordinal));
            Assert.Equal(original.Filter(name => !string.Equals(name, excluded[index], StringComparison.Ordinal)), document.Layers.Map(static layer => layer.Name));
        });
    }

    [Fact]
    public async Task OmittingDepthFromOneMultipartExrLeavesTheSiblingFilesDepthReadable() {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, _) = await studio.PhotographAsync(shot);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputTarget.Exr full = new(OutputDepth.Float32) { Reader = Some(LayerReader.Blender) };
        OutputTarget.Exr flat = full with { Omitted = [new LayerKey.Channel(GuideRole.Depth.Channel)] };
        OutputCapture capture = new([full, flat], new OutputFolder.Absolute(FolderPath.Create(folder.FullName)),
            new Stem.Literal(NamePart.Create("Atrium")), Overwrite: false);

        (QueuedRender _, Fin<Seq<FilePath>> written) =
            Assert.Single(await RhinoHost.RunAsync(capture.Delivered(doc, LookLibrary.Empty, None, EffectChain.Empty, [shot]).OnMainThread));
        Seq<FilePath> files = written.ThrowIfFail();
        Seq<string> all = await RhinoHost.RunAsync(ImageFile.Layers(files[0].To()));
        Seq<string> reduced = await RhinoHost.RunAsync(ImageFile.Layers(files[1].To()));

        Assert.NotEmpty(reduced);
        Assert.Equal([nameof(GuideRole.Depth)], all.Except(reduced, StringComparer.Ordinal), StringComparer.Ordinal);
        Assert.Empty(reduced.Except(all, StringComparer.Ordinal));
        PixelFrame depth = await RhinoHost.RunAsync(ImageFile.Read(files[0].To(), Some(nameof(GuideRole.Depth))));
        Assert.Contains(Enumerable.Range(0, depth.Size.Width * depth.Size.Height), i => depth.Block[i * 4] is > 0f and < float.PositiveInfinity);
    }

    [Fact]
    public async Task InspectingAWrittenTiffUsesItsOwnCameraAndLayersAndASecondClickClosesIt() {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(shot);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputCapture capture = new([new OutputTarget.Layered(OutputDepth.UInt16) { Mode = LayeredMode.ByStage }],
            new OutputFolder.Absolute(FolderPath.Create(folder.FullName)), new Stem.Literal(NamePart.Create("Atrium")), Overwrite: false);
        (QueuedRender _, Fin<Seq<FilePath>> written) =
            Assert.Single(await RhinoHost.RunAsync(capture.Delivered(doc, LookLibrary.Empty, None, EffectCatalog.Standard.Initial, [shot]).OnMainThread));
        FilePath file = Assert.Single(written.ThrowIfFail());
        ImageFile.Document disk = await RhinoHost.RunAsync(ImageFile.Document.Read(file.To()));
        (Point3d away, Point3d location, Seq<string> labels, Option<FilePath> inspecting, Option<FilePath> closed) = await RhinoHost.RunAsync((
            from changed in RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Switch to JPEG",
                queue => queue with { Output = capture with { Targets = [new OutputTarget.Jpeg()] } }))
            from viewport in IO.lift(() => doc.Views.ActiveView.ActiveViewport)
            from orbit in IO.lift(() => viewport.SetCameraLocations(new Point3d(1, 2, 3), new Point3d(-12, 20, 8)))
            let origin = viewport.CameraLocation
            let state = DarkroomState.Of(doc)
            from before in state.Read
            from inspected in FileRows.Inspect(Assert.Single(before), file)
            from during in state.Read
            let opened = Assert.Single(during)
            let sheets = Assert.Single(FileRows.Exploded.Rows.OfType<Items<DarkroomState, string>>(), row => row.Shown(opened))
            let captions = Assert.Single(sheets.Member.Read(opened).ToSeq()).Strict()
            let landed = viewport.CameraLocation
            from released in FileRows.Inspect(opened, file)
            from after in state.Read
            select (origin, landed, captions, opened.View.Inspecting, Assert.Single(after).View.Inspecting)).Bracket().OnMainThread);

        Assert.Equal(Some(file), inspecting);
        Assert.NotEqual(away, location);
        RhinoHost.PointsClose(camera.Pose.Frame.Origin, location, RhinoMath.SqrtEpsilon);
        Assert.NotEmpty(disk.Layers);
        Assert.Equal(disk.Layers.Map(static layer => layer.Name).Order(StringComparer.Ordinal), labels.Order(StringComparer.Ordinal));
        Assert.True(closed.IsNone);
    }

    [Fact]
    public async Task AMissingMiddlePrintDoesNotSuppressEitherNeighborOrClaimTheirFiles() {
        QueuedRender first = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Entry") };
        QueuedRender missing = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Roof") };
        QueuedRender last = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Court") };
        (RhinoDoc doc, _) = await studio.PhotographAsync(first, last);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderPath root = FolderPath.Create(folder.FullName);
        OutputCapture capture = new([new OutputTarget.Png(), new OutputTarget.Jpeg()], new OutputFolder.Absolute(root),
            new Stem.Literal(NamePart.Create("House")), Overwrite: false);

        Seq<(QueuedRender Print, Fin<Seq<FilePath>> Written)> results = await RhinoHost.RunAsync(
            capture.Delivered(doc, LookLibrary.Empty, None, EffectCatalog.Standard.Initial, [first, missing, last]).OnMainThread);

        Assert.Equal(Seq(first.Id, missing.Id, last.Id), results.Map(static row => row.Print.Id));
        Expect.FailedReason(results[1].Written, DarkroomReason.Missing);
        Seq<FilePath> files = results[0].Written.ThrowIfFail() + results[2].Written.ThrowIfFail();
        Assert.Equal(4, files.Count);
        Assert.Distinct(files);
        Assert.Equal(toHashSet(files), toHashSet(await RhinoHost.RunAsync(root.Files([]))));
        Assert.All(files, static path => {
            using SKBitmap bitmap = SKBitmap.Decode(path.To());
            Assert.Equal((96, 64), (bitmap.Width, bitmap.Height));
        });
    }

    [Fact]
    public async Task DeliveryReportsProgressForTheMarkedPrintAndBothReadableCompanionsOnly() {
        QueuedRender chosen = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Pool") };
        QueuedRender other = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Roof") };
        (RhinoDoc doc, _) = await studio.PhotographAsync(chosen, other);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderPath root = FolderPath.Create(folder.FullName);
        OutputTarget.Png png = new();
        OutputCapture capture = new([png], new OutputFolder.Absolute(root), new Stem.Literal(NamePart.Create("Model")), Overwrite: false) {
            ExportLut = true, ExportStMap = true,
        };
        DarkroomState room = Studio.Room(doc);
        RenderQueue queue = new([chosen, other], capture);
        StateSource<DeliveryReading> delivery = DeliveryReading.Of(doc);
        (DeliveryPlan plan, DeliveryReading report, Seq<(int Done, int Total)> progress) = await RhinoHost.RunAsync((
            from journal in atomIO(Seq<(int Done, int Total)>())
            from scheduled in RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Prepare both views", _ => queue))
            from graded in StackEffect.Of<DarkroomEffect>(doc).Write(new Commit<EffectChain>("Apply the grade", _ => room.Stack))
            from planned in DeliveryPlan.Of(room with {
                Queue = queue,
                Run = room.Run with { Kept = [chosen.Id, other.Id] },
                View = new DarkroomView { LeftOut = [other.Id] },
            })
            from watching in HostEvent.Of(delivery.Changed).Within(_ =>
                from read in delivery.Read
                from noted in journal.SwapIO(prior => prior + read.Choose(static state => state.Active))
                select unit)
            from sent in DeliveryReading.Deliver(doc, planned)
            from status in delivery.Read
            select (Plan: planned, Report: Assert.Single(status), Progress: journal.Value)).Bracket().OnMainThread);

        Assert.Equal(Seq(chosen.Id), plan.Files.Choose(static file => file.Entry));
        Assert.Equal(plan.Files.Sum(static file => file.EstimatedBytes), plan.TotalBytes);
        Assert.Contains(progress, static step => step is { Done: > 0 and < 3, Total: 3 });
        Assert.Equal(progress.OrderBy(static step => step.Done), progress);
        Assert.True(report.Active.IsNone);
        Assert.True(report.Failure.IsNone);
        Assert.True(report.AllWritten(plan));
        Seq<FilePath> files = await RhinoHost.RunAsync(root.Files([]));
        Assert.Equal(3, files.Count);
        Assert.Equal(toHashSet(files), toHashSet(plan.Files.Map(static file => file.Destination)));
        Assert.Equal(toHashSet(files), toHashSet(report.Written.Keys));
        Assert.All(files, path => Assert.Equal(Some(new FileInfo(path.To()).Length), report.Written.Find(path)));
        FilePath print = Assert.Single(files, path => path.Extension == Some(png.Extension));
        using SKBitmap image = SKBitmap.Decode(print.To());
        Assert.Equal((96, 64), (image.Width, image.Height));
        FilePath table = Assert.Single(files, path => path.Extension == Some(FileExtension.Create(LutFormat.Cube.Extension)));
        ColorTransform grade = await RhinoHost.RunAsync(LutFormat.Read(table.To()));
        Assert.Single(grade.Steps.OfType<ColorTransform.Cube>());
        FilePath map = Assert.Single(files, path => path.Extension == new OutputExport.StMap().Extension);
        Header header = Assert.Single(Assert.IsType<TinyEXR.Image>((await ExrFile.LoadFromFileAsync(map.To(), TestContext.Current.CancellationToken)).Value).Parts).Header;
        Assert.All(header.Channels, static channel => Assert.Equal(PixelType.Float, channel.PixelType));
        CameraView expected = await RhinoHost.RunAsync(new CameraSource.Rendered().Read(doc).OnMainThread);
        HeaderAttribute pose = Assert.Single(header.Attributes, static field => string.Equals(field.Name, nameof(CameraView), StringComparison.Ordinal));
        Assert.Equal(expected, JsonSerializer.Deserialize(pose.Data, DictionaryCodec.Info<CameraView>()));
        PixelFrame coordinates = await RhinoHost.RunAsync(ImageFile.Read(map.To()));
        int middle = coordinates.Size.Height / 2;
        Assert.True(coordinates.View.Span[middle, 0].X < coordinates.View.Span[middle, coordinates.Size.Width - 1].X);
    }

    [Fact]
    public async Task APrintLostAfterPlanningLeavesTheOtherFileWrittenAndTheDeliveryIncomplete() {
        QueuedRender missing = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Upper") };
        QueuedRender ready = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Lower") };
        (RhinoDoc doc, _) = await studio.PhotographAsync(missing, ready);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderPath root = FolderPath.Create(folder.FullName);
        OutputCapture capture = OutputCapture.Default with { Folder = new OutputFolder.Absolute(root), Stem = new Stem.Literal(NamePart.Create("Floor")) };
        DarkroomState room = Studio.Room(doc);
        RenderQueue queue = new([missing, ready], capture);
        DeliveryPlan plan = await RhinoHost.RunAsync((
            from scheduled in RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Prepare floors", _ => queue))
            from planned in DeliveryPlan.Of(room with { Queue = queue, Run = room.Run with { Kept = [missing.Id, ready.Id] } })
            from lost in KeptFrames.Drop([missing.Id])
            select planned).OnMainThread);

        _ = await RhinoHost.RunSafeAsync(DeliveryReading.Deliver(doc, plan).OnMainThread);
        DeliveryReading report = Assert.Single(await RhinoHost.RunAsync(DeliveryReading.Of(doc).Read.OnMainThread));

        FilePath expected = Assert.Single(plan.Files, file => file.Entry == Some(ready.Id)).Destination;
        Assert.Equal(expected, Assert.Single(await RhinoHost.RunAsync(root.Files([]))));
        Assert.Equal(expected, Assert.Single(toSeq(report.Written.Keys)));
        Assert.False(report.AllWritten(plan));
        Assert.True(report.Active.IsNone);
        Expect.FailedReason(Fin.Fail<Unit>(Assert.Single(report.Failure.ToSeq())), DarkroomReason.Missing);
    }

    [Fact]
    public async Task AColorTableOmitsSpatialEffectsAndCreateNewCannotReplaceAnExistingTable() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FilePath file = FilePath.Create(await fixtures.PathAsync("Grade.cube"));
        Effect<FilmGrain> grain = new(Guid.NewGuid(), Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<FilmGrain>>()),
            FilmGrain.Default with { Intensity = 0.25f });
        Effect bloom = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Bloom>>()).First with { On = false };
        EffectKind<SceneExposure> exposure = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>());
        EffectChain stack = EffectChain.Validated([grain, bloom, new Effect<SceneExposure>(Guid.NewGuid(), exposure, new SceneExposure(1f))]).ThrowIfFail();
        OutputExport.Lut table = new(new EffectLut(Size: 5));

        Seq<string> omitted = await RhinoHost.RunAsync(table.OmittedForLut(doc, stack).OnMainThread);
        Assert.Equal(Seq(grain.Kind.Name), omitted);
        _ = await RhinoHost.RunAsync(table.WriteTo(doc, stack, file, FileWriteMode.CreateNew).OnMainThread);
        byte[] saved = await File.ReadAllBytesAsync(file.To(), TestContext.Current.CancellationToken);
        ColorTransform read = await RhinoHost.RunAsync(LutFormat.Read(file.To()));
        Assert.Equal(3 * 5 * 5 * 5, Assert.Single(read.Steps.OfType<ColorTransform.Cube>()).Lattice.Data.Length);

        _ = await Expect.FailReasonAsync(table.WriteTo(doc, EffectChain.Empty, file, FileWriteMode.CreateNew).OnMainThread, DataReason.Taken);
        Assert.Equal(saved, await File.ReadAllBytesAsync(file.To(), TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task ConcurrentKeepBesideWritersKeepBothExposuresAndLeaveTheOccupiedPathUntouched() {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, _) = await studio.PhotographAsync(shot);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderPath root = FolderPath.Create(folder.FullName);
        OutputCapture capture = new([new OutputTarget.Exr(OutputDepth.Float32)], new OutputFolder.Absolute(root),
            new Stem.Literal(NamePart.Create("Gate")), Overwrite: false);
        EffectKind<SceneExposure> exposure = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>());
        async Task<FilePath> DeliverAsync(float stops) {
            EffectChain stack = EffectChain.Validated([new Effect<SceneExposure>(Guid.NewGuid(), exposure, new SceneExposure(stops))]).ThrowIfFail();
            Seq<(QueuedRender Print, Fin<Seq<FilePath>> Written)> rows = await RhinoHost.RunAsync(capture.Delivered(doc, LookLibrary.Empty, None, stack, [shot]).OnMainThread);
            return Assert.Single(Assert.Single(rows).Written.ThrowIfFail());
        }

        FilePath prior = await DeliverAsync(0f);
        byte[] sentinel = Guid.NewGuid().ToByteArray();
        await File.WriteAllBytesAsync(prior.To(), sentinel, TestContext.Current.CancellationToken);

        FilePath[] pair = await Fixtures.TogetherAsync(() => DeliverAsync(-1f), () => DeliverAsync(1f));

        Assert.Distinct(pair.Prepend(prior));
        Assert.Equal(toHashSet(pair.Prepend(prior)), toHashSet(await RhinoHost.RunAsync(root.Files([]))));
        Assert.Equal(sentinel, await File.ReadAllBytesAsync(prior.To(), TestContext.Current.CancellationToken));
        PixelFrame dim = await RhinoHost.RunAsync(ImageFile.Read(pair[0].To()));
        PixelFrame bright = await RhinoHost.RunAsync(ImageFile.Read(pair[1].To()));
        Assert.Contains(Enumerable.Range(0, dim.Block.Length), i => i % 4 is not 3 && dim.Block[i] > 0.001f);
        Assert.All(Enumerable.Range(0, dim.Block.Length / 4), i =>
            Expect.Close([4f * dim.Block[i * 4], 4f * dim.Block[i * 4 + 1], 4f * dim.Block[i * 4 + 2]], bright.Block.Slice(i * 4, 3), 0.002f));
    }
}
