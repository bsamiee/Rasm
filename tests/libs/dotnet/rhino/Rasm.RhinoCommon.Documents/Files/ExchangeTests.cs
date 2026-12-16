using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Files;

public sealed class ExchangeTests(Fixtures fixtures) {
    [Fact]
    public async Task ExportingASubsetPreservesTheOriginalSelectionAndExcludesItFromTheCopy() {
        FilePath path = FilePath.From(Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "subset.3dm")).ThrowIfFail();
        (Guid chosen, Guid original, Guid selected, string before, string after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from original in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from chosen in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5)))
            from selected in Products.Accepted(() => doc.Objects.Select(original))
            let before = doc.Path
            from exported in Exchange.Write(doc, new WriteTarget.Copy(path), ModelFormat.Default, new ObjectTarget.Ids([chosen]))
            select (chosen, original, Assert.Single(doc.Objects.GetSelectedObjects(false, false)).Id, before, doc.Path)));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal(chosen, Assert.Single(saved.Objects).Id);
        Assert.Equal((original, before), (selected, after));
    }

    [Fact]
    public async Task ARefusedScopedWriteRestoresSelectionBeforeReturningTheFailure() {
        FilePath path = FilePath.From(Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "copy.3dm")).ThrowIfFail();
        (Guid before, Guid after, Fin<FileWritten> result) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from before in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from other in IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 2, 3)))
            from selected in Products.Accepted(() => doc.Objects.Select(before))
            from attempt in Exchange.Write(doc, new WriteTarget.Copy(path), ModelFormat.Default with { Autosave = Some(false) },
                new ObjectTarget.Ids([other])).Try().runFin.As()
            select (before, Assert.Single(doc.Objects.GetSelectedObjects(false, false)).Id, attempt)));

        Expect.FailedReason(result, RhinoReason.Unavailable);
        Assert.Equal(before, after);
        Assert.False(File.Exists(path));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ManagedSaveAsStillChangesTheSaveTargetWhenTextureEmbeddingIsSpecified(bool textures) {
        FilePath path = FilePath.From(Path.Combine((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "revision.3dm")).ThrowIfFail();
        (Guid added, string target) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from first in Exchange.Write(doc, new WriteTarget.SaveAs(path), ModelFormat.Default with { Textures = Some(textures) })
            select (point, doc.Path)));

        using File3dm saved = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.Equal((added, textures), (Assert.Single(saved.Objects).Id, saved.Settings.SaveTextureBitmapsInFile));
        Assert.Equal(path.To(), target);
    }

    [Theory]
    [InlineData(OnFailure.Stop)]
    [InlineData(OnFailure.Continue)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AFailedConversionPublishesNoOutputAndOnlyContinueStartsTheNextItem(OnFailure policy) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath rejected = FilePath.From(Path.Combine(folder.FullName, "rejected.3dm")).ThrowIfFail();
        FilePath next = FilePath.From(Path.Combine(folder.FullName, "next.3dm")).ThrowIfFail();
        Error failure = Error.New("Invalid source");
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
        Assert.Equal(results.AsEnumerable().Index().SelectMany(static row => new[] { (row.Index, true), (row.Index, false) }),
            events.Value.Map(static step => (step.Index, step is ConversionProgress.Started)));
    }
}
