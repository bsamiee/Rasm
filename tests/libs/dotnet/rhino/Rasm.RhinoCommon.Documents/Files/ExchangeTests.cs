using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

public sealed class ExchangeTests(Fixtures fixtures) {
    [Fact]
    public async Task ExportingASubsetPreservesTheOriginalSelectionAndExcludesItFromTheCopy() {
        FilePath path = FilePath.From(await fixtures.PathAsync("subset.3dm")).ThrowIfFail();
        (Guid chosen, Guid original, Guid selected, string before, string after, uint serial, DocumentSave fact) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from original in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from chosen in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5)))
            from selected in Products.Accepted(() => doc.Objects.Select(original))
            let before = doc.Path
            from exported in Exchange.Write(doc, new WriteTarget.Copy(path), ModelFormat.Default, new ObjectTarget.Ids([chosen]))
            select (chosen, original, Assert.Single(doc.Objects.GetSelectedObjects(false, false)).Id, before, doc.Path, doc.RuntimeSerialNumber, Assert.Single(exported.Facts.ToSeq()))));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal(chosen, Assert.Single(saved.Objects).Id);
        Assert.Equal((original, before), (selected, after));
        Assert.Equal((serial, true, false), (fact.Document, fact.Selected, fact.Automatic));
    }

    [Fact]
    public async Task ARefusedScopedWriteRestoresSelectionBeforeReturningTheFailure() {
        FilePath path = FilePath.From(await fixtures.PathAsync("copy.3dm")).ThrowIfFail();
        (Guid before, Guid after, Fin<FileWritten> result) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from before in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from other in IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 2, 3)))
            from selected in Products.Accepted(() => doc.Objects.Select(before))
            from attempt in Exchange.Write(doc, new WriteTarget.Copy(path), ModelFormat.Default with { Autosave = Some(false) },
                new ObjectTarget.Ids([other])).Try().Run().As()
            select (before, Assert.Single(doc.Objects.GetSelectedObjects(false, false)).Id, attempt)));

        Expect.FailedReason(result, RhinoReason.Unavailable);
        Assert.Equal(before, after);
        Assert.False(File.Exists(path));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ManagedSaveAsStillChangesTheSaveTargetWhenTextureEmbeddingIsSpecified(bool textures) {
        FilePath path = FilePath.From(await fixtures.PathAsync("revision.3dm")).ThrowIfFail();
        (Guid added, string target) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from first in Exchange.Write(doc, new WriteTarget.SaveAs(path), ModelFormat.Default with { Textures = Some(textures) })
            select (point, doc.Path)));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal((added, textures), (Assert.Single(saved.Objects).Id, saved.Settings.SaveTextureBitmapsInFile));
        Assert.Equal(path, FilePath.From(target).ThrowIfFail());
    }

    [Theory]
    [InlineData(OnFailure.Stop)]
    [InlineData(OnFailure.Continue)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AFailedConversionPublishesNoOutputAndOnlyContinueStartsTheNextItem(OnFailure policy) {
        FilePath rejected = FilePath.From(await fixtures.PathAsync("rejected.3dm")).ThrowIfFail();
        FilePath next = FilePath.From(await fixtures.PathAsync("next.3dm")).ThrowIfFail();
        Error failure = Error.New(nameof(AFailedConversionPublishesNoOutputAndOnlyContinueStartsTheNextItem));
        Atom<Seq<ConversionProgress>> events = Atom(Seq<ConversionProgress>());
        FileConversion bad = new(new DocumentSource.Headless(), [new ConversionOutput(rejected)]) { Prepare = _ => IO.fail<Unit>(failure) };
        FileConversion good = new(new DocumentSource.Headless(), [new ConversionOutput(next)]) {
            Prepare = static doc => IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)).Map(unit),
        };
        Seq<Fin<Seq<FileWritten>>> results = await RhinoHost.RunAsync(Batches.Run([bad, good], step => events.SwapIO(rows => rows.Add(step)).Map(unit), policy));

        Assert.Same(failure, results[0].RequireFailure());
        Assert.False(File.Exists(rejected));
        Assert.Equal(policy == OnFailure.Continue, File.Exists(next));
        Assert.Equal(policy == OnFailure.Continue ? 2 : 1, results.Count);
        FileConversion[] attempted = policy is OnFailure.Continue ? [bad, good] : [bad];
        Assert.Equal(attempted.SelectMany(static (item, index) => new[] { (index, item, true), (index, item, false) }),
            events.Value.Map(static step => (step.Index, step.Item, step is ConversionProgress.Started)));
        Assert.All(events.Value, static step => Assert.Equal(2, step.Count));
        Assert.Same(failure, Assert.IsType<ConversionProgress.Finished>(events.Value[1]).Result.RequireFailure());
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task CancellationEscapesAContinuingBatchBeforeAnyLaterPreparation() {
        Atom<Seq<ConversionProgress>> progress = Atom(Seq<ConversionProgress>());
        FileConversion canceled = new(new DocumentSource.Headless()) { Prepare = static _ => IO.fail<Unit>(Errors.Cancelled) };
        FileConversion next = new(new DocumentSource.Headless());
        Error failure = await Batches.Run([canceled, next], step => progress.SwapIO(rows => rows.Add(step)).Map(unit), OnFailure.Continue)
            .RequireFailureAsync();

        Assert.True(failure.Is(Errors.Cancelled));
        Assert.DoesNotContain(progress.Value, step => step.Item == next);
        Assert.Same(canceled, Assert.Single(progress.Value.OfType<ConversionProgress.Started>()).Item);
    }

    [Theory]
    [InlineData(ReadMode.Reference, UnitScaling.ToDocument)]
    [InlineData(ReadMode.Insert, UnitScaling.ToDocument)]
    [InlineData(ReadMode.Import, UnitScaling.None)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AnActiveDocumentOnlyReadCannotImportIntoTheWrongWindow(ReadMode mode, UnitScaling scaling) {
        FilePath path = FilePath.From(await fixtures.PathAsync("foreign.3dm")).ThrowIfFail();
        using File3dm model = new();
        model.Objects.AddPoint(new Point3d(3, 5, 7));
        Assert.True(model.Write(path, new File3dmWriteOptions()));
        RhinoDoc active = await fixtures.TakeAsync(RhinoHost.Document);
        (Fin<Seq<Guid>> result, int activeCount, int headlessCount) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from result in Exchange.Read(doc, path, mode: mode, scaling: scaling).Try().Run().As()
            select (result, active.Objects.Count, doc.Objects.Count)));

        Expect.FailedReason(result, RhinoReason.Unsupported);
        Assert.Equal((0, 0), (activeCount, headlessCount));
    }

    [Fact]
    public async Task ImportReportsOnlyNewIdsAndConvertsInchesToMillimeters() {
        FilePath path = FilePath.From(await fixtures.PathAsync("inches.3dm")).ThrowIfFail();
        using File3dm model = new();
        model.Settings.ModelUnits = LengthUnit.Inches;
        model.Objects.AddPoint(new Point3d(2, -3, 1));
        Assert.True(model.Write(path, new File3dmWriteOptions()));
        (Guid prior, Guid imported, Point3d location) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from units in when(doc.ModelUnits != LengthUnit.Millimeters, Products.Accepted(() => doc.AdjustLengthUnits(true, LengthUnit.Millimeters, scale: false))).As()
            let prior = doc.Objects.AddPoint(Point3d.Origin)
            from ids in Exchange.Read(doc, path)
            let added = Assert.Single(ids)
            select (prior, added, Assert.IsType<Point>(doc.Objects.FindId(added).Geometry).Location)));
        Assert.NotEqual(prior, imported);
        RhinoHost.PointsClose(new Point3d(50.8, -76.2, 25.4), location, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task AHeldModelCannotSilentlyDropAPlacementOrOverwriteTheDestination() {
        FilePath path = FilePath.From(await fixtures.PathAsync("kept.3dm")).ThrowIfFail();
        using File3dm existing = new();
        Guid original = existing.Objects.AddPoint(Point3d.Origin);
        Assert.True(existing.Write(path, new File3dmWriteOptions()));
        using Point point = new(new Point3d(7, 11, 13));
        DocumentSource.Holding held = new([new GeometryPair(point, None)]);
        await Expect.FailReasonAsync(Exchange.Write(held, new WriteTarget.Copy(path),
            ModelFormat.Default with { Placement = Some(Transform.Translation(2, 3, 5)) }), RhinoReason.Unsupported);
        using File3dm reopened = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal(original, Assert.Single(reopened.Objects).Id);
    }
}
