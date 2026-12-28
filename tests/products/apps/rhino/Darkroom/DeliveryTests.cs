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
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Film;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.UI.Notices;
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

    // --- [FORMATS]

    [Fact]
    public void AnotherFormatKeepsTheAlphaAndTheDepthOfAFileWhereItCanHoldThem() {
        OutputTarget.Tiff deep = new(OutputDepth.UInt16, Alpha: true);

        Assert.Equal(new OutputTarget.Png(Alpha: true) { Depth = OutputDepth.UInt16 }, deep.Retyped(new OutputTarget.Png()));
        Assert.Equal(new OutputTarget.Exr(OutputDepth.Float16, Alpha: true), deep.Retyped(new OutputTarget.Exr(OutputDepth.Float16)));
        Assert.Equal(new OutputTarget.Png(), new OutputTarget.Tiff(OutputDepth.Float32).Retyped(new OutputTarget.Png(Alpha: true)));
    }

    [Fact]
    public async Task APhoneReceivesAGradedJpegOfTheMomentAskedForAndNoOther() {
        (RhinoDoc doc, _, Seq<KeptGeneration> kept) = await studio.PhotographAsync(Studio.Shot("Pool"));
        Effect<SceneExposure> light = EffectSamples.Entry(SceneExposure.Default);

        Seq<Option<PushAttachment>> sent = await RhinoHost.RunAsync(Seq((Stops: -4f, Moment: 0), (Stops: 4f, Moment: 0), (Stops: 4f, Moment: 1)).MapM(asked =>
            from number in IO.lift(SequenceNumber.From(asked.Moment))
            from grade in IO.lift(EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(light with { State = new SceneExposure(asked.Stops) })))
            from picture in KeptFrames.PhonePicture(doc, kept[0] with { Moment = number }, grade)
            select picture).OnMainThread);

        Assert.True(Brightness(sent[0]) < Brightness(sent[1]));
        Assert.True(sent[2].IsNone);

        static double Brightness(Option<PushAttachment> picture) {
            using SKData bytes = SKData.CreateCopy(Assert.Single(picture.ToSeq()).Content.Span);
            using SKCodec codec = SKCodec.Create(bytes);
            Assert.Equal(SKEncodedImageFormat.Jpeg, codec.EncodedFormat);
            using SKBitmap bitmap = SKBitmap.Decode(codec);
            return bitmap.Pixels.Average(static color => color.Green);
        }
    }

    [Fact]
    public async Task AnExrHoldsTheLightOfTheViewsOwnLookWithoutItsDisplayGradeAndTheCameraOfItsWindow() {
        Look.Stack bright = new(Guid.NewGuid(), "Bright", RenderSettingsSource.Stored, EffectCatalog.Standard.Initial.Applied(
            new EffectEdit.Insert(EffectSamples.Entry(new SceneExposure(1f))), new EffectEdit.Insert(EffectSamples.Entry(Posterize.Default))).ThrowIfFail());
        QueuedRender shot = Studio.Shot("Light") with { Look = Some(bright.Id) };
        (RhinoDoc doc, CameraView camera, Seq<KeptGeneration> kept) = await studio.PhotographAsync(shot);
        (_, OutputCapture capture) = await studio.PlacedAsync(new OutputTarget.Exr(OutputDepth.Float32, Alpha: true));

        (Memory2D<float> raw, FilePath file) = await RhinoHost.RunAsync((
            from print in Studio.Opened(doc, kept[0])
            from pixels in print.Read(Rhino.Render.RenderWindow.StandardChannels.RGBA, Some(print.Source.Window))
            from settings in PlugInSettings.Stored.Read
            from undenoised in PlugInSettings.Stored.Held(settings with { DenoiseCompleted = false })
            from files in Written(doc, capture, new LookLibrary([bright], []), EffectChain.Empty, shot)
            select (pixels, Assert.Single(files))).OnMainThread);

        Assert.Equal(ExrResult.Success, Exr.LoadEXR(file.To(), out float[] rgba, out int width, out int height));
        Assert.Equal((96, 64), (width, height));
        float[] light = [.. raw.ToArray().Cast<float>()];
        Assert.Contains(light.Index(), static lane => lane.Index % 4 is not 3 && lane.Item > 0.01f);
        float[] doubled = [.. light.Select(static (value, lane) => lane % 4 is 3 ? value : value * 2f)];
        Expect.Close(doubled, rgba, 0.002f);
        Assert.Equal(camera, await CameraAsync(file));
    }

    [Fact]
    public async Task ASheetLeftOutOfOneFileStaysInTheOthersAndEachFileKeepsItsOwnDepth() {
        QueuedRender shot = Studio.Shot("Atrium");
        (RhinoDoc doc, _, _) = await studio.PhotographAsync(shot);
        Effect<FilmGrain> grain = EffectSamples.Entry(FilmGrain.Default with { Intensity = 0.25f });
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(grain), new EffectEdit.Insert(EffectSamples.Entry(Posterize.Default))).ThrowIfFail();
        (OutputTarget Target, string Omitted)[] rows = [
            (new OutputTarget.Exr(OutputDepth.Float32) { Reader = Some(LayerReader.Blender), Omitted = [new LayerKey.Channel(RenderGuide.Depth.Channel)] }, "Depth"),
            (new OutputTarget.Layered(OutputDepth.Float32) { Omitted = [new LayerKey.Effect(grain.Id)] }, grain.Kind.Name),
            (new OutputTarget.Layered(OutputDepth.UInt16) { Mode = LayeredMode.ByStage, Omitted = [new LayerKey.Stage(EffectStage.Display)] }, "Print"),
            (new OutputTarget.Layered(OutputDepth.UInt8) { Mode = LayeredMode.MattesOnly, Omitted = [new LayerKey.Matte(MatteKind.Materials)] }, "Materials"),
        ];
        (_, OutputCapture reduced) = await studio.PlacedAsync([.. rows.Select(static row => row.Target)]);
        OutputCapture whole = reduced with { Targets = reduced.Targets.Map(static target => toSeq(target.Omissions).Fold(target, static (held, key) => held.ToggledLayer(key))) };

        (Seq<Seq<string>> all, Seq<Seq<string>> kept, Seq<OutputDepth> depths, PixelFrame depth) = await RhinoHost.RunAsync((
            from complete in Written(doc, whole, LookLibrary.Empty, stack, shot)
            from files in Written(doc, reduced, LookLibrary.Empty, stack, shot)
            from every in complete.MapM(Sheets)
            from left in files.MapM(Sheets)
            from stored in files.Tail.MapM(static file => ImageFile.Document.Read(file.To()).Map(static document => document.Depth))
            from distance in ImageFile.Read(complete[0].To(), Some("Depth"))
            select (every, left, stored, distance)).OnMainThread);

        Assert.All(rows, (row, index) => {
            Assert.Single(all[index], name => string.Equals(name, row.Omitted, StringComparison.Ordinal));
            Assert.Equal(all[index].Filter(name => !string.Equals(name, row.Omitted, StringComparison.Ordinal)).Order(StringComparer.Ordinal), kept[index].Order(StringComparer.Ordinal));
        });
        Assert.Equal(Seq(OutputDepth.Float32, OutputDepth.UInt16, OutputDepth.UInt8), depths);
        Assert.Contains(Enumerable.Range(0, depth.Block.Length / 4), pixel => depth.Block[pixel * 4] is > 0f and < float.PositiveInfinity);

        static IO<Seq<string>> Sheets(FilePath file)
            => file.Extension == Some(OutputTarget.Exr.Suffix) ? ImageFile.Layers(file.To())
                : ImageFile.Document.Read(file.To()).Map(static document => document.Layers.Map(static layer => layer.Name));
    }

    [Fact]
    public async Task AWrittenFileShowsItsLayersAndTheCameraThatMadeItWhileTheViewStaysWhereItIs() {
        QueuedRender shot = Studio.Shot("Atrium");
        (RhinoDoc doc, CameraView camera, _) = await studio.PhotographAsync(shot);
        (_, OutputCapture capture) = await studio.PlacedAsync(new OutputTarget.Layered(OutputDepth.UInt16) { Mode = LayeredMode.ByStage });
        StateSource<WorkspaceView> views = Workspace.ViewOf(doc);

        (Point3d before, Point3d after, OutputProof.Inspection shown) = await RhinoHost.RunAsync((
            from files in Written(doc, capture, LookLibrary.Empty, EffectCatalog.Standard.Initial, shot)
            from viewport in Calls.Of(() => doc.Views.ActiveView).Map(static active => active.ActiveViewport)
            from orbit in IO.lift(() => viewport.SetCameraLocations(new Point3d(1, 2, 3), new Point3d(-12, 20, 8)))
            let away = viewport.CameraLocation
            from room in Workspace.Read(doc)
            from read in atomIO(Option<OutputProof.Read>.None)
            from watching in HostEvent.Of(views.Changed).Within(_ => views.Read.Bind(held => read.SwapIO(_ =>
                held.Head.Bind(static view => view.OutputProof).Bind(static proof => proof is OutputProof.Read done ? Some(done) : None))).Map(unit))
            from opened in RhinoHost.Observed(HostEvent.Of(read).Choose(identity), OutputProof.Open(room, Assert.Single(files)))
            from inspection in IO.lift(opened.Result)
            select (away, viewport.CameraLocation, inspection)).OnMainThread);

        Assert.Equal(before, after);
        Assert.Equal(Some(camera), shown.Camera);
        Assert.Contains("Render", shown.Sheets.Map(static sheet => sheet.Label), StringComparer.Ordinal);
    }

    // --- [DELIVERIES]

    [Fact]
    public async Task DeliveringTheMarkedViewWritesItsPictureItsColorsAndItsLensAndCountsEachFile() {
        QueuedRender chosen = Studio.Shot("Pool");
        QueuedRender other = Studio.Shot("Roof");
        (RhinoDoc doc, CameraView camera, _) = await studio.PhotographAsync(chosen, other);
        (FolderPath folder, OutputCapture capture) = await studio.PlacedAsync(new OutputTarget.Png());
        ViewList queue = new([chosen, other], capture with { ExportLut = true, ExportStMap = true });
        Effect light = EffectSamples.Entry(new SceneExposure(1f));
        EffectChain colors = EffectChain.Validated([light]).ThrowIfFail();
        EffectChain grade = EffectChain.Validated([light, EffectSamples.Entry(FilmGrain.Default with { Intensity = 0.25f })]).ThrowIfFail();
        FilePath plain = FilePath.From(await fixtures.PathAsync("Plain.cube")).ThrowIfFail();
        StateSource<DeliveryReading> delivery = DeliveryReading.Of(doc);
        Workspace room = Studio.Room(doc);

        (DeliveryPlan plan, DeliveryReading report, Seq<(int Done, int Total)> progress) = await RhinoHost.RunAsync((
            from viewport in Calls.Of(() => doc.Views.ActiveView).Map(static active => active.ActiveViewport)
            from moved in IO.lift(() => viewport.SetCameraLocations(Point3d.Origin, new Point3d(-8, 16, 5)))
            from journal in atomIO(Seq<(int Done, int Total)>())
            from listed in ViewList.Of(doc).Write(new Commit<ViewList>("List both views", _ => queue))
            from graded in EffectList.Source<GradeEffect, EffectChain>(doc).Write(new Commit<EffectChain>("Apply the grade", _ => grade))
            from index in KeptFrames.ReadIndex([chosen.Id, other.Id])
            from planned in DeliveryPlan.Of(room with {
                Stack = grade,
                Queue = queue,
                Run = room.Run with { Kept = index.Kept },
                View = new WorkspaceView { LeftOut = [other.Id] },
            })
            from watching in HostEvent.Of(delivery.Changed).Within(_ =>
                from read in delivery.Read
                from noted in journal.SwapIO(prior => prior + read.Choose(static state => state.Active))
                select unit)
            from sent in DeliveryReading.Deliver(doc, planned)
            from reference in FilePublication.Write(plain, stream => OutputExport.Lut.Default.Encoded(doc, colors, stream), FileWriteMode.CreateNew)
            from reports in delivery.Read
            select (planned, Assert.Single(reports), journal.Value)).OnMainThread);

        Seq<FilePath> files = plan.Files.Map(static file => file.Destination);
        Assert.Equal(3, files.Count);
        Assert.Equal(toHashSet(files), toHashSet(await RhinoHost.RunAsync(folder.Files([]))));
        Assert.Contains(progress, static step => step.Done is 1 or 2);
        Assert.Equal(progress.OrderBy(static step => step.Done), progress);
        Assert.All(progress, static step => Assert.Equal(3, step.Total));
        Assert.True(report.AllWritten(plan));

        using SKBitmap image = SKBitmap.Decode(Made(".png").To());
        Assert.Equal((96, 64), (image.Width, image.Height));
        ColorTransform.Cube expected = await CubeAsync(plain);
        ColorTransform.Cube table = await CubeAsync(Made(".cube"));
        Expect.Close(expected.Lattice.Data, table.Lattice.Data, 0f);
        PixelFrame map = await RhinoHost.RunAsync(ImageFile.Read(Made(".exr").To(), values: true));
        Assert.Equal((96, 64), (map.Size.Width, map.Size.Height));
        Assert.All(Enumerable.Range(0, 96 * 64), index => {
            (int y, int x) = int.DivRem(index, 96);
            Vector4 place = map.View.Span[y, x];
            Expect.Close(new Vector4((x + 0.5f) / 96f, 1f - (y + 0.5f) / 64f, place.Z, 1f), place, 1e-3d);
        });
        Assert.Equal(camera, await CameraAsync(Made(".exr")));

        FilePath Made(string extension) => Assert.Single(files, file => string.Equals(Path.GetExtension(file.To()), extension, StringComparison.Ordinal));

        static async Task<ColorTransform.Cube> CubeAsync(FilePath file) => Assert.Single((await RhinoHost.RunAsync(LutFormat.Read(file.To()))).Steps.OfType<ColorTransform.Cube>());
    }

    [Fact]
    public async Task APrintThatIsGoneOrHasNoLookIsRefusedByFileWhileEveryOtherFileIsWritten() {
        QueuedRender lost = Studio.Shot("Roof");
        QueuedRender bare = Studio.Shot("Entry") with { Look = Some(Guid.NewGuid()) };
        QueuedRender ready = Studio.Shot("Court");
        (RhinoDoc doc, _, _) = await studio.PhotographAsync(lost, bare, ready);
        (FolderPath folder, OutputCapture capture) = await studio.PlacedAsync(new OutputTarget.Png(), new OutputTarget.Dng());

        (DeliveryPlan plan, Fin<DeliveryPlan> sent, DeliveryReading report) = await RhinoHost.RunAsync((
            from planned in DeliveryRequest.Of(doc, capture, LookLibrary.Empty, None, EffectCatalog.Standard.Initial, [lost, bare, ready]).Bind(static request => DeliveryPlan.Of(request))
            from dropped in KeptFrames.Drop([lost.Id])
            from result in DeliveryReading.Publish(doc, planned).Try().runFin.As()
            from reports in DeliveryReading.Of(doc).Read
            select (planned, result, Assert.Single(reports))).OnMainThread);

        (Seq<PlannedFile> refused, Seq<PlannedFile> written) = plan.Files.Partition(file =>
            file.Entry == Some(lost.Id) || (file.Entry == Some(bare.Id) && file.Target == Some(capture.Targets[0].Recipe)));
        Assert.Equal(Seq(Some(FinishingReason.Missing), Some(FinishingReason.MissingLook)),
            sent.RequireFailure().Failures<Fault<FinishingReason>>().Map(static fault => fault.Reason));
        Assert.Distinct(plan.Files.Map(static file => file.Destination));
        Assert.Equal((3, 3), (refused.Count, written.Count));
        Assert.Equal(toHashSet(refused.Map(static file => file.Destination)), toHashSet(report.Refused.Keys));
        Assert.Equal(toHashSet(written.Map(static file => file.Destination)), toHashSet(await RhinoHost.RunAsync(folder.Files([]))));
        Assert.False(report.AllWritten(plan));
        Assert.True(report.Active.IsNone);
    }

    [Fact]
    public async Task TwoDeliveriesAtOnceTakeNamesOfTheirOwnBesideTheFileThatStoodThere() {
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
        PixelFrame dim = await RhinoHost.RunAsync(ImageFile.Read(made[0].To()));
        PixelFrame bright = await RhinoHost.RunAsync(ImageFile.Read(made[1].To()));
        float[] raised = [.. dim.Block.ToArray().Select(static (value, lane) => lane % 4 is 3 ? value : 4f * value)];
        Assert.Contains(raised.Index(), static lane => lane.Index % 4 is not 3 && lane.Item > 0.01f);
        Expect.Close(raised, bright.Block, 0.002f);

        Task<DeliveryPlan> PlannedAsync(float stops)
            => RhinoHost.RunAsync(DeliveryRequest.Of(doc, capture, LookLibrary.Empty, None,
                EffectChain.Validated([light with { State = new SceneExposure(stops) }]).ThrowIfFail(), [shot]).Bind(static request => DeliveryPlan.Of(request)).OnMainThread);
    }

    // --- [FIXTURES]

    private static IO<Seq<FilePath>> Written(RhinoDoc doc, OutputCapture capture, LookLibrary looks, EffectChain stack, QueuedRender shot)
        => from plan in DeliveryRequest.Of(doc, capture, looks, None, stack, [shot]).Bind(static request => DeliveryPlan.Of(request))
           from published in DeliveryReading.Publish(doc, plan)
           select published.Files.Map(static file => file.Destination);

    private static async Task<CameraView?> CameraAsync(FilePath file) {
        ReaderResult<TinyEXR.Image> loaded = await ExrFile.LoadFromFileAsync(file.To(), cancellationToken: TestContext.Current.CancellationToken);
        HeaderAttribute pose = Assert.Single(Assert.Single(Assert.IsType<TinyEXR.Image>(loaded.Value).Parts).Header.Attributes,
            static field => string.Equals(field.Name, nameof(CameraView), StringComparison.Ordinal));
        return JsonSerializer.Deserialize(pose.Data, RhinoJson.Info<CameraView>());
    }
}
