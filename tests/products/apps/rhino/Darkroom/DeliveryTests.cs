using System.Drawing;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using CommunityToolkit.HighPerformance;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Output.Proofs;
using Darkroom.Queue;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Rasm.Editing;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Effects.Optics;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Quantization;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using SkiaSharp;
using TinyEXR;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class DeliveryTests(Studio studio, Fixtures fixtures) {
    [Fact]
    public async Task ThePhoneJpegFollowsTheSuppliedGradeAndNeverSubstitutesAnotherMoment() {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, _) = await studio.PhotographAsync(shot);
        Effect<SceneExposure> light = EffectSamples.Entry(SceneExposure.Default);
        EffectChain Grade(float stops) => EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(light with { State = new SceneExposure(stops) })).ThrowIfFail();

        (Option<(string Filename, ReadOnlyMemory<byte> Picture)> low, Option<(string Filename, ReadOnlyMemory<byte> Picture)> missing,
            Option<(string Filename, ReadOnlyMemory<byte> Picture)> high) = await RhinoHost.RunAsync((
            from kept in KeptFrames.At(shot.Id, 0).Map(static found => Assert.Single(found.ToSeq()))
            from lower in KeptFrames.PhonePicture(doc, kept, Grade(-4))
            from next in IO.lift(SequenceNumber.From(1))
            from absent in KeptFrames.PhonePicture(doc, kept with { Moment = next }, Grade(4))
            from higher in KeptFrames.PhonePicture(doc, kept, Grade(4))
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
        Look.Stack bright = new(Guid.NewGuid(), "Bright", LookPlace.Document, EffectCatalog.Standard.Initial.Applied(
            new EffectEdit.Insert(EffectSamples.Entry(new SceneExposure(1f))),
            new EffectEdit.Insert(EffectSamples.Entry(Posterize.Default))).ThrowIfFail());
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, bright], hasStudioFolder: false).ThrowIfFail();
        QueuedRender shot = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Light"), Look = Some(bright.Id) };
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(shot);
        Rectangle window = new(12, 8, 96, 64);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputCapture capture = new([new OutputTarget.Exr(OutputDepth.Float32, Alpha: true)],
            new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()), new Stem.Literal(NamePart.Create("Study")), Overwrite: false);
        Memory2D<float> raw = await RhinoHost.RunAsync((
            from active in Calls.Of(() => doc.Views.ActiveView)
            from moved in IO.lift(() => active.ActiveViewport.SetCameraLocations(Point3d.Origin, new Point3d(-8, 16, 5)))
            from found in KeptFrames.Find(doc, shot.Id, 0, KeptSize.Print)
            from frame in use(IO.lift(found.ToFin(Error.New("Missing negative"))))
            from pixels in frame.Read(Rhino.Render.RenderWindow.StandardChannels.RGBA, Some(window))
            select pixels).OnMainThread);

        (QueuedRender _, Fin<Seq<FilePath>> written) = Assert.Single(await RhinoHost.RunAsync((
            from settings in PlugInSettings.Stored.Read
            from undenoised in PlugInSettings.Stored.Held(settings with { DenoiseCompleted = false })
            from delivered in capture.Delivered(doc, library, None, EffectChain.Empty, [shot])
            select delivered).OnMainThread));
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
        ReaderResult<TinyEXR.Image> loaded = await ExrFile.LoadFromFileAsync(file.To(), cancellationToken: TestContext.Current.CancellationToken);
        Header header = Assert.Single(Assert.IsType<TinyEXR.Image>(loaded.Value).Parts).Header;
        HeaderAttribute pose = Assert.Single(header.Attributes, static field => string.Equals(field.Name, nameof(CameraView), StringComparison.Ordinal));
        CameraView printed = camera.Cropped(window).ThrowIfFail();
        Assert.Equal(printed, JsonSerializer.Deserialize(pose.Data, DictionaryCodec.Info<CameraView>()));

        CameraView custom = camera.In(LengthUnit.FromCustomUnitSystem("Brick module", 0.25d));
        byte[] encoded = JsonSerializer.SerializeToUtf8Bytes(custom, DictionaryCodec.Info<CameraView>());
        Assert.Equal(custom, JsonSerializer.Deserialize(encoded, DictionaryCodec.Info<CameraView>()));

        JsonObject legacy = Assert.IsType<JsonObject>(JsonNode.Parse(pose.Data));
        legacy[nameof(CameraView.Unit)] = new JsonObject();
        Assert.Equal(printed with { Unit = default }, legacy.Deserialize(DictionaryCodec.Info<CameraView>()));
    }

    [Fact]
    public async Task ThreeTiffsInOneDeliveryKeepTheirOwnPrecisionAndSheetSelection() {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, _) = await studio.PhotographAsync(shot);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        Effect<FilmGrain> grain = EffectSamples.Entry(FilmGrain.Default with { Intensity = 0.25f });
        Effect poster = EffectSamples.Entry(Posterize.Default);
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(grain), new EffectEdit.Insert(poster)).ThrowIfFail();
        OutputCapture capture = new([
            new OutputTarget.Layered(OutputDepth.Float32) { Omitted = [new LayerKey.Effect(grain.Id)] },
            new OutputTarget.Layered(OutputDepth.UInt16) { Mode = LayeredMode.ByStage, Omitted = [new LayerKey.Stage(EffectStage.Display)] },
            new OutputTarget.Layered(OutputDepth.UInt8) { Mode = LayeredMode.MattesOnly, Omitted = [new LayerKey.Matte(MatteKind.Materials)] },
        ], new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()), new Stem.Literal(NamePart.Create("Layers")), Overwrite: false);

        OutputCapture complete = capture with {
            Stem = new Stem.Literal(NamePart.Create("Complete")),
            Targets = capture.Targets.Map(static OutputTarget (target) => Assert.IsType<OutputTarget.Layered>(target) with { Omitted = [] }),
        };
        Seq<Seq<ImageFile.Document>> runs = await RhinoHost.RunAsync(Seq(complete, capture).MapM(output =>
            from result in output.Delivered(doc, LookLibrary.Empty, None, stack, [shot])
            let files = Assert.Single(result).Written.ThrowIfFail()
            from distinct in IO.lift(() => Assert.Distinct(files))
            from decoded in files.MapM(static path => ImageFile.Document.Read(path.To()))
            select decoded).OnMainThread);
        Seq<ImageFile.Document> documents = runs[1];
        Assert.Equal(Seq(OutputDepth.Float32, OutputDepth.UInt16, OutputDepth.UInt8), documents.Map(static file => file.Depth));
        Assert.All(documents, static file => Assert.Equal(new Size(96, 64), file.Merged.Window.Size));

        Assert.Contains(poster.Kind.Name, documents[0].Layers.Map(static layer => layer.Name), StringComparer.Ordinal);
        Assert.Contains("Light", documents[1].Layers.Map(static layer => layer.Name), StringComparer.Ordinal);
        Seq<string> mattes = documents[2].Layers.Map(static layer => layer.Name);
        Assert.Equal(["Distance", nameof(MatteKind.Objects), "Render"], mattes.Order(StringComparer.Ordinal), StringComparer.Ordinal);
        string[] excluded = [grain.Kind.Name, "Print", nameof(MatteKind.Materials)];
        Assert.All(documents, (document, index) => {
            Seq<string> original = runs[0][index].Layers.Map(static layer => layer.Name);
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
        OutputCapture capture = new([full, flat], new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()),
            new Stem.Literal(NamePart.Create("Atrium")), Overwrite: false);

        (QueuedRender _, Fin<Seq<FilePath>> written) =
            Assert.Single(await RhinoHost.RunAsync(capture.Delivered(doc, LookLibrary.Empty, None, EffectChain.Empty, [shot]).OnMainThread));
        Seq<FilePath> files = written.ThrowIfFail();
        Seq<string> all = await RhinoHost.RunAsync(ImageFile.Layers(files[0].To()));
        Seq<string> reduced = await RhinoHost.RunAsync(ImageFile.Layers(files[1].To()));

        Assert.NotEmpty(reduced);
        Assert.Single(all, static name => string.Equals(name, nameof(GuideRole.Depth), StringComparison.Ordinal));
        Assert.Equal(all.Where(static name => !string.Equals(name, nameof(GuideRole.Depth), StringComparison.Ordinal)).Order(StringComparer.Ordinal),
            reduced.Order(StringComparer.Ordinal), StringComparer.Ordinal);
        PixelFrame depth = await RhinoHost.RunAsync(ImageFile.Read(files[0].To(), Some(nameof(GuideRole.Depth))));
        Assert.Contains(Enumerable.Range(0, depth.Size.Width * depth.Size.Height), i => depth.Block[i * 4] is > 0f and < float.PositiveInfinity);
    }

    [Fact]
    public async Task InspectingAWrittenTiffOffersTheSavedCameraAndTheWrittenLayers() {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, CameraView camera) = await studio.PhotographAsync(shot);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputCapture capture = new([new OutputTarget.Layered(OutputDepth.UInt16) { Mode = LayeredMode.ByStage }],
            new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()), new Stem.Literal(NamePart.Create("Atrium")), Overwrite: false);
        (QueuedRender _, Fin<Seq<FilePath>> written) =
            Assert.Single(await RhinoHost.RunAsync(capture.Delivered(doc, LookLibrary.Empty, None, EffectCatalog.Standard.Initial, [shot]).OnMainThread));
        FilePath file = Assert.Single(written.ThrowIfFail());
        (Point3d away, Point3d held, Point3d location, FilePath inspectedPath, Seq<string> layers, Option<OutputProof> closed) = await RhinoHost.RunAsync((
            from changed in RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Switch to JPEG",
                queue => queue with { Output = capture with { Targets = [new OutputTarget.Jpeg()] } }))
            from viewport in Calls.Of(() => doc.Views.ActiveView).Map(static active => active.ActiveViewport)
            from orbit in IO.lift(() => viewport.SetCameraLocations(new Point3d(1, 2, 3), new Point3d(-12, 20, 8)))
            let origin = viewport.CameraLocation
            let state = Workspace.Of(doc)
            from before in state.Read
            let views = Workspace.ViewOf(doc)
            from read in atomIO(Option<OutputProof.Read>.None)
            from watching in HostEvent.Of(views.Changed).Within(_ => views.Read.Bind(held => read.SwapIO(_ =>
                held.Head.Bind(static view => view.OutputProof).Bind(static proof => proof is OutputProof.Read done ? Some(done) : None))).Map(unit))
            from opened in RhinoHost.Observed(HostEvent.Of(read).Choose(identity), OutputProof.Open(Assert.Single(before), file))
            from proof in IO.lift(opened.Result)
            let stillAway = viewport.CameraLocation
            from restored in ViewRows.Stand(doc, Assert.Single(proof.Camera.ToSeq()))
            let landed = viewport.CameraLocation
            from released in OutputProof.Close(doc)
            from after in state.Read
            select (origin, stillAway, landed, opened.Path, proof.Sheets.Skip(1).Map(static sheet => sheet.Label), Assert.Single(after).View.OutputProof)).OnMainThread);

        Assert.Equal(file, inspectedPath);
        Assert.Equal(away, held);
        Assert.NotEqual(away, location);
        RhinoHost.PointsClose(camera.Pose.Frame.Origin, location, RhinoMath.SqrtEpsilon);
        string renderLayer = new LayerKey.Raw().Title(EffectChain.Empty, CultureInfo.InvariantCulture);
        Assert.Contains(renderLayer, layers, StringComparer.Ordinal);
        Assert.True(closed.IsNone);
    }

    [Fact]
    public async Task AnUnavailableLookLeavesTheRawFileAndOtherPrintsDeliverable() {
        QueuedRender view = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Entry") };
        QueuedRender other = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Court") };
        (RhinoDoc doc, _) = await studio.PhotographAsync(view, other);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputCapture capture = new([new OutputTarget.Png(), new OutputTarget.Dng()],
            new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()), new Stem.Literal(NamePart.Create("House")), Overwrite: false);
        QueuedRender missing = view with { Look = Some(Guid.NewGuid()) };
        (DeliveryPlan plan, Fin<DeliveryPlan> result, DeliveryReading report) = await RhinoHost.RunAsync((
            from requested in DeliveryPlan.For(doc, capture, LookLibrary.Empty, None, EffectChain.Empty, [missing, other])
            from sent in DeliveryReading.Publish(doc, requested).Try().runFin.As()
            from reports in DeliveryReading.Of(doc).Read
            select (requested, sent, Assert.Single(reports))).OnMainThread);

        Expect.FailedReason(result, FinishingReason.MissingLook);
        PlannedFile refused = Assert.Single(plan.Files, file => file.Entry == Some(view.Id) && file.Target == Some(capture.Targets[0].Recipe));
        Assert.Equal(refused.Destination, Assert.Single(toSeq(report.Refused.Keys)));
        Assert.Equal(toHashSet(plan.Files.Filter(file => file != refused).Map(static file => file.Destination)), toHashSet(Assert.Single(report.Plan.ToSeq()).Files.Filter(static file => file.Receipt.IsSome).Map(static file => file.Destination)));
    }

    [Fact]
    public async Task AMissingMiddlePrintDoesNotSuppressEitherNeighborOrClaimTheirFiles() {
        QueuedRender first = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Entry") };
        QueuedRender missing = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Roof") };
        QueuedRender last = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Court") };
        (RhinoDoc doc, _) = await studio.PhotographAsync(first, last);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderPath root = FolderPath.From(folder.FullName).ThrowIfFail();
        OutputCapture capture = new([new OutputTarget.Png(), new OutputTarget.Jpeg()], new OutputFolder.Absolute(root),
            new Stem.Literal(NamePart.Create("House")), Overwrite: false);

        Seq<(QueuedRender Print, Fin<Seq<FilePath>> Written)> results = await RhinoHost.RunAsync(
            capture.Delivered(doc, LookLibrary.Empty, None, EffectCatalog.Standard.Initial, [first, missing, last]).OnMainThread);

        Assert.Equal(Seq(first.Id, missing.Id, last.Id), results.Map(static row => row.Print.Id));
        Expect.FailedReason(results[1].Written, FinishingReason.Missing);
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
        (RhinoDoc doc, CameraView expected) = await studio.PhotographAsync(chosen, other);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderPath root = FolderPath.From(folder.FullName).ThrowIfFail();
        OutputTarget.Png png = new();
        OutputCapture capture = new([png], new OutputFolder.Absolute(root), new Stem.Literal(NamePart.Create("Model")), Overwrite: false) {
            ExportLut = true, ExportStMap = true,
        };
        Workspace workspace = Studio.Room(doc);
        RenderQueue queue = new([chosen, other], capture);
        StateSource<DeliveryReading> delivery = DeliveryReading.Of(doc);
        (DeliveryPlan plan, DeliveryReading report, Seq<(int Done, int Total)> progress) = await RhinoHost.RunAsync((
            from active in Calls.Of(() => doc.Views.ActiveView)
            from moved in IO.lift(() => active.ActiveViewport.SetCameraLocations(Point3d.Origin, new Point3d(-8, 16, 5)))
            from journal in atomIO(Seq<(int Done, int Total)>())
            from scheduled in RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Prepare both views", _ => queue))
            from graded in StackEffect.Of<GradeEffect>(doc).Write(new Commit<EffectChain>("Apply the grade", _ => workspace.Stack))
            from index in KeptFrames.ReadIndex([chosen.Id, other.Id])
            from planned in DeliveryPlan.Of(workspace with {
                Queue = queue,
                Run = workspace.Run with { Kept = index.Kept },
                View = new WorkspaceView { LeftOut = [other.Id] },
            })
            from watching in HostEvent.Of(delivery.Changed).Within(_ =>
                from read in delivery.Read
                from noted in journal.SwapIO(prior => prior + read.Choose(static state => state.Active))
                select unit)
            from sent in DeliveryReading.Deliver(doc, planned)
            from status in delivery.Read
            select (Plan: planned, Report: Assert.Single(status), Progress: journal.Value)).OnMainThread);

        Assert.Equal(Seq(chosen.Id), plan.Files.Choose(static file => file.Entry));
        Assert.Contains(progress, static step => step.Done is 1 or 2);
        Assert.All(progress, static step => {
            Assert.Equal(3, step.Total);
            Assert.InRange(step.Done, 0, step.Total);
        });
        Assert.Equal(progress.OrderBy(static step => step.Done), progress);
        Assert.True(report.Active.IsNone);
        Assert.True(report.Failure.IsNone);
        Assert.True(report.AllWritten(plan));
        Seq<FilePath> files = await RhinoHost.RunAsync(root.Files([]));
        Assert.Equal(3, files.Count);
        Assert.Equal(toHashSet(files), toHashSet(plan.Files.Map(static file => file.Destination)));
        Seq<PlannedFile> published = Assert.Single(report.Plan.ToSeq()).Files;
        Assert.Equal(toHashSet(files), toHashSet(published.Map(static file => file.Destination)));
        Assert.All(published, static file => Assert.Equal(Some(new FileInfo(file.Destination.To()).Length), file.Receipt.Map(static receipt => receipt.ByteCount)));
        FilePath print = Assert.Single(files, path => path.Extension == png.Extension.ToOption());
        using SKBitmap image = SKBitmap.Decode(print.To());
        Assert.Equal((96, 64), (image.Width, image.Height));
        FilePath table = Assert.Single(files, path => path.Extension == Some(FileExtension.Create(LutFormat.Cube.Extension)));
        ColorTransform grade = await RhinoHost.RunAsync(LutFormat.Read(table.To()));
        Assert.Single(grade.Steps.OfType<ColorTransform.Cube>());
        FilePath map = Assert.Single(files, path => path.Extension == new OutputExport.StMap().Extension);
        ReaderResult<TinyEXR.Image> loaded = await ExrFile.LoadFromFileAsync(map.To(), cancellationToken: TestContext.Current.CancellationToken);
        Header header = Assert.Single(Assert.IsType<TinyEXR.Image>(loaded.Value).Parts).Header;
        Assert.NotEmpty(header.Channels);
        Assert.All(header.Channels, static channel => Assert.Equal(PixelType.Float, channel.PixelType));
        HeaderAttribute pose = Assert.Single(header.Attributes, static field => string.Equals(field.Name, nameof(CameraView), StringComparison.Ordinal));
        Assert.Equal(expected.Cropped(new Rectangle(12, 8, 96, 64)).ThrowIfFail(), JsonSerializer.Deserialize(pose.Data, DictionaryCodec.Info<CameraView>()));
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
        FolderPath root = FolderPath.From(folder.FullName).ThrowIfFail();
        OutputCapture capture = OutputCapture.Default with { Folder = new OutputFolder.Absolute(root), Stem = new Stem.Literal(NamePart.Create("Floor")) };
        Workspace workspace = Studio.Room(doc);
        RenderQueue queue = new([missing, ready], capture);
        (DeliveryPlan plan, Fin<Unit> sent, DeliveryReading report) = await RhinoHost.RunAsync((
            from scheduled in RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Prepare floors", _ => queue))
            from index in KeptFrames.ReadIndex([missing.Id, ready.Id])
            from planned in DeliveryPlan.Of(workspace with { Queue = queue, Run = workspace.Run with { Kept = index.Kept } })
            from lost in KeptFrames.Drop([missing.Id])
            from result in DeliveryReading.Deliver(doc, planned).Try().runFin.As()
            from status in DeliveryReading.Of(doc).Read
            select (planned, result, Assert.Single(status))).OnMainThread);

        Expect.FailedReason(sent, FinishingReason.Missing);
        FilePath refused = Assert.Single(plan.Files, file => file.Entry == Some(missing.Id)).Destination;
        Assert.Equal(refused, Assert.Single(toSeq(report.Refused.Keys)));
        FilePath expected = Assert.Single(plan.Files, file => file.Entry == Some(ready.Id)).Destination;
        Assert.Equal(expected, Assert.Single(await RhinoHost.RunAsync(root.Files([]))));
        Assert.Equal(expected, Assert.Single(Assert.Single(report.Plan.ToSeq()).Files, static file => file.Receipt.IsSome).Destination);
        Assert.False(report.AllWritten(plan));
        Assert.True(report.Active.IsNone);
        Expect.FailedReason(Fin.Fail<Unit>(Assert.Single(report.Failure.ToSeq())), FinishingReason.Missing);
    }

    [Fact]
    public async Task AColorTableOmitsSpatialEffectsAndCreateNewCannotReplaceAnExistingTable() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FilePath file = FilePath.From(await fixtures.PathAsync("Grade.cube")).ThrowIfFail();
        Effect<FilmGrain> grain = EffectSamples.Entry(FilmGrain.Default with { Intensity = 0.25f });
        Effect bloom = EffectSamples.Entry(Bloom.Default) with { On = false };
        Effect light = EffectSamples.Entry(new SceneExposure(1f));
        EffectChain stack = EffectChain.Validated([grain, bloom, light]).ThrowIfFail();
        OutputExport.Lut table = new(OutputExport.Lut.Default.Table with { Size = 5 });

        FilePath reference = FilePath.From(await fixtures.PathAsync("Exposure.cube")).ThrowIfFail();
        Seq<string> omitted = await RhinoHost.RunAsync((
            from excluded in table.OmittedForLut(doc, stack)
            from mixed in table.WriteTo(doc, stack, file, FileWriteMode.CreateNew)
            from alone in IO.lift(EffectChain.Validated([light]))
            from plain in table.WriteTo(doc, alone, reference, FileWriteMode.CreateNew)
            select excluded).OnMainThread);
        Assert.Equal(Seq(grain.Kind.Name), omitted);
        byte[] saved = await File.ReadAllBytesAsync(file.To(), TestContext.Current.CancellationToken);
        ColorTransform read = await RhinoHost.RunAsync(LutFormat.Read(file.To()));
        ColorTransform clean = await RhinoHost.RunAsync(LutFormat.Read(reference.To()));
        ColorTransform.Cube cube = Assert.Single(read.Steps.OfType<ColorTransform.Cube>());
        Assert.Equal(3 * 5 * 5 * 5, cube.Lattice.Data.Length);
        Expect.Close(Assert.Single(clean.Steps.OfType<ColorTransform.Cube>()).Lattice.Data, cube.Lattice.Data, 0f);

        _ = await Expect.FailReasonAsync(table.WriteTo(doc, EffectChain.Empty, file, FileWriteMode.CreateNew).OnMainThread, StorageReason.Taken);
        Assert.Equal(saved, await File.ReadAllBytesAsync(file.To(), TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task ConcurrentKeepBesideWritersKeepBothExposuresAndLeaveTheOccupiedPathUntouched() {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, _) = await studio.PhotographAsync(shot);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderPath root = FolderPath.From(folder.FullName).ThrowIfFail();
        OutputCapture capture = new([new OutputTarget.Exr(OutputDepth.Float32)], new OutputFolder.Absolute(root),
            new Stem.Literal(NamePart.Create("Gate")), Overwrite: false);
        Effect<SceneExposure> light = EffectSamples.Entry(SceneExposure.Default);
        Task<DeliveryPlan> PlanAsync(float stops)
            => RhinoHost.RunAsync(DeliveryPlan.For(doc, capture, LookLibrary.Empty, None,
                EffectChain.Validated([light with { State = new SceneExposure(stops) }]).ThrowIfFail(), [shot]).OnMainThread);
        FilePath prior = Assert.Single((await PlanAsync(0f)).Files).Destination;
        byte[] sentinel = Guid.NewGuid().ToByteArray();
        await File.WriteAllBytesAsync(prior.To(), sentinel, TestContext.Current.CancellationToken);

        DeliveryPlan dimmer = await PlanAsync(-1f);
        DeliveryPlan brighter = await PlanAsync(1f);
        DeliveryPlan[] published = await Fixtures.TogetherAsync(
            () => RhinoHost.RunAsync(DeliveryReading.Publish(doc, dimmer).OnMainThread),
            () => RhinoHost.RunAsync(DeliveryReading.Publish(doc, brighter).OnMainThread));

        FilePath[] pair = [.. published.Select(static plan => Assert.Single(plan.Files).Destination)];
        Assert.Distinct(pair.Prepend(prior));
        Assert.Equal(toHashSet(pair.Prepend(prior)), toHashSet(await RhinoHost.RunAsync(root.Files([]))));
        Assert.Equal(sentinel, await File.ReadAllBytesAsync(prior.To(), TestContext.Current.CancellationToken));
        PixelFrame dim = await RhinoHost.RunAsync(ImageFile.Read(pair[0].To()));
        PixelFrame bright = await RhinoHost.RunAsync(ImageFile.Read(pair[1].To()));
        Assert.Equal(dim.Size, bright.Size);
        Assert.Contains(Enumerable.Range(0, dim.Block.Length), i => i % 4 is not 3 && dim.Block[i] > 0.001f);
        Assert.All(Enumerable.Range(0, dim.Block.Length / 4), i =>
            Expect.Close([4f * dim.Block[i * 4], 4f * dim.Block[i * 4 + 1], 4f * dim.Block[i * 4 + 2]], bright.Block.Slice(i * 4, 3), 0.002f));
    }
}
