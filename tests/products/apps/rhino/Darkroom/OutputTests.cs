using CsCheck;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Print;
using Rasm.Imaging.Quantization;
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
        Assert.All(depths, row => Assert.All(Seq(new OutputTarget.Tiff(row.From, Alpha: false), new OutputTarget.Tiff(row.From, Alpha: true)), source => {
            Assert.Equal(new OutputTarget.Png(source.Alpha) { Depth = row.Png }, source.Retyped(new OutputTarget.Png(!source.Alpha)));
            Assert.Equal(new OutputTarget.Exr(row.Exr, source.Alpha), source.Retyped(new OutputTarget.Exr(OutputDepth.Float16, !source.Alpha)));
        }));
    }

    [Fact]
    public void OmissionsDependOnTheParityOfClicksOnEachSheetEvenWhenFilmsShareAKind() {
        Guid first = Guid.NewGuid();
        Guid second = Guid.NewGuid();
        Gen.OneOf<LayerKey>(new LayerKey.Effect(first), new LayerKey.Effect(second), new LayerKey.Stage(EffectStage.Display),
            new LayerKey.Stage(EffectStage.SceneLight), new LayerKey.Matte(MatteKind.Materials), new LayerKey.Matte(MatteKind.Objects),
            new LayerKey.Beauty(), new LayerKey.Raw(), new LayerKey.Channel(new RenderChannel.Standard(RenderWindow.StandardChannels.DistanceFromCamera)))
            .Array[1, 40].Sample(static clicks => {
                HashSet<LayerKey> odd = toHashSet(clicks.CountBy(static key => key).Where(static pair => int.IsOddInteger(pair.Value)).Select(static pair => pair.Key));

                Assert.All(new OutputTarget[] { new OutputTarget.Layered(OutputDepth.Float32), new OutputTarget.Exr(OutputDepth.Float16) }, source => {
                    OutputTarget result = clicks.Aggregate(source, static (target, key) => target.ToggledLayer(key));

                    Assert.Equal(odd, result.Omissions);
                    Assert.Equal(source, clicks.Aggregate(result, static (target, key) => target.ToggledLayer(key)));
                });
            });
    }

    [Fact]
    public async Task ADeletedOverrideKeepsNamingMetadataButFailsGradeResolution() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect film = EffectSamples.Entry(Posterize.Default) with { Mix = 0.375f };
        Look.Stack match = new(Guid.NewGuid(), "Ink", LookPlace.Document, EffectChain.Validated([film]).ThrowIfFail());
        Look.Stack own = new(Guid.NewGuid(), "Dawn", LookPlace.Document, EffectChain.Empty);
        Look.Stack active = new(Guid.NewGuid(), "Noon", LookPlace.Document, EffectCatalog.Standard.Initial);
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, own, active, match], hasStudioFolder: false).ThrowIfFail();
        OutputCapture capture = OutputCapture.Default with { Naming = [NameField.Look, NameField.View] };
        QueuedRender view = QueuedRender.Of(new RenderView.Named("South")) with { Name = Some("Roof"), Look = Some(own.Id) };
        LookLibrary deleted = library.Applied(new LookEdit.Deleted(own.Id)).ThrowIfFail();

        Seq<(LookLibrary Looks, Option<Guid> Active)> choices = [(library, Some(active.Id)), (deleted, Some(active.Id)), (deleted, None)];
        Seq<FileOutput> files = await RhinoHost.RunAsync(choices.MapM(row =>
            capture.Scoped(doc, row.Looks, row.Active, match.Effects).Bind(names => IO.lift(names.Name(view)))));

        Assert.Equal(Seq(own.Name, active.Name, match.Name).Map(static name => new Stem.Literal(NamePart.From(name).ThrowIfFail())),
            files.Map(static file => Assert.IsType<Stem.Literal>(file.Stem)));
        Assert.All(files, static file => Assert.Equal(NamePart.Create("Roof"), Assert.Single(file.Scope)));
        Expect.FailedReason(view.Stack(deleted, match.Effects), FinishingReason.MissingLook);
    }

    [Fact]
    public async Task AnEarlierLensMapWithTheSameNameCannotCompleteThisDelivery() {
        FilePath print = FilePath.From(await fixtures.PathAsync("Garden.exr")).ThrowIfFail();
        FilePath lens = print.Folder[NamePart.Create("Garden_lens"), FileExtension.Create(".exr")];
        FilePath earlier = FilePath.From(await fixtures.PathAsync(Path.GetFileName(lens.To()))).ThrowIfFail();
        OutputCapture capture = OutputCapture.Default with { Targets = [new OutputTarget.Exr(OutputDepth.Float32)] };
        DeliveryPlan plan = new([
            new PlannedFile.Print(new KeptGeneration(Guid.NewGuid(), SequenceNumber.MinValue, 1L, DateTime.UnixEpoch), capture.Targets[0], print, 2048) {
                Resolution = new(300d, UnitSystem.Millimeters),
            },
            new PlannedFile.Auxiliary(new OutputExport.StMap(), lens, 1024),
        ], 8192, print.Folder) {
            Key = Guid.NewGuid(),
            Capture = capture,
            Grades = [],
            Stack = EffectChain.Empty,
            Date = new LocalDate(2026, 12, 16),
            Names = [],
        };
        ContentDigest digest = ContentDigest.Compute(DigestKind.Xxh128, []);
        DeliveryPlan measured = plan.Measured([
            new FileReceipt(print.Folder.RelativeKey(print).ThrowIfFail(), 2001L, digest),
            new FileReceipt(print.Folder.RelativeKey(lens).ThrowIfFail(), 901L, digest),
        ]);
        DeliveryReading finished = new(None, Some(print.Folder), None) { Plan = Some(measured) };
        DeliveryReading wrong = finished with {
            Plan = Some(measured with { Files = measured.Files.Map(file => file.Destination == lens ? file with { Destination = earlier } : file) }),
        };

        Assert.False(wrong.AllWritten(plan));
        Assert.True(finished.AllWritten(plan));
        Assert.False(finished.AllWritten(plan with { Files = [] }));
    }
}
