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

public sealed class DocumentFilesTests(Fixtures fixtures) {

    // --- [EXPORTS]

    [Fact]
    public async Task ExportingASubsetPreservesTheOriginalSelectionAndExcludesItFromTheCopy() {
        FilePath path = FilePath.From(await fixtures.PathAsync("subset.3dm")).ThrowIfFail();
        (Guid chosen, Guid original, Guid selected) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from original in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from chosen in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5)))
            from selected in Calls.Accepted(() => doc.Objects.Select(original))
            from exported in doc.Write([new DocumentFile(path, ModelFormat.Default, new ObjectTarget.Ids([chosen]))])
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
        (Guid before, Guid after, Fin<Seq<DocumentSave>> result) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from before in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from other in IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 2, 3)))
            from selected in Calls.Accepted(() => doc.Objects.Select(before))
            from attempt in doc.Write([new DocumentFile(path, format, new ObjectTarget.Ids([other]))]).Try().Run().As()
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
        (Guid kept, string? before, Seq<DocumentSave> saves, string? after) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from chosen in IO.lift(() => doc.Objects.AddPoint(position))
            from other in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let origin = doc.Path
            from written in doc.Write([new DocumentFile(path, ModelFormat.Default, new ObjectTarget.Ids([chosen]))])
            select (chosen, origin, written, doc.Path)));

        Assert.Equal(before, after);
        DocumentSave facts = Assert.Single(saves);
        Assert.True(facts.Selected);
        Assert.Equal(Some(path), facts.Path);
        Assert.Equal(Some(SaveDestination.Export), facts.Destination);
        Assert.Equal(Some(WriteState.Succeeded), facts.State);
        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject copy = Assert.Single(saved.Objects);
        Assert.Equal(kept, copy.Id);
        Assert.Equal(position, Assert.IsType<Point>(copy.Geometry).Location);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ASelectionWithHiddenAndLockedObjectsArrivesInEveryFormatOrChangesNothing(bool refused) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath At(string name) => FilePath.From(Path.Join(folder.FullName, name)).ThrowIfFail();
        FilePath[] targets = [At("parts.obj"), At("parts.3dm"), At("kept.3dm")];
        foreach (FilePath target in targets)
            await File.WriteAllTextAsync(target, "earlier", TestContext.Current.CancellationToken);
        using FileWriteOptions host = new();
        ModelFormat last = ModelFormat.Default with {
            Backups = Conversions.Present(refused, new Backups(Some(FolderPath.From(Path.Join(folder.FullName, "absent")).ThrowIfFail()))),
        };
        (Guid[] chosen, Guid selected, ObjectMode[] modes, Guid[] after, ObjectMode[] kept, Fin<Seq<DocumentSave>> result) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from hidden in IO.lift(() => Quad(doc, 0))
            from locked in IO.lift(() => Quad(doc, 5))
            from other in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from states in Calls.Accepted(() => doc.Objects.Hide(hidden, ignoreLayerMode: true) && doc.Objects.Lock(locked, ignoreLayerMode: true) && doc.Objects.Select(other))
            let ids = new[] { hidden, locked }
            let objects = Some<ObjectTarget>(new ObjectTarget.Ids(toSeq(ids)))
            from before in IO.lift(() => Modes(doc, ids))
            from attempt in doc.Write([
                new DocumentFile(targets[0], new FileObjWriteOptions(host), objects),
                new DocumentFile(targets[1], ModelFormat.Default, objects),
                new DocumentFile(targets[2], last),
            ]).Try().Run().As()
            select (ids, other, before,
                doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false).Select(static found => found.Id).ToArray(), Modes(doc, ids), attempt)));

        Assert.Equal((refused, selected), (result.IsFail, Assert.Single(after)));
        Assert.Equal([ObjectMode.Hidden, ObjectMode.Locked], modes);
        Assert.Equal(modes, kept);
        if (refused) {
            Assert.All(targets, static target => Assert.Equal("earlier", File.ReadAllText(target)));
            Assert.Equal(targets.Length, folder.EnumerateFileSystemInfos().Count());
        } else {
            Assert.Equal(8, File.ReadLines(targets[0]).Count(static line => line.StartsWith("v ", StringComparison.Ordinal)));
            Assert.True(File.Exists(targets[0].With(FileExtension.Create(".mtl"))));
            using File3dm model = Assert.IsType<File3dm>(File3dm.Read(targets[1]));
            Assert.Equal(chosen.Order(), model.Objects.Select(static item => item.Id).Order());
            Assert.All(model.Objects, static item => Assert.Equal(ObjectMode.Normal, item.Attributes.Mode));
        }

        static ObjectMode[] Modes(RhinoDoc doc, Guid[] ids) => [.. ids.Select(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).Attributes.Mode)];

        static Guid Quad(RhinoDoc doc, double at) {
            using Mesh mesh = new();
            mesh.Vertices.AddVertices([new Point3d(at, 0, 0), new Point3d(at + 1, 0, 0), new Point3d(at + 1, 1, 0), new Point3d(at, 1, 0)]);
            mesh.Faces.AddFace(0, 1, 2, 3);
            return doc.Objects.AddMesh(mesh);
        }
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
        FileConversion bad = new(new DocumentSource.Headless(), [rejected]) { Prepare = _ => IO.fail<Unit>(failure) };
        FileConversion good = new(new DocumentSource.Headless(), [next]) {
            Prepare = static doc => IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)).Map(unit),
        };
        Seq<Fin<Seq<DocumentSave>>> results = await RhinoHost.RunAsync(DocumentFiles.Convert([bad, good], step => events.SwapIO(rows => rows.Add(step)).Map(unit), continueOnFailure));

        Assert.Same(failure, results[0].RequireFailure());
        Assert.False(File.Exists(rejected));
        Assert.Equal(continueOnFailure, File.Exists(next));
        Assert.Equal(continueOnFailure ? 2 : 1, results.Count);
        FileConversion[] attempted = continueOnFailure ? [bad, good] : [bad];
        Assert.Equal(attempted.SelectMany(static (item, index) => new[] { (index, item, true), (index, item, false) }),
            events.Value.Map(static step => (step.Index, step.Item, step.Result.IsNone)));
        Assert.All(events.Value, static step => Assert.Equal(2, step.Count));
        Assert.Same(failure, Assert.Single(events.Value[1].Result.ToSeq()).RequireFailure());
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task CancellationEscapesAContinuingBatchBeforeAnyLaterPreparation() {
        Atom<Seq<ConversionProgress>> progress = Atom(Seq<ConversionProgress>());
        FileConversion canceled = new(new DocumentSource.Headless()) { Prepare = static _ => IO.fail<Unit>(Errors.Cancelled) };
        FileConversion next = new(new DocumentSource.Headless());
        Error failure = await DocumentFiles.Convert([canceled, next], step => progress.SwapIO(rows => rows.Add(step)).Map(unit), continueOnFailure: true)
            .RequireFailureAsync();

        Assert.True(failure.Is(Errors.Cancelled));
        Assert.DoesNotContain(progress.Value, step => step.Item == next);
        Assert.Same(canceled, Assert.Single(progress.Value.Filter(static step => step.Result.IsNone)).Item);
    }

    // --- [IMPORTS]

    [Theory]
    [InlineData(ReadMode.Reference, HostSetting.Enabled)]
    [InlineData(ReadMode.Insert, HostSetting.Enabled)]
    [InlineData(ReadMode.Import, HostSetting.Disabled)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AnActiveDocumentOnlyReadCannotImportIntoTheWrongWindow(ReadMode mode, HostSetting scaleGeometry) {
        FilePath path = FilePath.From(await fixtures.PathAsync("foreign.3dm")).ThrowIfFail();
        using File3dm model = new();
        model.Objects.AddPoint(new Point3d(3, 5, 7));
        Assert.True(model.Write(path, new File3dmWriteOptions()));
        RhinoDoc active = await fixtures.TakeAsync(RhinoHost.Document);
        (Fin<Seq<Guid>> result, int activeCount, int headlessCount) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from result in doc.Read(new FileImport(path) { Mode = mode, ScaleGeometry = scaleGeometry }).Try().Run().As()
            select (result, active.Objects.Count, doc.Objects.Count)));

        Expect.FailedReason(result, RhinoReason.Unsupported);
        Assert.Equal((0, 0), (activeCount, headlessCount));
    }

    [Fact]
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
                from ids in doc.Read(path)
                let added = Assert.Single(ids)
                select (prior, added, Assert.IsType<PointObject>(doc.Objects.FindId(added)).PointGeometry.Location)));
            Assert.NotEqual(prior, imported);
            RhinoHost.PointsClose(new Point3d(25.4d * x, 25.4d * y, 25.4d * z), location, RhinoMath.SqrtEpsilon);
        }, iter: 12);
    }
}
