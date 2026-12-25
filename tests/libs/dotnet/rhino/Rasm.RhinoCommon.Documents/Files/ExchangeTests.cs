using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ExchangeTests(Fixtures fixtures) {

    // --- [EXPORTS]

    [Fact]
    public async Task ExportingASubsetPreservesTheOriginalSelectionAndExcludesItFromTheCopy() {
        FilePath path = FilePath.From(await fixtures.PathAsync("subset.3dm")).ThrowIfFail();
        (Guid chosen, Guid original, Guid selected) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from original in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from chosen in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5)))
            from selected in Calls.Accepted(() => doc.Objects.Select(original))
            from exported in Exchange.Write(doc, new WriteTarget.Copy(path), ModelFormat.Default, new ObjectTarget.Ids([chosen]))
            select (chosen, original, Assert.Single(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false)).Id)));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal(chosen, Assert.Single(saved.Objects).Id);
        Assert.Equal(original, selected);
    }

    [Fact]
    public async Task AMissingBackupDirectoryCannotLeaveTheExportSelectionActive() {
        FilePath path = FilePath.From(await fixtures.PathAsync("copy.3dm")).ThrowIfFail();
        FolderPath missing = FolderPath.From(Path.Combine(path.Folder.To(), "missing-backups")).ThrowIfFail();
        ModelFormat format = ModelFormat.Default with { Backups = Some(new Backups(Some(missing))) };
        (Guid before, Guid after, Fin<FileWritten> result) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from before in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from other in IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 2, 3)))
            from selected in Calls.Accepted(() => doc.Objects.Select(before))
            from attempt in Exchange.Write(doc, new WriteTarget.Copy(path), format,
                new ObjectTarget.Ids([other])).Try().Run().As()
            select (before, Assert.Single(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false)).Id, attempt)));

        Fault<RhinoReason> failure = Expect.FailedReason(result, RhinoReason.Missing);
        Assert.Equal(missing, Assert.IsType<FolderPath>(failure.Subject));
        Assert.Equal(before, after);
        Assert.False(File.Exists(path));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ASubsetExportReportsItsDestinationAndLeavesTheSourceAtItsOwnPath() {
        FilePath path = FilePath.From(await fixtures.PathAsync("模型.3dm")).ThrowIfFail();
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Point3d position = new(1.5, -7, 4);
        (Guid kept, string? before, FileWritten receipt, string? after) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from chosen in IO.lift(() => doc.Objects.AddPoint(position))
            from other in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let origin = doc.Path
            from written in Exchange.Write(doc, new WriteTarget.Copy(path), ModelFormat.Default, new ObjectTarget.Ids([chosen]))
            select (chosen, origin, written, doc.Path)));

        Assert.Equal(before, after);
        DocumentSave facts = Assert.Single(receipt.Facts.ToSeq());
        Assert.True(facts.Selected);
#if WINDOWS
        Assert.Equal(path, FilePath.Create(Assert.IsType<SaveDestination.Reported>(facts.Destination).Path));
        Assert.True(facts.State.IsNone);
#else
        Assert.Equal(path, Assert.IsType<SaveDestination.Export>(facts.Destination).Path);
        Assert.Equal(Some(WriteState.Succeeded), facts.State);
#endif
        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject copy = Assert.Single(saved.Objects);
        Assert.Equal(kept, copy.Id);
        Assert.Equal(position, Assert.IsType<Point>(copy.Geometry).Location);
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

    // --- [CONVERSIONS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AFailedConversionPublishesNoOutputAndOnlyContinueStartsTheNextItem(bool continueOnFailure) {
        FilePath rejected = FilePath.From(await fixtures.PathAsync("rejected.3dm")).ThrowIfFail();
        FilePath next = FilePath.From(await fixtures.PathAsync("next.3dm")).ThrowIfFail();
        Error failure = Error.New(nameof(AFailedConversionPublishesNoOutputAndOnlyContinueStartsTheNextItem));
        Atom<Seq<ConversionProgress>> events = Atom(Seq<ConversionProgress>());
        FileConversion bad = new(new DocumentSource.Headless(), [new ConversionOutput(rejected)]) { Prepare = _ => IO.fail<Unit>(failure) };
        FileConversion good = new(new DocumentSource.Headless(), [new ConversionOutput(next)]) {
            Prepare = static doc => IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)).Map(unit),
        };
        Seq<Fin<Seq<FileWritten>>> results = await RhinoHost.RunAsync(Exchange.Convert([bad, good], step => events.SwapIO(rows => rows.Add(step)).Map(unit), continueOnFailure));

        Assert.Same(failure, results[0].RequireFailure());
        Assert.False(File.Exists(rejected));
        Assert.Equal(continueOnFailure, File.Exists(next));
        Assert.Equal(continueOnFailure ? 2 : 1, results.Count);
        FileConversion[] attempted = continueOnFailure ? [bad, good] : [bad];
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
        Error failure = await Exchange.Convert([canceled, next], step => progress.SwapIO(rows => rows.Add(step)).Map(unit), continueOnFailure: true)
            .RequireFailureAsync();

        Assert.True(failure.Is(Errors.Cancelled));
        Assert.DoesNotContain(progress.Value, step => step.Item == next);
        Assert.Same(canceled, Assert.Single(progress.Value.OfType<ConversionProgress.Started>()).Item);
    }

    // --- [IMPORTS]

    [Theory]
    [InlineData(ReadMode.Reference, true)]
    [InlineData(ReadMode.Insert, true)]
    [InlineData(ReadMode.Import, false)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AnActiveDocumentOnlyReadCannotImportIntoTheWrongWindow(ReadMode mode, bool scaleGeometry) {
        FilePath path = FilePath.From(await fixtures.PathAsync("foreign.3dm")).ThrowIfFail();
        using File3dm model = new();
        model.Objects.AddPoint(new Point3d(3, 5, 7));
        Assert.True(model.Write(path, new File3dmWriteOptions()));
        RhinoDoc active = await fixtures.TakeAsync(RhinoHost.Document);
        (Fin<Seq<Guid>> result, int activeCount, int headlessCount) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from result in Exchange.Read(doc, path, scaleGeometry: scaleGeometry, mode: mode).Try().Run().As()
            select (result, active.Objects.Count, doc.Objects.Count)));

        Expect.FailedReason(result, RhinoReason.Unsupported);
        Assert.Equal((0, 0), (activeCount, headlessCount));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ImportReportsOnlyTheNewObjectsAtTheSamePhysicalLocations() {
        FilePath path = FilePath.From(await fixtures.PathAsync("inches.3dm")).ThrowIfFail();
        await Gen.Int[1, 50].Select(Gen.Int[-50, -1], Gen.Int[-50, 50]).SampleAsync(async (x, y, z) => {
            using File3dm model = new();
            model.Settings.ModelUnits = LengthUnit.Inches;
            model.Objects.AddPoint(new Point3d(x, y, z));
            Assert.True(model.Write(path, new File3dmWriteOptions()));
            (Guid prior, Guid imported, Point3d location) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from units in when(doc.ModelUnits != LengthUnit.Millimeters,
                    Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: true, LengthUnit.Millimeters, scale: false))).As()
                from prior in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                from ids in Exchange.Read(doc, path)
                let added = Assert.Single(ids)
                select (prior, added, Assert.IsType<PointObject>(doc.Objects.FindId(added)).PointGeometry.Location)));
            Assert.NotEqual(prior, imported);
            RhinoHost.PointsClose(new Point3d(25.4d * x, 25.4d * y, 25.4d * z), location, RhinoMath.SqrtEpsilon);
        }, iter: 12);
    }
}
