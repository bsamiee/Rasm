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

public sealed class DocumentFilesTests(Fixtures fixtures) {
    private static readonly Saving s_saving = new() { Contents = FileContents.Objects };

    private async Task<FilePath> PathAsync(string name) => FilePath.From(await fixtures.PathAsync(name)).ThrowIfFail();

    private static IO<EditResult> Changed((Document Document, Component Component) graph, double stock)
        => graph.Document.Edit(("Change", "Stock"), DocumentEdit.SetData(graph.Component.Parameters.Input(0), Garden.TreeFromList([stock])));

    private static double Stock(Document document, Component component)
        => Assert.IsType<double>(Assert.Single(document.Objects.FindComponent(component.InstanceId).Parameters.Input(0).PersistentDataWeak.NonNullItems));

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
    public async Task AnEditMadeWhileTheFileIsWrittenStaysUnsaved() {
        FilePath path = await PathAsync("roof.ghz");
        (bool quiet, bool edited, string note) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>()
            from first in graph.Document.Save(path, s_saving)
            let settled = graph.Document.Modified
            from second in graph.Document.Save(path, s_saving with {
                Sidecars = Some<Action<Archive>>(archive => {
                    archive.AddText("Studio.txt", "Issue C");
                    graph.Document.Modify();
                }),
            })
            from archive in Archive.Load(path)
            select (settled, graph.Document.Modified, archive.GetText("Studio.txt"))).Bracket().OnMainThread);
        Assert.Equal((false, true, "Issue C"), (quiet, edited, note));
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
            from second in graph.Document.SaveCopy(path, s_saving with { Backup = BackupMethod.SameFolder, Stamp = Some("yyyy") })
            select kept).Bracket());
        string backup = Assert.Single(Directory.GetFiles(path.Folder.To()), static file => file.EndsWith(DocumentIO.G2BackupExtension, StringComparison.Ordinal));
        Assert.Equal(replaced, await File.ReadAllBytesAsync(backup, TestContext.Current.CancellationToken));
        Assert.NotEqual(replaced, await File.ReadAllBytesAsync(path.To(), TestContext.Current.CancellationToken));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ACopyHoldsTheUnsavedEditWithoutMovingTheOriginalOrClosingTheOpenDocument() {
        FilePath original = await PathAsync("balance.ghz");
        FilePath copy = await PathAsync("revision.ghz");
        await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([11d]))
            from saved in graph.Document.Save(original, s_saving)
            from edited in Changed(graph, 23d)
            from copied in graph.Document.SaveCopy(copy, s_saving)
            from borrowed in Document.Open(original, new Opening { Blocking = [graph.Document] }).Bracket()
            from older in Document.Open(original)
            from newer in Document.Open(copy)
            from observed in IO.lift(() => {
                Assert.Same(graph.Document, borrowed);
                Assert.Equal(original.To(), borrowed.File.Path);
                Assert.NotEqual(DocumentState.Closed, borrowed.State);
                Assert.Equal((11d, 23d), (Stock(older, graph.Component), Stock(newer, graph.Component)));
            })
            select unit).Bracket());
    }

    // --- [OPENING]

    [Theory]
    [InlineData(1, 21d, true)]
    [InlineData(2, 9d, false)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task RecoveryPrefersTheOriginalOnlyAfterItsTimestampPassesTheOneSecondMargin(int advance, double expected, bool modified) {
        FilePath original = await PathAsync("original.ghz");
        FilePath unsaved = await PathAsync("unsaved.ghz");
        (double value, bool changed, string path) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([9d]))
            from saved in graph.Document.SaveCopy(original, s_saving)
            from edited in Changed(graph, 21d)
            from kept in graph.Document.SaveCopy(unsaved, s_saving)
            from recovered in Document.Open(new SessionEntry(original.To(), wasModified: true, unsaved.To(), File.GetLastWriteTimeUtc(original.To()).AddSeconds(-advance)))
            select (Stock(recovered, graph.Component), recovered.Modified, recovered.File.Path)).Bracket());
        Assert.Equal((expected, modified, original.To()), (value, changed, path));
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
                Assert.Same(current, Assert.Single(bag.All).Head);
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

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task MergingADefinitionTwiceWiresEachCopyToItselfAndUndoRemovesOnlyTheSecond()
        => RhinoHost.RunAsync((
            from source in Definition.With<Subtraction>()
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
                Seq<WireEnds> wires = Seq(left, right).Map(static copy => new WireEnds(
                    Assert.Single(copy.Placed.OfType<Component>()).Parameters.Output(0).InstanceId, Assert.Single(copy.Placed.OfType<Relay>()).InstanceId)).Strict();
                Assert.Equal(4, document.Objects.Count);
                Assert.Equal(wires.Order(), document.Objects.AllWires.Order());
                document.Undo.Undo();
                Assert.Equal(left.Placed.Map(static item => item.InstanceId).Order(), document.Objects.Forwards.Select(static item => item.InstanceId).Order());
                Assert.Equal([wires[0]], document.Objects.AllWires);
                document.Undo.Redo();
                Assert.Equal(wires.Order(), document.Objects.AllWires.Order());
            })
            select unit).Bracket().OnMainThread);
}
