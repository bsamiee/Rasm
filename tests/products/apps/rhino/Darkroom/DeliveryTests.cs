using System.Numerics;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Output.Proofs;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Film;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.PostEffects;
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
    private static IO<Unit> Orbited(RhinoDoc doc, Point3d eye)
        => Calls.Of(() => doc.Views.ActiveView).Bind(active => IO.lift(() => active.ActiveViewport.SetCameraLocations(Point3d.Origin, eye)));

    private static IO<DeliveryPlan> Planned(RhinoDoc doc, OutputCapture capture, LookLibrary looks, EffectChain stack, params Seq<QueuedRender> shots)
        => DeliveryRequest.Of(doc, capture, looks, None, stack, shots).Bind(static request => DeliveryPlan.Of(request));

    private static IO<Seq<FilePath>> Written(RhinoDoc doc, OutputCapture capture, LookLibrary looks, EffectChain stack, QueuedRender shot)
        => Planned(doc, capture, looks, stack, shot).Bind(plan => DeliveryReading.Publish(doc, plan)).Map(static published => published.Files.Map(static file => file.Destination));

    private static async Task<Header> HeaderAsync(FilePath file)
        => Assert.Single(Assert.IsType<Image>((await ExrFile.LoadFromFileAsync(file.To(), cancellationToken: TestContext.Current.CancellationToken)).Value).Parts).Header;

    private static CameraView? Viewed(Header header)
        => JsonSerializer.Deserialize(Assert.Single(header.Attributes, static field => string.Equals(field.Name, nameof(CameraView), StringComparison.Ordinal)).Data,
            RhinoJson.Info<CameraView>());

    // --- [PICTURES]

    [Fact]
    public async Task ThePhoneJpegFollowsTheSuppliedGradeAndNeverSubstitutesAnotherMoment() {
        (RhinoDoc doc, _, Seq<KeptGeneration> kept) = await studio.PhotographAsync(Studio.Shot("Pool"));
        Effect<SceneExposure> light = EffectSamples.Entry(SceneExposure.Default);

        Seq<Option<PushAttachment>> sent = await RhinoHost.RunAsync(Seq((Stops: -4f, Moment: 0), (Stops: 4f, Moment: 0), (Stops: 4f, Moment: 1)).MapM(asked =>
            from number in IO.lift(SequenceNumber.From(asked.Moment))
            from grade in IO.lift(EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(light with { State = new SceneExposure(asked.Stops) })))
            from picture in KeptFrames.PhonePicture(doc, kept[0] with { Moment = number }, grade)
            select picture).OnMainThread);

        (double dark, SKSizeI small) = Read(sent[0]);
        (double bright, SKSizeI large) = Read(sent[1]);
        Assert.True(bright > dark);
        Assert.Equal(small, large);
        Assert.True(sent[2].IsNone);

        static (double Green, SKSizeI Size) Read(Option<PushAttachment> picture) {
            using SKData bytes = SKData.CreateCopy(Assert.Single(picture.ToSeq()).Content.Span);
            using SKCodec codec = SKCodec.Create(bytes);
            Assert.Equal(SKEncodedImageFormat.Jpeg, codec.EncodedFormat);
            using SKBitmap bitmap = SKBitmap.Decode(codec);
            return (bitmap.Pixels.Average(static color => color.Green), bitmap.Info.Size);
        }
    }

    [Fact]
    public async Task TheAssignedStopDoublesLinearLightInsideThePrintWindowWithoutBakingTheDisplayGrade() {
        Look.Stack bright = new(Guid.NewGuid(), "Bright", RenderSettingsSource.Stored, EffectCatalog.Standard.Initial.Applied(
            new EffectEdit.Insert(EffectSamples.Entry(new SceneExposure(1f))), new EffectEdit.Insert(EffectSamples.Entry(Posterize.Default))).ThrowIfFail());
        QueuedRender shot = Studio.Shot("Light") with { Look = Some(bright.Id) };
        (RhinoDoc doc, CameraView camera, Seq<KeptGeneration> kept) = await studio.PhotographAsync(shot);
        (_, OutputCapture capture) = await studio.PlacedAsync(new OutputTarget.Exr(OutputDepth.Float32, Alpha: true));

        (Memory2D<float> raw, FilePath file) = await RhinoHost.RunAsync((
            from moved in Orbited(doc, new Point3d(-8, 16, 5))
            from print in Studio.Opened(doc, kept[0])
            from pixels in print.Read(Rhino.Render.RenderWindow.StandardChannels.RGBA, Some(Studio.Print))
            from settings in PlugInSettings.Stored.Read
            from undenoised in PlugInSettings.Stored.Held(settings with { DenoiseCompleted = false })
            from files in Written(doc, capture, new LookLibrary([bright], []), EffectChain.Empty, shot)
            select (pixels, Assert.Single(files))).OnMainThread);

        Assert.Equal(ExrResult.Success, Exr.LoadEXR(file.To(), out float[] rgba, out int width, out int height));
        Assert.Equal(Studio.Print.Size, new System.Drawing.Size(width, height));
        float[] light = [.. raw.ToArray().Cast<float>()];
        Assert.Contains(light.Index(), static lane => lane.Index % 4 is not 3 && lane.Item > 0.01f);
        float[] doubled = [.. light.Select(static (value, lane) => lane % 4 is 3 ? value : value * 2f)];
        Expect.Close(doubled, rgba, 0.002f);
        Assert.Equal(camera, Viewed(await HeaderAsync(file)));

        CameraView custom = camera.In(LengthUnit.FromCustomUnitSystem("Brick module", 0.25d));
        Assert.Equal(custom, JsonSerializer.Deserialize(JsonSerializer.SerializeToUtf8Bytes(custom, RhinoJson.Info<CameraView>()), RhinoJson.Info<CameraView>()));
    }

    [Fact]
    public async Task ThreeTiffsInOneDeliveryKeepTheirOwnPrecisionAndSheetSelection() {
        QueuedRender shot = Studio.Shot("Atrium");
        (RhinoDoc doc, _, _) = await studio.PhotographAsync(shot);
        Effect<FilmGrain> grain = EffectSamples.Entry(FilmGrain.Default with { Intensity = 0.25f });
        Effect poster = EffectSamples.Entry(Posterize.Default);
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(grain), new EffectEdit.Insert(poster)).ThrowIfFail();
        (OutputTarget Target, LayerKey Omitted, string Name)[] rows = [
            (new OutputTarget.Layered(OutputDepth.Float32), new LayerKey.Effect(grain.Id), grain.Kind.Name),
            (new OutputTarget.Layered(OutputDepth.UInt16) { Mode = LayeredMode.ByStage }, new LayerKey.Stage(EffectStage.Display), "Print"),
            (new OutputTarget.Layered(OutputDepth.UInt8) { Mode = LayeredMode.MattesOnly }, new LayerKey.Matte(MatteKind.Materials), "Materials"),
        ];
        (_, OutputCapture capture) = await studio.PlacedAsync([.. rows.Select(static row => row.Target), .. rows.Select(static row => row.Target with { Omitted = [row.Omitted] })]);

        (Seq<FilePath> files, Seq<PictureFile.Document> documents) = await RhinoHost.RunAsync((
            from written in Written(doc, capture, LookLibrary.Empty, stack, shot)
            from decoded in written.MapM(static file => PictureFile.Document.Read(file.To()))
            select (written, decoded)).OnMainThread);

        Assert.Distinct(files);
        Assert.Equal(Seq(OutputDepth.Float32, OutputDepth.UInt16, OutputDepth.UInt8, OutputDepth.Float32, OutputDepth.UInt16, OutputDepth.UInt8),
            documents.Map(static document => document.Depth));
        Assert.All(documents, static document => Assert.Equal(Studio.Print.Size, document.Merged.Window.Size));
        Seq<Seq<string>> sheets = documents.Map(static document => document.Layers.Map(static layer => layer.Name).Strict()).Strict();
        Assert.All(rows, (row, index) => {
            Assert.Single(sheets[index], name => string.Equals(name, row.Name, StringComparison.Ordinal));
            Assert.Equal(sheets[index].Filter(name => !string.Equals(name, row.Name, StringComparison.Ordinal)), sheets[rows.Length + index]);
        });
        Assert.Contains(poster.Kind.Name, sheets[3], StringComparer.Ordinal);
        Assert.Contains("Light", sheets[4], StringComparer.Ordinal);
        Assert.Equal(["Distance", "Objects", "Render"], sheets[5].Order(StringComparer.Ordinal), StringComparer.Ordinal);
    }

    [Fact]
    public async Task LayeredExrsKeepFullPrecisionDepthSeparateFromHalfPrecisionMattesAndRespectOmissions() {
        QueuedRender shot = Studio.Shot("Atrium");
        (RhinoDoc doc, _, _) = await studio.PhotographAsync(shot);
        OutputTarget.Exr full = new(OutputDepth.Float32) { Reader = Some(LayerReader.Blender) };
        (_, OutputCapture capture) = await studio.PlacedAsync(full, full with { Omitted = [new LayerKey.Channel(RenderGuide.Depth.Channel)] },
            new OutputTarget.Exr(OutputDepth.Float16) { ExtraLayers = true });

        (Seq<Seq<string>> sheets, PixelFrame depth, FilePath layered) = await RhinoHost.RunAsync((
            from files in Written(doc, capture, LookLibrary.Empty, EffectChain.Empty, shot)
            from layers in files.MapM(static file => PictureFile.Layers(file.To()))
            from distance in PictureFile.Read(files[0].To(), Some("Depth"))
            select (layers, distance, files[2])).OnMainThread);

        Assert.NotEmpty(sheets[1]);
        Assert.Single(sheets[0], static name => string.Equals(name, "Depth", StringComparison.Ordinal));
        Assert.Equal(sheets[0].Filter(static name => !string.Equals(name, "Depth", StringComparison.Ordinal)).Order(StringComparer.Ordinal),
            sheets[1].Order(StringComparer.Ordinal), StringComparer.Ordinal);
        Assert.Contains(Enumerable.Range(0, depth.Block.Length / 4), pixel => depth.Block[pixel * 4] is > 0f and < float.PositiveInfinity);

        Header header = await HeaderAsync(layered);
        Assert.Equal(PixelType.Float, Assert.Single(header.Channels, static channel => string.Equals(channel.Name, "Depth.Z", StringComparison.Ordinal)).PixelType);
        Assert.Equal(PixelType.Half, Assert.Single(header.Channels, static channel => string.Equals(channel.Name, "ObjectIds.A", StringComparison.Ordinal)).PixelType);
    }

    [Fact]
    public async Task InspectingAWrittenTiffOffersTheSavedCameraAndTheWrittenLayers() {
        QueuedRender shot = Studio.Shot("Atrium");
        (RhinoDoc doc, CameraView camera, _) = await studio.PhotographAsync(shot);
        (_, OutputCapture capture) = await studio.PlacedAsync(new OutputTarget.Layered(OutputDepth.UInt16) { Mode = LayeredMode.ByStage });
        StateSource<WorkspaceView> views = Workspace.ViewOf(doc);

        (Point3d away, Point3d held, Point3d landed, FilePath file, OutputProof.Read opened, OutputProof.Inspection shown, Option<OutputProof> closed) = await RhinoHost.RunAsync((
            from files in Written(doc, capture, LookLibrary.Empty, EffectCatalog.Standard.Initial, shot)
            let written = Assert.Single(files)
            from changed in ViewList.Of(doc).Write(new Commit<ViewList>("Switch to JPEG", queue => queue with { Output = capture with { Targets = [new OutputTarget.Flat(ImageFormat.Jpeg)] } }))
            from viewport in Calls.Of(() => doc.Views.ActiveView).Map(static active => active.ActiveViewport)
            from orbit in Orbited(doc, new Point3d(-12, 20, 8))
            let origin = viewport.CameraLocation
            from room in Workspace.Read(doc)
            from read in atomIO(Option<OutputProof.Read>.None)
            from watching in HostEvent.Of(views.Changed).Within(_ => views.Read.Bind(current => read.SwapIO(_ =>
                current.Head.Bind(static view => view.OutputProof).Bind(static proof => proof is OutputProof.Read done ? Some(done) : None))).Map(unit))
            from proof in RhinoHost.Observed(HostEvent.Of(read).Choose(identity), OutputProof.Open(room, written))
            from inspection in IO.lift(proof.Result)
            let still = viewport.CameraLocation
            from stood in ViewRows.Stand(doc, Assert.Single(inspection.Camera.ToSeq()))
            let location = viewport.CameraLocation
            from released in OutputProof.Close(doc)
            from after in Workspace.Read(doc)
            select (origin, still, location, written, proof, inspection, after.View.OutputProof)).OnMainThread);

        Assert.Equal(file, opened.Path);
        Assert.Equal(away, held);
        Assert.NotEqual(away, landed);
        RhinoHost.PointsClose(camera.Frame.Origin, landed, RhinoMath.SqrtEpsilon);
        Assert.Equal(Some(camera), shown.Camera);
        Assert.Contains("Render", shown.Sheets.Skip(1).Map(static sheet => sheet.Label), StringComparer.Ordinal);
        Assert.True(closed.IsNone);
    }

    [Fact]
    public async Task AColorTableOmitsSpatialEffectsAndNamesOnlyThoseThatAreOn() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect<FilmGrain> grain = EffectSamples.Entry(FilmGrain.Default with { Intensity = 0.25f });
        Effect bloom = EffectSamples.Entry(GlareScene.Bloom) with { On = false };
        Effect light = EffectSamples.Entry(new SceneExposure(1f));
        OutputExport.Lut table = new(OutputExport.Lut.Default.Table with { Size = 5 });
        string mixed = await fixtures.PathAsync("Grade.cube");
        string plain = await fixtures.PathAsync("Exposure.cube");

        (Seq<string> omitted, ColorTransform.Cube graded, ColorTransform.Cube exposed) = await RhinoHost.RunAsync((
            from told in atomIO(Seq<string>())
            from full in Baked(mixed, told, grain, bloom, light)
            from bare in Baked(plain, told, light)
            select (told.Value, full, bare)).OnMainThread);

        Assert.Equal(Seq(grain.Kind.Name), omitted);
        Assert.Equal(3 * 5 * 5 * 5, graded.Lattice.Data.Length);
        Expect.Close(exposed.Lattice.Data, graded.Lattice.Data, 0f);

        IO<ColorTransform.Cube> Baked(string path, Atom<Seq<string>> told, params Seq<Effect> effects)
            => from file in IO.lift(FilePath.From(path))
               from chain in IO.lift(EffectChain.Validated(effects))
               from written in FilePublication.Write(file, stream => table.Encoded(doc, chain, stream,
                   report: Some<Func<Seq<string>, IO<Unit>>>(names => told.SwapIO(held => held + names).Map(unit))), FileWriteMode.CreateNew)
               from transform in LutFormat.Read(path)
               select Assert.Single(transform.Steps.OfType<ColorTransform.Cube>());
    }

    // --- [DELIVERIES]

    [Fact]
    public async Task DeliveryReportsProgressForTheMarkedPrintAndBothReadableCompanionsOnly() {
        QueuedRender chosen = Studio.Shot("Pool");
        QueuedRender other = Studio.Shot("Roof");
        (RhinoDoc doc, CameraView camera, _) = await studio.PhotographAsync(chosen, other);
        (FolderPath folder, OutputCapture capture) = await studio.PlacedAsync(OutputTarget.Png);
        ViewList queue = new([chosen, other], capture with { ExportLut = true, ExportStMap = true });
        StateSource<DeliveryReading> delivery = DeliveryReading.Of(doc);
        Workspace room = Studio.Room(doc);

        (DeliveryPlan plan, DeliveryReading report, Seq<(int Done, int Total)> progress) = await RhinoHost.RunAsync((
            from moved in Orbited(doc, new Point3d(-8, 16, 5))
            from journal in atomIO(Seq<(int Done, int Total)>())
            from listed in ViewList.Of(doc).Write(new Commit<ViewList>("List both views", _ => queue))
            from graded in EffectList.Source<GradeEffect, EffectChain>(doc).Write(new Commit<EffectChain>("Apply the grade", _ => room.Stack))
            from index in KeptFrames.ReadIndex([chosen.Id, other.Id])
            from planned in DeliveryPlan.Of(room with {
                Queue = queue,
                Run = room.Run with { Kept = index.Kept },
                View = new WorkspaceView { LeftOut = [other.Id] },
            })
            from watching in HostEvent.Of(delivery.Changed).Within(_ =>
                from read in delivery.Read
                from noted in journal.SwapIO(prior => prior + read.Choose(static state => state.Active))
                select unit)
            from sent in DeliveryReading.Deliver(doc, planned)
            from reports in delivery.Read
            select (planned, Assert.Single(reports), journal.Value)).OnMainThread);

        Assert.Equal(Seq(chosen.Id), plan.Files.Choose(static file => file.Entry));
        Assert.Contains(progress, static step => step.Done is 1 or 2);
        Assert.Equal(progress.OrderBy(static step => step.Done), progress);
        Assert.All(progress, static step => Assert.Equal(3, step.Total));
        Assert.True(report.AllWritten(plan));
        Assert.True(report.Active.IsNone);
        Assert.True(report.Failure.IsNone);
        Seq<PlannedFile> published = Assert.Single(report.Plan.ToSeq()).Files;
        Seq<FilePath> files = plan.Files.Map(static file => file.Destination);
        Assert.Equal(3, files.Count);
        Assert.Equal(files, published.Map(static file => file.Destination));
        Assert.Equal(toHashSet(files), toHashSet(await RhinoHost.RunAsync(folder.Files([]))));
        Assert.All(published, static file => Assert.Equal(Some(new FileInfo(file.Destination.To()).Length), file.Receipt.Map(static receipt => receipt.ByteCount)));

        using SKBitmap image = SKBitmap.Decode(Made(".png").To());
        Assert.Equal((Studio.Print.Width, Studio.Print.Height), (image.Width, image.Height));
        Assert.Single((await RhinoHost.RunAsync(LutFormat.Read(Made(".cube").To()))).Steps.OfType<ColorTransform.Cube>());
        Header header = await HeaderAsync(Made(".exr"));
        Assert.Equal(camera, Viewed(header));
        Assert.All(header.Channels, static channel => Assert.Equal(PixelType.Float, channel.PixelType));
        PixelFrame map = await RhinoHost.RunAsync(PictureFile.Read(Made(".exr").To(), values: true));
        Assert.Equal(Studio.Print.Size, map.Window.Size);
        Assert.All(Enumerable.Range(0, map.Size.Width * map.Size.Height), index => {
            (int y, int x) = int.DivRem(index, map.Size.Width);
            Vector4 place = map.View.Span[y, x];
            Expect.Close(new Vector4((x + 0.5f) / map.Size.Width, 1f - (y + 0.5f) / map.Size.Height, place.Z, 1f), place, 1e-3d);
        });

        FilePath Made(string extension) => Assert.Single(files, file => string.Equals(Path.GetExtension(file.To()), extension, StringComparison.Ordinal));
    }

    [Fact]
    public async Task APrintThatIsGoneOrHasNoLookIsRefusedByFileWhileEveryOtherFileIsWritten() {
        QueuedRender ready = Studio.Shot("Court");
        QueuedRender lost = Studio.Shot("Roof");
        QueuedRender unrendered = Studio.Shot("Attic");
        QueuedRender bare = Studio.Shot("Entry") with { Look = Some(Guid.NewGuid()) };
        (RhinoDoc doc, _, _) = await studio.PhotographAsync(ready, lost, bare);
        (FolderPath folder, OutputCapture capture) = await studio.PlacedAsync(OutputTarget.Png, new OutputTarget.Flat(ImageFormat.Jpeg), new OutputTarget.Dng());
        Option<Guid> raw = Some(capture.Targets[2].Recipe);

        (DeliveryPlan plan, Fin<DeliveryPlan> sent, DeliveryReading report) = await RhinoHost.RunAsync((
            from planned in Planned(doc, capture, LookLibrary.Empty, EffectCatalog.Standard.Initial, ready, lost, unrendered, bare)
            from dropped in KeptFrames.Drop([lost.Id])
            from result in DeliveryReading.Publish(doc, planned).Try().runFin.As()
            from reports in DeliveryReading.Of(doc).Read
            select (planned, result, Assert.Single(reports))).OnMainThread);

        (Seq<PlannedFile> refused, Seq<PlannedFile> written) = plan.Files.Partition(file => file.Entry == Some(lost.Id) || (file.Entry == Some(bare.Id) && file.Target != raw));
        Assert.Equal((5, 4), (refused.Count, written.Count));
        Assert.DoesNotContain(plan.Files, file => file.Entry == Some(unrendered.Id));
        Assert.Distinct(plan.Files.Map(static file => file.Destination));
        Assert.Equal(Seq(Some(FinishingReason.Missing), Some(FinishingReason.MissingLook), Some(FinishingReason.MissingLook)),
            sent.RequireFailure().Failures<Fault<FinishingReason>>().Map(static fault => fault.Reason));
        Expect.FailedReason(Fin.Fail<Unit>(Assert.Single(report.Failure.ToSeq())), FinishingReason.Missing);
        Assert.Equal(toHashSet(refused.Map(static file => file.Destination)), toHashSet(report.Refused.Keys));
        HashSet<FilePath> made = toHashSet(written.Map(static file => file.Destination));
        Assert.Equal(made, toHashSet(await RhinoHost.RunAsync(folder.Files([]))));
        Assert.Equal(made, toHashSet(Assert.Single(report.Plan.ToSeq()).Files.Filter(static file => file.Receipt.IsSome).Map(static file => file.Destination)));
        Assert.All(written.Filter(file => file.Target != raw), static file => {
            using SKBitmap bitmap = SKBitmap.Decode(file.Destination.To());
            Assert.Equal((Studio.Print.Width, Studio.Print.Height), (bitmap.Width, bitmap.Height));
        });
        Assert.False(report.AllWritten(plan));
        Assert.True(report.Active.IsNone);
    }

    [Fact]
    public async Task ConcurrentKeepBesideWritersKeepBothExposuresAndLeaveTheOccupiedPathUntouched() {
        CancellationToken token = TestContext.Current.CancellationToken;
        QueuedRender shot = Studio.Shot("Gate");
        (RhinoDoc doc, _, _) = await studio.PhotographAsync(shot);
        (FolderPath folder, OutputCapture capture) = await studio.PlacedAsync(new OutputTarget.Exr(OutputDepth.Float32));
        Effect<SceneExposure> light = EffectSamples.Entry(SceneExposure.Default);
        FilePath occupied = Assert.Single((await PlannedAsync(0f)).Files).Destination;
        byte[] sentinel = Guid.NewGuid().ToByteArray();
        await File.WriteAllBytesAsync(occupied.To(), sentinel, token);

        DeliveryPlan dimmer = await PlannedAsync(-1f);
        DeliveryPlan brighter = await PlannedAsync(1f);
        DeliveryPlan[] published = await Fixtures.TogetherAsync(
            () => RhinoHost.RunAsync(DeliveryReading.Publish(doc, dimmer).OnMainThread),
            () => RhinoHost.RunAsync(DeliveryReading.Publish(doc, brighter).OnMainThread));

        FilePath[] made = [.. published.Select(static plan => Assert.Single(plan.Files).Destination)];
        Assert.Distinct(made.Prepend(occupied));
        Assert.Equal(toHashSet(made.Prepend(occupied)), toHashSet(await RhinoHost.RunAsync(folder.Files([]))));
        Assert.Equal(sentinel, await File.ReadAllBytesAsync(occupied.To(), token));
        PixelFrame dim = await RhinoHost.RunAsync(PictureFile.Read(made[0].To()));
        PixelFrame bright = await RhinoHost.RunAsync(PictureFile.Read(made[1].To()));
        float[] raised = [.. dim.Block.ToArray().Select(static (value, lane) => lane % 4 is 3 ? value : 4f * value)];
        Assert.Contains(raised.Index(), static lane => lane.Index % 4 is not 3 && lane.Item > 0.01f);
        Expect.Close(raised, bright.Block, 0.002f);

        Task<DeliveryPlan> PlannedAsync(float stops)
            => RhinoHost.RunAsync(Planned(doc, capture, LookLibrary.Empty, EffectChain.Validated([light with { State = new SceneExposure(stops) }]).ThrowIfFail(), shot).OnMainThread);
    }
}
