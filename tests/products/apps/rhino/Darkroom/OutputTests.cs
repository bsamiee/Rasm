using CsCheck;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Queue;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class OutputTests(Fixtures fixtures) {
    [Fact]
    public void ChangingEncoderKeepsCompatiblePrecisionAndAlphaAndFallsBackToTheEncodersOwnDepth() {
        (OutputDepth From, OutputDepth Png, OutputDepth Exr)[] depths = [
            (OutputDepth.UInt8, OutputDepth.UInt8, OutputDepth.Float16),
            (OutputDepth.UInt16, OutputDepth.UInt16, OutputDepth.Float16),
            (OutputDepth.Float16, OutputDepth.UInt8, OutputDepth.Float16),
            (OutputDepth.Float32, OutputDepth.UInt8, OutputDepth.Float32),
        ];

        Assert.All(depths, static row => Assert.All(Seq(false, true), alpha => {
            OutputTarget.Flat source = new(ImageFormat.Tiff) { Depth = row.From, Alpha = alpha };
            Assert.Equal(new OutputTarget.Flat(ImageFormat.Png) { Alpha = alpha, Depth = row.Png }, source.Retyped(new OutputTarget.Flat(ImageFormat.Png) { Alpha = !alpha }));
            Assert.Equal(new OutputTarget.Exr(row.Exr, alpha), source.Retyped(new OutputTarget.Exr(OutputDepth.Float16, !alpha)));
        }));
    }

    [Fact]
    public void OmissionsDependOnTheParityOfClicksOnEachSheetEvenWhenFilmsShareAKind()
        => Gen.OneOf<LayerKey>(new LayerKey.Effect(Guid.NewGuid()), new LayerKey.Effect(Guid.NewGuid()), new LayerKey.Stage(EffectStage.Display),
            new LayerKey.Stage(EffectStage.SceneLight), new LayerKey.Matte(MatteKind.Materials), new LayerKey.Matte(MatteKind.Objects),
            new LayerKey.Beauty(), new LayerKey.Raw(), new LayerKey.Channel(new RenderChannel.Standard(RenderWindow.StandardChannels.DistanceFromCamera)))
            .Array[1, 40].Sample(static clicks => {
                HashSet<LayerKey> odd = toHashSet(clicks.CountBy(static key => key).Where(static pair => int.IsOddInteger(pair.Value)).Select(static pair => pair.Key));

                Assert.All(new OutputTarget[] { new OutputTarget.Layered(OutputDepth.Float32), new OutputTarget.Exr(OutputDepth.Float16) }, source => {
                    OutputTarget result = clicks.Aggregate(source, static (target, key) => target.ToggledLayer(key));

                    Assert.Equal(odd, result.Omitted);
                    Assert.Equal(source, clicks.Aggregate(result, static (target, key) => target.ToggledLayer(key)));
                });
            });

    [Fact]
    public async Task ADeletedOverrideKeepsNamingMetadataButFailsGradeResolution() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Look.Stack match = new(Guid.NewGuid(), "Ink", RenderSettingsSource.Stored,
            EffectChain.Validated([EffectSamples.Entry(Posterize.Default) with { Mix = 0.375f }]).ThrowIfFail());
        Look.Stack own = new(Guid.NewGuid(), "Dawn", RenderSettingsSource.Stored, EffectChain.Empty);
        Look.Stack active = new(Guid.NewGuid(), "Noon", RenderSettingsSource.Stored, EffectCatalog.Standard.Initial);
        LookLibrary library = new([own, active, match], []);
        LookLibrary deleted = new([active, match], []);
        OutputCapture capture = OutputCapture.Default with { Naming = [NameField.Look, NameField.View] };
        QueuedRender view = Studio.Shot("Roof") with { Look = Some(own.Id) };

        Seq<(LookLibrary Looks, Option<Guid> Active)> choices = [(library, Some(active.Id)), (deleted, Some(active.Id)), (deleted, None)];
        Seq<FileOutput> files = await RhinoHost.RunAsync(choices.MapM(row =>
            capture.Scoped(doc, row.Looks, row.Active, match.Effects).Bind(names => IO.lift(names.Name(view)))));

        Assert.Equal(Seq("Dawn", "Noon", "Ink").Map(static name => new Stem.Literal(NamePart.Create(name))),
            files.Map(static file => Assert.IsType<Stem.Literal>(file.Stem)));
        Assert.All(files, static file => Assert.Equal(NamePart.Create("Roof"), Assert.Single(file.Scope)));
        Expect.FailedReason(view.Stack(deleted, match.Effects), FinishingReason.MissingLook);
    }

    [Fact]
    public async Task AnEarlierLensMapWithTheSameNameCannotCompleteThisDelivery() {
        NamePart stem = NamePart.Create("Garden");
        FolderPath folder = FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();
        FilePath print = folder[stem, OutputTarget.Exr.Suffix];
        FilePath lens = folder[NamePart.Create("Garden_lens"), OutputTarget.Exr.Suffix];
        FilePath earlier = FilePath.From(await fixtures.PathAsync(Path.GetFileName(lens.To()))).ThrowIfFail();
        OutputCapture capture = OutputCapture.Default with { Targets = [new OutputTarget.Exr(OutputDepth.Float32)] };
        DeliveryRequest request = new(capture, None, stem.To(), new PrintResolution(300d, UnitSystem.Millimeters), EffectChain.Empty, []);
        OutputName named = new([], new OutputVersioning.Unversioned(), [], None, OutputTarget.Exr.Suffix);
        DeliveryPlan plan = new(request, Guid.NewGuid(), folder, [
            new PlannedFile.Print(new KeptGeneration(Guid.NewGuid(), SequenceNumber.MinValue, 1L, DateTime.UnixEpoch), capture.Targets[0], (stem, named), print, 2048) {
                Resolution = request.Print,
            },
            new PlannedFile.Auxiliary(new OutputExport.StMap(), (stem, named with { Parts = [NamePart.Create("lens")] }), lens, 1024),
        ], 8192);
        ContentDigest digest = ContentDigest.Compute(DigestKind.Xxh128, []);
        Seq<FileReceipt> written = Seq((File: print, Bytes: 2001L), (File: lens, Bytes: 901L))
            .Map(row => new FileReceipt(folder.RelativeKey(row.File).ThrowIfFail(), row.Bytes, digest)).Strict();
        DeliveryReading Reported(FilePath map) => new(None, None) { Plan = Some(plan.At(new PublicationJournal([print, map], written))) };

        Assert.False(Reported(earlier).AllWritten(plan));
        Assert.True(Reported(lens).AllWritten(plan));
        Assert.False(Reported(lens).AllWritten(plan with { Files = [] }));
    }
}
