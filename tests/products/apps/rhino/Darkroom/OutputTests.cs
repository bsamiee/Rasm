using CsCheck;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Quantization;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

public sealed class OutputTests(Fixtures fixtures) {
    [Fact]
    public void ChangingFormatPreservesAlphaAndTheChosenPrecisionOnlyWhereTheNewEncoderCanWriteIt()
        => Gen.OneOf(OutputDepth.UInt8, OutputDepth.UInt16, OutputDepth.Float16, OutputDepth.Float32).Select(Gen.Bool).Sample(static (depth, alpha) => {
            OutputTarget.Tiff source = new(depth, alpha);
            OutputTarget.Png png = Assert.IsType<OutputTarget.Png>(source.Retyped(new OutputTarget.Png()));
            OutputTarget.Exr exr = Assert.IsType<OutputTarget.Exr>(source.Retyped(new OutputTarget.Exr(OutputDepth.Float16)));

            Assert.Equal((alpha, depth == OutputDepth.UInt16 ? OutputDepth.UInt16 : OutputDepth.UInt8), (png.Alpha, png.Depth));
            Assert.Equal((alpha, depth == OutputDepth.Float32 ? OutputDepth.Float32 : OutputDepth.Float16), (exr.Alpha, exr.Depth));
        });

    [Fact]
    public void HidingSheetsUsesTheIdentityOfEachFilmStageAndMatteRegardlessOfClickOrder() {
        LayerKey[] sheets = [
            new LayerKey.Effect(Guid.NewGuid()), new LayerKey.Effect(Guid.NewGuid()),
            new LayerKey.Stage(EffectStage.Display), new LayerKey.Stage(EffectStage.SceneLight),
            new LayerKey.Matte(MatteKind.Materials), new LayerKey.Matte(MatteKind.Objects), new LayerKey.Raw(),
        ];
        Gen.Int[0, sheets.Length - 1].Array[1, 40].Sample(indices => {
            OutputTarget.Layered source = new(OutputDepth.Float32);
            IEnumerable<LayerKey> clicks = indices.Select(index => sheets[index]);
            LayerKey[] missing = [.. clicks.GroupBy(static key => key).Where(static group => int.IsOddInteger(group.Count())).Select(static group => group.Key)];

            OutputTarget result = clicks.Aggregate<LayerKey, OutputTarget>(source, static (target, key) => target.ToggledLayer(key));

            Assert.Equal(toHashSet(missing), Assert.IsType<OutputTarget.Layered>(result).Omitted);
            Assert.Equal(source, clicks.Aggregate(result, static (target, key) => target.ToggledLayer(key)));
        });
    }

    [Fact]
    public async Task EachNameUsesItsOwnLookBeforeTheActiveLookAndAnUnresolvedOverrideFallsBackToTheDocument() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Look.Stack own = new(Guid.NewGuid(), "Dawn", LookPlace.Document, EffectChain.Empty);
        Look.Stack active = new(Guid.NewGuid(), "Noon", LookPlace.Document, EffectCatalog.Standard.Initial);
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, own, active], hasStudioFolder: false).ThrowIfFail();
        OutputCapture capture = OutputCapture.Default with { Naming = [NameField.View, NameField.Look] };
        QueuedRender view = QueuedRender.Of(new RenderView.Named("South")) with { Name = Some("Roof") };

        (FileOutput assigned, FileOutput deleted, FileOutput inherited) = await RhinoHost.RunAsync(IO.lift(() => {
            Func<QueuedRender, Fin<FileOutput>> scope = capture.Scoped(doc, library, Some(active.Id), EffectChain.Empty);
            return (scope(view with { Look = Some(own.Id) }).ThrowIfFail(),
                scope(view with { Look = Some(Guid.NewGuid()) }).ThrowIfFail(), scope(view).ThrowIfFail());
        }).OnMainThread);

        Assert.Equal(["Roof", "Dawn"], assigned.Scope.Map(static part => part.To()).ToArray());
        Assert.Equal(["Roof", "Noon"], deleted.Scope.Map(static part => part.To()).ToArray());
        Assert.Equal(deleted, inherited);
    }

    [Fact]
    public async Task ACompletedDeliveryCannotClaimAnotherFolderOrAnUnwrittenCompanionFile() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderPath root = FolderPath.From(folder.FullName).ThrowIfFail();
        FilePath print = FilePath.From(Path.Combine(folder.FullName, "Garden.exr")).ThrowIfFail();
        FilePath lens = FilePath.From(Path.Combine(folder.FullName, "Garden_lens.exr")).ThrowIfFail();
        FilePath other = FilePath.From(Path.Combine(folder.FullName, "Earlier", "Garden_lens.exr")).ThrowIfFail();
        DeliveryPlan plan = new([
            new PlannedFile(Some(Guid.NewGuid()), print, Path.GetFileName(print.To()), 2048, 1, None),
            new PlannedFile(None, lens, Path.GetFileName(lens.To()), 1024, 1, None),
        ], root, root.To(), 3072, None);
        DeliveryReading wrong = new(None, [(print, 2001L), (other, 901L)], Some(root), None);
        DeliveryReading finished = wrong with { Written = [(lens, 901L), (print, 2001L)] };

        Assert.False(wrong.AllWritten(plan));
        Assert.True(finished.AllWritten(plan));
        Assert.False(DeliveryReading.Idle.AllWritten(plan with { Files = [], TotalBytes = 0 }));
    }
}
