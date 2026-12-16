using CsCheck;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Quantization;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;
using Rhino.Render;
using Xunit;

namespace Darkroom.Tests;

public sealed class OutputTests(Fixtures fixtures) {
    [Fact]
    public void ChangingEncoderKeepsCompatiblePrecisionAndAlphaAndDropsOnlyUnsupportedOptions()
        => Gen.OneOf(
            (From: OutputDepth.UInt8, Png: OutputDepth.UInt8, Exr: OutputDepth.Float16),
            (From: OutputDepth.UInt16, Png: OutputDepth.UInt16, Exr: OutputDepth.Float16),
            (From: OutputDepth.Float16, Png: OutputDepth.UInt8, Exr: OutputDepth.Float16),
            (From: OutputDepth.Float32, Png: OutputDepth.UInt8, Exr: OutputDepth.Float32)
        ).Select(Gen.Bool).Sample(static (row, alpha) => {
            OutputTarget.Tiff source = new(row.From, alpha);
            OutputTarget.Png png = Assert.IsType<OutputTarget.Png>(source.Retyped(new OutputTarget.Png(!alpha)));
            OutputTarget.Exr exr = Assert.IsType<OutputTarget.Exr>(source.Retyped(new OutputTarget.Exr(OutputDepth.Float16, !alpha)));

            Assert.Equal((alpha, row.Png), (png.Alpha, png.Depth));
            Assert.Equal((alpha, row.Exr), (exr.Alpha, exr.Depth));
            Assert.False(png.SupportsLayers);
            Assert.True(exr.SupportsLayers);
            Assert.Contains(row.Png, png.OfferedDepths);
            Assert.Contains(row.Exr, exr.OfferedDepths);
        });

    [Fact]
    public void OmissionsDependOnTheParityOfClicksOnEachSheetEvenWhenFilmsShareAKind() {
        Guid first = Guid.NewGuid();
        Guid second = Guid.NewGuid();
        Gen.OneOf<LayerKey>(new LayerKey.Effect(first), new LayerKey.Effect(second), new LayerKey.Stage(EffectStage.Display),
            new LayerKey.Stage(EffectStage.SceneLight), new LayerKey.Matte(MatteKind.Materials), new LayerKey.Matte(MatteKind.Objects),
            new LayerKey.Raw(), new LayerKey.Channel(new RenderChannel.Standard(RenderWindow.StandardChannels.DistanceFromCamera)))
            .Array[1, 40].Sample(static clicks => {
                OutputTarget.Layered source = new(OutputDepth.Float32);
                var odd = clicks.CountBy(static key => key).Where(static pair => int.IsOddInteger(pair.Value)).Select(static pair => pair.Key);

                OutputTarget result = clicks.Aggregate<LayerKey, OutputTarget>(source, static (target, key) => target.ToggledLayer(key));

                Assert.Equal(toHashSet(odd), Assert.IsType<OutputTarget.Layered>(result).Omitted);
                Assert.Equal(source, clicks.Aggregate(result, static (target, key) => target.ToggledLayer(key)));
            });
    }

    [Fact]
    public async Task ADeletedOverrideFallsBackToTheActiveNameThenTheMatchingStackWithoutChangingTheViewToken() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect film = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First with { Mix = 0.375f };
        Look.Stack match = new(Guid.NewGuid(), "Ink", LookPlace.Document, EffectChain.Validated([film]).ThrowIfFail());
        Look.Stack own = new(Guid.NewGuid(), "Dawn", LookPlace.Document, EffectChain.Empty);
        Look.Stack active = new(Guid.NewGuid(), "Noon", LookPlace.Document, EffectCatalog.Standard.Initial);
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, own, active, match], hasStudioFolder: false).ThrowIfFail();
        OutputCapture capture = OutputCapture.Default with { Naming = [NameField.Look, NameField.View] };
        QueuedRender view = QueuedRender.Of(new RenderView.Named("South")) with { Name = Some("Roof"), Look = Some(own.Id) };
        LookLibrary deleted = library.Applied(new LookEdit.Deleted(own.Id)).ThrowIfFail();

        var names = await RhinoHost.RunAsync(IO.lift(() => (
            Assigned: capture.Scoped(doc, library, Some(active.Id), match.Effects)(view).ThrowIfFail().Scope,
            Active: capture.Scoped(doc, deleted, Some(active.Id), match.Effects)(view).ThrowIfFail().Scope,
            Matched: capture.Scoped(doc, deleted, None, match.Effects)(view).ThrowIfFail().Scope)).OnMainThread);

        NamePart roof = NamePart.Create("Roof");
        Assert.Equal(Seq(NamePart.Create(own.Name), roof), names.Assigned);
        Assert.Equal(Seq(NamePart.Create(active.Name), roof), names.Active);
        Assert.Equal(Seq(NamePart.Create(match.Name), roof), names.Matched);
        Assert.Equal(match.Effects.Effects, view.Stack(deleted, match.Effects).Effects);
    }

    [Fact]
    public async Task AnEarlierLensMapWithTheSameNameCannotCompleteThisDelivery() {
        FilePath print = FilePath.Create(await fixtures.PathAsync("Garden.exr"));
        FilePath lens = print.Folder[NamePart.Create("Garden_lens"), FileExtension.Create(".exr")];
        FilePath earlier = FilePath.Create(await fixtures.PathAsync("Garden_lens.exr"));
        DeliveryPlan plan = new([
            new PlannedFile.Print(Guid.NewGuid(), 0, DateTime.UnixEpoch, 0, 1, print, 2048),
            new PlannedFile.Auxiliary(new OutputExport.StMap(), lens, 1024),
        ], 8192, print.Folder) {
            Key = Guid.NewGuid(),
            Capture = OutputCapture.Default,
            Grades = [],
            Stack = EffectChain.Empty,
            Date = new LocalDate(2026, 12, 16),
        };
        DeliveryReading wrong = new(None, [(print, 2001L), (earlier, 901L)], Some(print.Folder), None);
        DeliveryReading finished = wrong with { Written = [(lens, 901L), (print, 2001L)] };

        Assert.False(wrong.AllWritten(plan));
        Assert.True(finished.AllWritten(plan));
        Assert.False(finished.AllWritten(plan with { Files = [] }));
    }
}
