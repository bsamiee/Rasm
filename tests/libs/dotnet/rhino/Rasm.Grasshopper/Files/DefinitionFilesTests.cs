using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.UI.Canvas;
using Grasshopper2.Undo;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Files;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.Grasshopper.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DefinitionFilesTests(Fixtures fixtures) {
    private static readonly Saving s_saving = new() { Contents = FileContents.Objects };

    private async Task<FilePath> PathAsync(string name) => FilePath.From(await fixtures.PathAsync(name)).ThrowIfFail();

    private static IO<EditResult> Changed((Document Document, Component Component) graph, double stock)
        => graph.Document.Edit(("Change", "Stock"), DocumentEdit.SetData(graph.Component.Parameters.Input(0), Garden.TreeFromList([stock])));

    private static IO<double> Difference(Document document, Component original)
        => Definition.Solved<double>((document, document.Objects.FindComponent(original.InstanceId))).Map(static solved => Assert.Single(solved));

    // --- [SAVING]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ASaveThatFailsHalfwayKeepsTheLastGoodFileAndTheUnsavedEdit() {
        FilePath path = await PathAsync("facade.ghz");
        (Fin<Unit> failed, byte[] good, bool modified) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([11d]))
            from first in graph.Document.Save(path, s_saving)
            from kept in IO.lift(() => File.ReadAllBytes(path.To()))
            from edited in Changed(graph, 23d)
            from second in graph.Document.Save(path, s_saving with {
                Sidecars = Some<Action<Archive>>(static _ => throw new IOException("The disk is full")),
            }).Try().Run().As()
            select (second, kept, graph.Document.Modified)).Bracket());
        Assert.Equal(path, Expect.FailedReason(failed, RhinoReason.Unwritable).Subject);
        Assert.True(modified);
        Assert.Equal(good, await File.ReadAllBytesAsync(path.To(), TestContext.Current.CancellationToken));
        Assert.Equal([path.To()], Directory.GetFiles(path.Folder.To()));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ABackupHoldsTheReplacedFileBesideTheNewOne() {
        FilePath path = await PathAsync("tower.ghz");
        byte[] replaced = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([8d]))
            from first in graph.Document.SaveCopy(path, s_saving)
            from kept in IO.lift(() => File.ReadAllBytes(path.To()))
            from edited in Changed(graph, 80d)
            from second in graph.Document.SaveCopy(path, s_saving with {
                Backup = BackupMethod.SameFolder,
                Stamp = Some("yyyy"),
                Sidecars = Some<Action<Archive>>(static archive => archive.AddText("Studio.txt", "Issue C")),
            })
            select kept).Bracket());
        string backup = Assert.Single(Directory.GetFiles(path.Folder.To()), static file => file.EndsWith(DocumentIO.G2BackupExtension, StringComparison.Ordinal));
        Assert.Equal(replaced, await File.ReadAllBytesAsync(backup, TestContext.Current.CancellationToken));
        Assert.NotEqual(replaced, await File.ReadAllBytesAsync(path.To(), TestContext.Current.CancellationToken));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ACopyContainsTheUnsavedEditWithoutMovingTheOriginalOrClosingABorrowedDocument() {
        FilePath original = await PathAsync("balance.ghz");
        FilePath copy = await PathAsync("revision.ghz");
        await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([11d]), Garden.TreeFromList([7d]))
            from saved in graph.Document.Save(original, s_saving)
            from edited in Changed(graph, 23d)
            from copied in graph.Document.SaveCopy(copy, s_saving)
            from borrowed in Document.Open(original, new Opening { Blocking = [graph.Document] }).Bracket()
            from older in Document.Open(original)
            from newer in use(() => {
                DocumentIO reader = new(document: null, trackFiles: false, reportErrors: false, retainRoot: false, resolvePlugins: false);
                Assert.True(reader.Open(copy.To()));
                return reader.Document;
            }, static document => IO.lift(document.Close).OnMainThread)
            from first in Difference(older, graph.Component)
            from second in Difference(newer, graph.Component)
            from observed in IO.lift(() => {
                Assert.Same(graph.Document, borrowed);
                Assert.Equal(original.To(), borrowed.File.Path);
                Assert.NotEqual(DocumentState.Closed, borrowed.State);
                Assert.Equal((4d, 16d), (first, second));
            })
            select unit).Bracket());
    }

    // --- [OPENING]

    [Theory]
    [InlineData(1, 17d, true)]
    [InlineData(2, 5d, false)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task RecoveryPrefersTheOriginalOnlyAfterItsTimestampPassesTheOneSecondMargin(int advance, double expected, bool modified) {
        string original = await fixtures.PathAsync("original.ghz");
        string unsaved = await fixtures.PathAsync("unsaved.ghz");
        (double value, bool changed, string path) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([9d]), Garden.TreeFromList([4d]))
            from entry in IO.lift(() => {
                DocumentIO writer = new(graph.Document, trackFiles: false, reportErrors: false, retainRoot: false, resolvePlugins: false);
                Assert.True(writer.SaveCopy(original, FileContents.Objects));
                graph.Component.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromList([21d]);
                Assert.True(writer.SaveCopy(unsaved, FileContents.Objects));
                return new SessionEntry(original, wasModified: true, unsaved, File.GetLastWriteTimeUtc(original).AddSeconds(-advance));
            }).OnMainThread
            from recovered in Document.Open(entry)
            let state = recovered.Modified
            from difference in Difference(recovered, graph.Component)
            select (difference, state, recovered.File.Path)).Bracket());
        Assert.Equal((expected, modified, original), (value, changed, path));
    }

    [Fact]
    public async Task AMissingFileReportsItsPathWithoutReplacingTheCurrentDocument() {
        FilePath path = await PathAsync("absent.ghz");
        await RhinoHost.RunAsync((
            from current in GrasshopperHost.Inert
            let bag = new DocumentBag(current)
            from failed in Document.Open(path, new Opening { Bag = Some(bag) }).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.Equal(path.To(), Expect.FailedReason(failed, RhinoReason.Missing).Subject);
                Assert.Same(current, bag.Current);
                Assert.Single(bag.All);
            })
            select unit).Bracket().OnMainThread);
    }

    [Fact]
    public async Task ATruncatedDefinitionIsReportedAsUnreadable() {
        Fin<Document> failed = await RhinoHost.RunSafeAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([9d]), Garden.TreeFromList([5d]))
            let archive = GrasshopperIO.DataBase.Node.Create(nameof(Document))
            from stored in IO.lift(() => graph.Document.Store(archive, FileContents.Objects))
            let bytes = GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null)
            from broken in use(() => new MemoryStream(bytes, 0, bytes.Length / 2, writable: false))
            from reopened in Document.Open(broken)
            select reopened).Bracket());
        _ = Expect.FailedReason(failed, RhinoReason.Unreadable);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task ReturningAChildInvokesOnlyTheRequestedHandlerAndCannotPopItsParentFirst(bool accept)
        => RhinoHost.RunAsync((
            from parent in GrasshopperHost.Inert
            let bag = new DocumentBag(parent)
            from child in Document.Open(IO.lift(Document.NewInactiveDocument), new Opening { Bag = Some(bag), Parent = Some(parent) })
            from released in Scopes.Released(child.Close)
            let decisions = Atom(Seq<bool>())
            from handlers in IO.lift(() => {
                Assert.True(bag.RegisterAcceptHandler(child, _ => decisions.Swap(static rows => rows.Add(true))));
                Assert.True(bag.RegisterRejectHandler(child, _ => decisions.Swap(static rows => rows.Add(false))));
            })
            from failed in bag.Return(parent, accept).Try().Run().As()
            from untouched in IO.lift(() => {
                Assert.Equal(parent.Identity, Expect.FailedReason(failed, RhinoReason.Missing).Subject);
                Assert.Same(child, bag.Current);
                Assert.Empty(decisions.Value);
            })
            from returned in bag.Return(child, accept)
            from observed in IO.lift(() => {
                Assert.Same(parent, bag.Current);
                Assert.Equal(accept, Assert.Single(decisions.Value));
            })
            select unit).Bracket().OnMainThread);

    // --- [MERGING]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task MergingTheSameDefinitionTwiceKeepsBothCopiesWiredLocallyAndUndoRemovesOnlyTheSecond()
        => RhinoHost.RunAsync((
            from source in Definition.With<Subtraction>(Garden.TreeFromList([13d]), Garden.TreeFromList([2d]))
            from wired in IO.lift(() => {
                Relay output = new();
                Assert.True(source.Document.Objects.Add(output, new PointF(320, 0)));
                Assert.True(Connections.Connect(source.Component.Parameters.Output(0), output, ActionList.Empty));
            })
            from content in source.Document.Capture(ObjectQuery.Everything)
            from document in GrasshopperHost.Inert
            from left in document.Edit(("Merge", "Left"), DocumentEdit.Merge(content, new PointF(-300, 20)))
            from right in document.Edit(("Merge", "Right"), DocumentEdit.Merge(content, new PointF(300, 20)))
            from observed in IO.lift(() => {
                Assert.Equal(4, document.Objects.Count);
                Seq<WireEnds> wires = Seq(left, right).Map(copy => {
                    Component component = Assert.Single(copy.Placed.OfType<Component>());
                    Relay relay = Assert.Single(copy.Placed.OfType<Relay>());
                    IParameter port = component.Parameters.Output(0);
                    Assert.True(Definition.Wired(port, relay));
                    Assert.NotEqual(source.Component.InstanceId, component.InstanceId);
                    return new WireEnds(port.InstanceId, relay.InstanceId);
                }).Strict();
                document.Undo.Undo();
                Assert.Equal(left.Placed.Map(static item => item.InstanceId).Order(), document.Objects.Forwards.Select(static item => item.InstanceId).Order());
                Assert.Equal([wires[0]], document.Objects.AllWires);
                document.Undo.Redo();
                Assert.Equal(wires.Order(), document.Objects.AllWires.Order());
            })
            select unit).Bracket().OnMainThread);
}
