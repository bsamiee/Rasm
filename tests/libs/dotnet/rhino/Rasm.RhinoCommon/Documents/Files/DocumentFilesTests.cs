using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Storage.Files;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentFilesTests(Fixtures fixtures) {

    // --- [EXPORTS]

    [Fact]
    public async Task AnExportHoldsTheChosenObjectsAloneAndLeavesTheDocumentItsSelectionAndPath() {
        const int OlderVersion = 7;
        FilePath path = await fixtures.FileAsync("模型.3dm");
        FilePath older = await fixtures.FileAsync("older.3dm");
        Point3d position = new(1.5, -7, 4);
        (Guid kept, string? before, Seq<DocumentSave> saves, string? after, bool selected) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from chosen in IO.lift(() => doc.Objects.AddPoint(position))
            from other in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from marked in Calls.Accepted(() => doc.Objects.Select(other))
            let origin = doc.Path
            from written in doc.Write([
                new DocumentFile(path, ModelFormat.Default, new ObjectTarget.Ids([chosen])),
                new DocumentFile(older, ModelFormat.Default with { Version = Some(OlderVersion) }),
            ])
            select (chosen, origin, written, doc.Path, Assert.Single(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false)).Id == other))));

        Assert.Equal((before, true), (after, selected));
        Assert.Equal([(Some(path), true), (Some(older), false)], saves.Map(static save => (save.Path, save.Selected)));
        Assert.All(saves, static save => Assert.Equal((Some(SaveDestination.Export), Some(WriteState.Succeeded)), (save.Destination, save.State)));
        Assert.Equal(10 * OlderVersion, File3dm.ReadArchiveVersion(older));
        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject copy = Assert.Single(saved.Objects);
        Assert.Equal((kept, position), (copy.Id, Assert.IsType<Point>(copy.Geometry).Location));
    }

    [Fact]
    public async Task AMissingBackupDirectoryCannotLeaveTheExportSelectionActive() {
        FilePath path = await fixtures.FileAsync("copy.3dm");
        FolderPath missing = FolderPath.From(Path.Join(path.Folder.To(), "missing-backups")).ThrowIfFail();
        ModelFormat format = ModelFormat.Default with { Backups = Some(new Backups(Some(missing))) };
        (Guid before, Guid after, Fin<Seq<DocumentSave>> result) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from before in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from other in IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 2, 3)))
            from selected in Calls.Accepted(() => doc.Objects.Select(before))
            from attempt in doc.Write([new DocumentFile(path, format, new ObjectTarget.Ids([other]))]).Try().Run().As()
            select (before, Assert.Single(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false)).Id, attempt)));

        Assert.Equal(missing, Assert.IsType<FolderPath>(Expect.FailedReason(result, RhinoReason.Missing).Subject));
        Assert.Equal((before, false), (after, File.Exists(path)));
    }

    [Fact]
    public async Task HiddenAndLockedObjectsArriveShownInEveryFormatAndARefusedFormatLeavesEveryFile() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath At(string name) => FilePath.From(Path.Join(folder.FullName, name)).ThrowIfFail();
        FilePath[] targets = [At("parts.obj"), At("parts.3dm"), At("kept.3dm")];
        foreach (FilePath target in targets)
            await File.WriteAllTextAsync(target, "earlier", TestContext.Current.CancellationToken);
        FolderPath absent = FolderPath.From(Path.Join(folder.FullName, "absent")).ThrowIfFail();
        using FileWriteOptions host = new();
        (Guid[] chosen, Fin<Seq<DocumentSave>> refused, string[] untouched, ObjectMode[] kept) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from hidden in IO.lift(() => Quad(doc, 0))
            from locked in IO.lift(() => Quad(doc, 5))
            from states in Calls.Accepted(() => doc.Objects.Hide(hidden, ignoreLayerMode: true) && doc.Objects.Lock(locked, ignoreLayerMode: true))
            let ids = new[] { hidden, locked }
            let objects = Some<ObjectTarget>(new ObjectTarget.Ids(toSeq(ids)))
            let files = Seq(new DocumentFile(targets[0], new FileObjWriteOptions(host), objects), new DocumentFile(targets[1], ModelFormat.Default, objects))
            from refused in doc.Write(files.Add(new DocumentFile(targets[2], ModelFormat.Default with { Backups = Some(new Backups(Some(absent))) }))).Try().Run().As()
            let untouched = folder.EnumerateFileSystemInfos().Select(static file => File.ReadAllText(file.FullName)).ToArray()
            from written in doc.Write(files.Add(new DocumentFile(targets[2], ModelFormat.Default)))
            select (ids, refused, untouched, ids.Select(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).Attributes.Mode).ToArray())));

        Assert.Equal(absent, Assert.IsType<FolderPath>(Expect.FailedReason(refused, RhinoReason.Missing).Subject));
        Assert.Equal(["earlier", "earlier", "earlier"], untouched);
        Assert.Equal([ObjectMode.Hidden, ObjectMode.Locked], kept);
        Assert.Equal(8, File.ReadLines(targets[0]).Count(static line => line.StartsWith("v ", StringComparison.Ordinal)));
        Assert.True(File.Exists(targets[0].With(FileExtension.Create(".mtl"))));
        using File3dm model = Assert.IsType<File3dm>(File3dm.Read(targets[1]));
        Assert.Equal(chosen.Order(), model.Objects.Select(static item => item.Id).Order());
        Assert.All(model.Objects, static item => Assert.Equal(ObjectMode.Normal, item.Attributes.Mode));

        static Guid Quad(RhinoDoc doc, double at) {
            using Mesh mesh = new();
            mesh.Vertices.AddVertices([new Point3d(at, 0, 0), new Point3d(at + 1, 0, 0), new Point3d(at + 1, 1, 0), new Point3d(at, 1, 0)]);
            mesh.Faces.AddFace(0, 1, 2, 3);
            return doc.Objects.AddMesh(mesh);
        }
    }

    [Fact]
    public async Task AModelAnotherRhinoHoldsKeepsItsContentAndIsNamed() {
        FilePath path = await fixtures.FileAsync("shared.3dm");
        await File.WriteAllTextAsync(path, "theirs", TestContext.Current.CancellationToken);
        await File.WriteAllTextAsync($"{path}.rhl", "someone\nelsewhere\n", TestContext.Current.CancellationToken);

        Fault<RhinoReason> refused = await Expect.FailReasonAsync(RhinoHost.Headless(doc => doc.Write([path])), RhinoReason.Taken);

        Assert.Equal((path, true), (Assert.IsType<FilePath>(refused.Subject), refused.Inner.IsSome));
        Assert.Equal("theirs", await File.ReadAllTextAsync(path, TestContext.Current.CancellationToken));
    }

    // --- [CONVERSIONS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AFailedConversionPublishesNoOutputAndOnlyContinueStartsTheNextItem(bool continueOnFailure) {
        FilePath rejected = await fixtures.FileAsync("rejected.3dm");
        FilePath next = await fixtures.FileAsync("next.3dm");
        Error failure = Error.New(nameof(AFailedConversionPublishesNoOutputAndOnlyContinueStartsTheNextItem));
        Atom<Seq<ConversionProgress>> events = Atom(Seq<ConversionProgress>());
        FileConversion bad = new(new DocumentSource.Headless(), [rejected]) { Prepare = _ => IO.fail<Unit>(failure) };
        FileConversion good = new(new DocumentSource.Headless(), [next]) { Prepare = static doc => IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)).Map(unit) };
        FileConversion[] attempted = continueOnFailure ? [bad, good] : [bad];

        Seq<Fin<Seq<DocumentSave>>> results = await RhinoHost.RunAsync(
            DocumentFiles.Convert([bad, good], step => events.SwapIO(rows => rows.Add(step)).Map(unit), continueOnFailure));

        Assert.Same(failure, results[0].RequireFailure());
        Assert.Equal((attempted.Length, false, continueOnFailure), (results.Count, File.Exists(rejected), File.Exists(next)));
        Assert.Equal(attempted.SelectMany(static (item, index) => new[] { (index, 2, item, false), (index, 2, item, true) }),
            events.Value.Map(static step => (step.Index, step.Count, step.Item, step.Result.IsSome)));
        Assert.Same(failure, Assert.Single(events.Value[1].Result.ToSeq()).RequireFailure());
    }

    [Fact]
    public async Task AModelThatWouldReplaceAFileOfAnEarlierOneFailsAloneAndLeavesItAsItWas() {
        FilePath shared = await fixtures.FileAsync("wall.3dm");
        Seq<FileConversion> models = toSeq(Enumerable.Range(1, 2)).Map(points => new FileConversion(new DocumentSource.Headless(), [shared]) {
            Prepare = doc => IO.lift(() => toSeq(Enumerable.Range(0, points)).Iter(at => ignore(doc.Objects.AddPoint(new Point3d(at, 0, 0))))),
        }).Strict();

        Seq<Fin<Seq<DocumentSave>>> results = await RhinoHost.RunAsync(DocumentFiles.Convert(models));

        Assert.True(results[0].IsSucc);
        Assert.Equal(shared, Expect.FailedReason(results[1], RhinoReason.Repeated).Subject);
        using File3dm kept = Assert.IsType<File3dm>(File3dm.Read(shared));
        Assert.Single(kept.Objects);
    }

    [Fact]
    public async Task CancellationEscapesAContinuingBatchBeforeAnyLaterPreparation() {
        Atom<Seq<ConversionProgress>> progress = Atom(Seq<ConversionProgress>());
        FileConversion cancelled = new(new DocumentSource.Headless()) { Prepare = static _ => IO.fail<Unit>(Errors.Cancelled) };
        FileConversion next = new(new DocumentSource.Headless());
        Error failure = await DocumentFiles.Convert([cancelled, next], step => progress.SwapIO(rows => rows.Add(step)).Map(unit)).RequireFailureAsync();

        Assert.True(failure.Is(Errors.Cancelled));
        Assert.DoesNotContain(progress.Value, step => step.Item == next);
        Assert.Same(cancelled, Assert.Single(progress.Value.Filter(static step => step.Result.IsNone)).Item);
    }

    // --- [IMPORTS]

    private ValueTask<FilePath> PointFileAsync(Point3d location, LengthUnit units)
        => fixtures.ModelAsync("point.3dm", model => {
            model.Settings.ModelUnits = units;
            model.Objects.AddPoint(location);
        });

    private static IO<Unit> Millimeters(RhinoDoc doc)
        => when(doc.ModelUnits != LengthUnit.Millimeters, Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: true, LengthUnit.Millimeters, scale: false))).As();

    [Fact]
    public async Task ImportingACopyIntoAnOpenedModelKeepsTheOriginalPointAndReportsOnlyTheNewIdentity() {
        Point3d location = new(2, -3, 5);
        FilePath path = await PointFileAsync(location, LengthUnit.Millimeters);
        FilePath duplicate = await fixtures.FileAsync("duplicate.3dm");
        File.Copy(path, duplicate);
        uint serial = await RhinoHost.RunAsync(new DocumentSource.Read(path).Use(doc => (
            from original in IO.lift(() => Assert.Single(doc.Objects.GetObjectList(ObjectType.Point)).Id)
            from added in doc.Read(duplicate)
            from retained in IO.lift(() => {
                Guid copy = Assert.Single(added);
                Assert.NotEqual(original, copy);
                Assert.All(new[] { original, copy }, id => Assert.Equal(location, Assert.IsType<PointObject>(doc.Objects.FindId(id)).PointGeometry.Location));
                return doc.RuntimeSerialNumber;
            }).OnMainThread
            select retained).OnMainThread));

        Assert.Null(await RhinoHost.RunOnMainThreadAsync(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(serial))));
    }

    [Theory]
    [InlineData(ReadMode.Reference, HostSetting.Enabled, UnitSystem.Millimeters)]
    [InlineData(ReadMode.Insert, HostSetting.Enabled, UnitSystem.Millimeters)]
    [InlineData(ReadMode.Import, HostSetting.Disabled, UnitSystem.Inches)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AReadWithExplicitOptionsImportsIntoTheHeadlessDocumentAndLeavesTheActiveWindowUnchanged(ReadMode mode, HostSetting scaleGeometry, UnitSystem sourceUnits) {
        Point3d location = new(3, 5, 7);
        FilePath path = await PointFileAsync(location, LengthUnit.FromKnownUnitSystem(sourceUnits));
        Point3d imported = await RhinoHost.InDocumentAsync(fixtures, active => RhinoHost.Headless(doc =>
            from units in Millimeters(doc)
            let live = new ObjectEnumeratorSettings { ReferenceObjects = true, IdefObjects = true, HiddenObjects = true, LockedObjects = true }
            let before = (active.Path, active.Modified)
            from ready in IO.lift(() => Assert.Equal(active.RuntimeSerialNumber, RhinoDoc.ActiveDoc?.RuntimeSerialNumber))
            from ids in doc.Read(new FileImport(path) { Mode = mode, ScaleGeometry = scaleGeometry })
            from found in IO.lift(() => {
                Assert.Equal(active.RuntimeSerialNumber, RhinoDoc.ActiveDoc?.RuntimeSerialNumber);
                Assert.Equal(before, (active.Path, active.Modified));
                Assert.Empty(active.Objects.GetObjectList(live));
                PointObject point = Assert.IsType<PointObject>(Assert.Single(doc.Objects.GetObjectList(live)));
                Assert.Equal(point.Id, Assert.Single(ids));
                return point.PointGeometry.Location;
            }).OnMainThread
            select found));

        RhinoHost.PointsClose(location, imported, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task ImportReportsOnlyTheNewObjectsAtTheSamePhysicalLocations() {
        FilePath path = await PointFileAsync(new Point3d(2, -3, 5), LengthUnit.Inches);
        Point3d location = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from units in Millimeters(doc)
            from prior in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from ids in doc.Read(path)
            from point in IO.lift(() => Assert.IsType<PointObject>(doc.Objects.FindId(Assert.Single(ids))).PointGeometry.Location).OnMainThread
            select point));
        RhinoHost.PointsClose(new Point3d(50.8d, -76.2d, 127d), location, RhinoMath.SqrtEpsilon);
    }
}
