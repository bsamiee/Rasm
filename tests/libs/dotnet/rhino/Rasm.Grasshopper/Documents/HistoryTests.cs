using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HistoryTests {

    // --- [FAILED_EDITS]

    public static TheoryData<Func<IParameter, DocumentEdit>, RhinoReason> BrokenEdits
        => new() {
            { static input => DocumentEdit.Splice(input), RhinoReason.Invalid },
            { static input => DocumentEdit.Retype(input), RhinoReason.Invalid },
            { static input => DocumentEdit.Connect(new Relay(), input), RhinoReason.Invalid },
            { static input => DocumentEdit.Set(new ObjectQuery(input), static (Relay owner) => owner.UserName, "oak"), RhinoReason.Mismatched },
        };

    [Theory]
    [MemberData(nameof(BrokenEdits), DisableDiscoveryEnumeration = true)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AnEditWithARefusedPartRestoresTheOthersAndKeepsTheRedoBranch(Func<IParameter, DocumentEdit> broken, RhinoReason reason)
        => _ = Expect.FailedReason(await FailedAsync(broken, TestContext.Current.CancellationToken), reason);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AnEditCancelledPartwayRestoresWhatItChangedAndKeepsTheRedoBranch() {
        using CancellationTokenSource source = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        Fin<EditResult> failed = await FailedAsync(_ => DocumentEdit.Of((_, _) => RhinoHost.CancelBeforeResume(source)), source.Token);
        Assert.True(failed.RequireFailure().Single<Error>().Is(Errors.Cancelled));
    }

    private static Task<Fin<EditResult>> FailedAsync(Func<IParameter, DocumentEdit> broken, CancellationToken token)
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>()
            let input = graph.Component.Parameters.Input(0)
            let relay = new Relay { UserName = "pine" }
            from built in graph.Document.Edit(("Place", "Stock"),
                DocumentEdit.Place(relay, PointF.Empty), DocumentEdit.Connect(relay, input), DocumentEdit.SetData(relay, Garden.TreeFromList([17d])))
            from renamed in graph.Document.Edit(("Rename", "Stock"), DocumentEdit.Rename(relay, "ash"))
            from undone in IO.lift(graph.Document.Undo.Undo).OnMainThread
            from failed in IO.liftVAsync(() => graph.Document.Edit(("Change", "Stock"),
                DocumentEdit.Rename(relay, "oak"), DocumentEdit.SetData(relay, Garden.TreeFromList([50d])), broken(input)).RunAsync(token)).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.Equal("pine", relay.UserName);
                Assert.Equal(17d, Assert.Single(relay.PersistentDataWeak.NonNullItems));
                Assert.True(Definition.Wired(relay, graph.Component.Parameters.Input(0)));
                graph.Document.Undo.Redo();
                Assert.Equal("ash", relay.UserName);
            }).OnMainThread
            select failed).Bracket());

    // --- [RECORDS]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task WithdrawingAnEarlierRecordKeepsTheLaterEditUndoableAndRedoable()
        => RhinoHost.RunAsync((
            from graph in RelayGraph.Of(2)
            let history = graph.Document.Undo
            from earlier in graph.Document.Edit(("Rename", "Left"), DocumentEdit.Rename(graph[0], "width"))
            let rename = history.FirstUndo
            from later in graph.Document.Edit(("Rename", "Right"), DocumentEdit.Rename(graph[1], "height"))
            let last = history.FirstUndo
            from refused in earlier.Withdraw
            let retained = last.Parent
            from removed in history.Withdraw(rename)
            from observed in IO.lift(() => {
                Assert.False(refused);
                Assert.Same(rename, retained);
                Assert.Equal([last], history.CentralUndoSequence);
                history.Undo();
                Assert.Equal(("width", null), (graph[0].UserName, graph[1].UserName));
                history.Redo();
                Assert.Equal(("width", "height"), (graph[0].UserName, graph[1].UserName));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task APreviewIsReplacedAndWithdrawnApartFromAnEarlierRenameOfTheSameObject()
        => RhinoHost.RunAsync((
            from graph in RelayGraph.Of(1)
            from named in graph.Document.Edit(("Rename", "Stock"), DocumentEdit.Rename(graph[0], "ash"))
            from typed in graph.Document.ReplaceEdit(None, ("Edit", "Stock"), [DocumentEdit.Rename(graph[0], "o")])
            from replaced in graph.Document.ReplaceEdit(typed, ("Edit", "Stock"), [DocumentEdit.Rename(graph[0], "oak")])
            let shown = graph[0].UserName
            from withdrawn in replaced.Traverse(static preview => preview.Withdraw).As()
            from observed in IO.lift(() => {
                Assert.Equal(("oak", Some(true), "ash"), (shown, withdrawn, graph[0].UserName));
                Assert.Equal(named.Node, Some(Assert.Single(graph.Document.Undo.CentralUndoSequence)));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task RestoringARecordMovesTheCursorOnceThroughACompoundEditAndRefusesAnotherDocumentsRecord()
        => RhinoHost.RunAsync((
            from graph in RelayGraph.Of(2)
            from other in GrasshopperHost.Inert
            let history = graph.Document.Undo
            from named in graph.Document.Edit(("Rename", "Pair"), DocumentEdit.Rename(graph[0], "first"), DocumentEdit.Rename(graph[1], "last"))
            let pair = history.FirstUndo
            from changed in graph.Document.Edit(("Rename", "First"), DocumentEdit.Rename(graph[0], "saved"))
            let rename = history.FirstUndo
            from connected in graph.Document.Edit(("Connect", "Pair"), DocumentEdit.Connect(graph[0], graph[1]))
            let connection = history.FirstUndo
            from refused in history.Restore(other.Undo.Root).Try().Run().As()
            from reverted in history.Restore(rename)
            from actions in history.Actions
            from split in IO.lift(() => {
                Assert.Same(other.Undo.Root, Expect.FailedReason(refused, RhinoReason.Missing).Subject);
                Assert.Same(pair, history.FirstUndo);
                Assert.Equal(("first", Seq<int>()), (graph[0].UserName, graph.Sources(1)));
                Assert.Equal([pair, pair, rename, connection], actions.Map(static row => row.Node));
                Assert.Equal([0, 1, 0], actions.Take(3).Map(row => graph.At(Assert.IsType<RenameAction>(row.Action).Id)));
                Assert.IsType<ConnectAction>(actions[3].Action);
            })
            from restored in history.Restore(connection)
            from final in IO.lift(() => {
                Assert.Same(connection, history.FirstUndo);
                Assert.Equal(("saved", Seq(0)), (graph[0].UserName, graph.Sources(1)));
            })
            select unit).Bracket().OnMainThread);
}
