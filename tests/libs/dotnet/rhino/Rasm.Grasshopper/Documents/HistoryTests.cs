using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HistoryTests {

    // --- [FAILED_EDITS]

    [Fact]
    public Task APropertyChangeAcrossMixedOwnersRollsBackTheFirstAssignmentAndIdentifiesTheIncompatibleObject()
        => RhinoHost.RunOnMainThreadAsync(
            from graph in Definition.With<Subtraction>()
            let relay = new Relay { UserName = "inlet" }
            from placed in IO.lift(() => Assert.True(graph.Document.Objects.Add(relay)))
            from refused in graph.Document.Edit(("Rename", "Inputs"),
                DocumentEdit.Set(Seq(relay.InstanceId, graph.Component.InstanceId), static (Relay owner) => owner.UserName, "edited")).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.Equal((graph.Component.InstanceId, typeof(Relay)), Expect.FailedReason(refused, RhinoReason.Mismatched).Subject);
                Assert.Equal("inlet", relay.UserName);
                Assert.Empty(graph.Document.Undo.CentralUndoSequence);
            })
            select unit);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ASecondDocumentCannotPlaceAttachOrEditAForeignParameter()
        => RhinoHost.RunOnMainThreadAsync(
            from owner in RelayGraph.Of(1)
            from other in Definition.With<Subtraction>()
            let input = Assert.IsType<IParameter<double>>(other.Component.Parameters.Input(0), exactMatch: false)
            from failed in other.Document.Edit(("Transfer", nameof(Relay)), DocumentEdit.Place(owner[0], PointF.Empty)).Try().Run().As()
            from inserted in other.Document.Edit(("Add", nameof(Relay)), DocumentEdit.AddParameter(other.Component, owner[0], Side.Input, 0)).Try().Run().As()
            from changed in owner.Document.Edit(("Set", input.Nomen.Name), DocumentEdit.SetData(input, static before => before)).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.Equal(owner[0].InstanceId, Expect.FailedReason(failed, RhinoReason.Declined).Subject);
                Assert.Equal(owner[0].InstanceId, Expect.FailedReason(inserted, RhinoReason.Declined).Subject);
                _ = Expect.FailedReason(changed, RhinoReason.Invalid);
                Assert.Same(owner[0], owner.Document.Objects.Find(owner[0].InstanceId));
                Assert.Null(other.Document.Objects.Find(owner[0].InstanceId));
                Assert.Same(input, other.Component.Parameters.Input(0));
            })
            select unit);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task CancellationAfterAssignmentRestoresTheLastSolvableInputsWithoutAnUndoStep() {
        (Fin<EditResult> failure, Seq<double> difference, int history) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([17d]), Garden.TreeFromList([3d]))
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from cancelled in IO.liftVAsync(() => graph.Document.Edit(("Change", "Balance"),
                DocumentEdit.SetData(graph.Component.Parameters.Input(0), Garden.TreeFromList([50d])),
                DocumentEdit.Of((_, actions) => {
                    IParameter input = graph.Component.Parameters.Input(1);
                    actions.Add(new PersistentDataAction(input, Guid.NewGuid()));
                    return IO.lift(() => ignore(input.PersistentDataWeak = Garden.TreeFromList([19d]))) >> RhinoHost.CancelBeforeResume(source);
                })).RunAsync(source.Token)).Try().Run().As()
            from solved in Definition.Solved<double>(graph)
            select (cancelled, solved, graph.Document.Undo.CentralUndoSequence.Count())).Bracket());
        Assert.True(failure.RequireFailure().Single<Error>().Is(Errors.Cancelled));
        Assert.Equal((Seq(14d), 0), (difference, history));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ARefusedLastWireRollsBackTheEarlierRenameAndKeepsTheRedoBranch()
        => RhinoHost.RunOnMainThreadAsync(
            from graph in RelayGraph.Of(Seq("source", "target").Map(static name => new Relay { UserName = name }).Strict(), (0, 1))
            from other in RelayGraph.Of(1)
            from changed in graph.Document.Edit(("Rename", "Target"), DocumentEdit.Rename(graph[1], "saved"))
            from undone in IO.lift(graph.Document.Undo.Undo)
            from refused in graph.Document.Edit(("Extend", "Chain"), DocumentEdit.Rename(graph[0], "edited"), DocumentEdit.Connect(graph[1], other[0])).Try().Run().As()
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(refused, RhinoReason.Invalid);
                Assert.Equal(("source", "target"), (graph[0].UserName, graph[1].UserName));
                graph.Document.Undo.Redo();
                Assert.Equal("saved", graph[1].UserName);
            })
            select unit);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ARefusedReplacementRestoresThePreviousPreviewAndLeavesItWithdrawable()
        => RhinoHost.RunOnMainThreadAsync(
            from graph in RelayGraph.Of(Seq(new Relay { UserName = "ash" }))
            from other in RelayGraph.Of(1)
            from preview in graph.Document.ReplaceEdit(None, ("Edit", "Stock"), [DocumentEdit.Rename(graph[0], "oak")])
            let held = Assert.Single(preview.ToSeq())
            from refused in graph.Document.ReplaceEdit(preview, ("Edit", "Stock"),
                [DocumentEdit.Rename(graph[0], "elm"), DocumentEdit.Connect(graph[0], other[0])]).Try().Run().As()
            from restored in IO.lift(() => {
                _ = Expect.FailedReason(refused, RhinoReason.Invalid);
                Assert.Equal("oak", graph[0].UserName);
                Assert.Same(Assert.Single(held.Node.ToSeq()), Assert.Single(graph.Document.Undo.CentralUndoSequence));
            })
            from withdrawn in held.Withdraw
            from observed in IO.lift(() => {
                Assert.True(withdrawn);
                Assert.Equal("ash", graph[0].UserName);
                Assert.Empty(graph.Document.Undo.CentralUndoSequence);
                Assert.Null(graph.Document.Undo.FirstRedo);
            })
            select unit);

    [Fact]
    public Task ClearingABlankExpressionDisablesItAndUndoRestoresBothFields()
        => RhinoHost.RunOnMainThreadAsync(
            from graph in RelayGraph.Of(1)
            let relay = graph[0]
            from set in graph.Document.Edit(("Set", "Expression"), DocumentEdit.SetExpression(new ObjectQuery(relay), Some("x + 1")))
            from cleared in graph.Document.Edit(("Clear", "Expression"), DocumentEdit.SetExpression(new ObjectQuery(relay), Some("  ")))
            from observed in IO.lift(() => {
                Assert.Null(relay.ExpressionText);
                Assert.False(relay.ExpressionEnabled);
                graph.Document.Undo.Undo();
                Assert.Equal("x + 1", relay.ExpressionText);
                Assert.True(relay.ExpressionEnabled);
            })
            select unit);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ASliderSetByAnEditMovesItsGripToItsOwnStepAndUndoPutsBothBack()
        => RhinoHost.RunOnMainThreadAsync(
            from document in GrasshopperHost.Inert
            let slider = new NumberSliderObject("height", new UiNumber(1, 2m, 0m, 10m))
            let held = fun(() => (slider.InternalNumber.Value, Assert.Single(slider.PersistentData.NonNullItems)))
            from placed in IO.lift(() => Assert.True(document.Objects.Add(slider)))
            from rejected in document.Edit(("Set", "Height"), DocumentEdit.SetData(slider, Garden.TreeFromList([double.MaxValue]))).Try().Run().As()
            from unchanged in IO.lift(() => {
                _ = Expect.FailedReason(rejected, RhinoReason.OutOfRange);
                Assert.Equal((2m, 2d), held());
                Assert.Empty(document.Undo.CentralUndoSequence);
            })
            from moved in document.Edit(("Set", "Height"), DocumentEdit.SetData(slider, Garden.TreeFromList([7.26d])))
            from observed in IO.lift(() => {
                Assert.Equal((7.3m, 7.3d), held());
                document.Undo.Undo();
                Assert.Equal((2m, 2d), held());
            })
            from exact in document.Edit(("Set", "Height"), DocumentEdit.SetData(slider, Garden.TreeFromList([7.2500000000000001m])))
            from rounded in IO.lift(() => Assert.Equal((7.3m, 7.3d), held()))
            select unit);

    // --- [RECORDS]

    [Fact]
    public Task ReplayingAGroupRestoresExactlyItsMembersAndTheirReverseMembership()
        => RhinoHost.RunOnMainThreadAsync(
            from graph in RelayGraph.Of(3)
            let members = new ObjectQuery(Seq(graph[2].InstanceId, graph[0].InstanceId, graph[2].InstanceId))
            let parents = members.Related(Relationship.Groups)
            from grouped in graph.Document.Edit(("Group", "Pair"), DocumentEdit.Group(members, "bay"))
            let bay = Assert.IsType<GroupObject>(Assert.Single(grouped.Placed))
            from observed in IO.lift(() => {
                Assert.Same(bay, Assert.Single(parents.Find(graph.Document)));
                Assert.Empty(graph.Document.Objects.ContainingGroups(graph[1].InstanceId));
                graph.Document.Undo.Undo();
                Assert.Empty(parents.Find(graph.Document));
                Assert.Null(graph.Document.Objects.Find(bay.InstanceId));
                graph.Document.Undo.Redo();
                Assert.Equal(bay.InstanceId, Assert.Single(parents.Find(graph.Document)).InstanceId);
                Assert.Equal([0, 2], new ObjectQuery(Seq(bay.InstanceId)).Related(Relationship.Content).Find(graph.Document).Map(member => graph.At(member.InstanceId)).Order());
            })
            select unit);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task WithdrawingAnEarlierRecordKeepsTheLaterEditUndoableAndRedoable()
        => RhinoHost.RunOnMainThreadAsync(
            from document in GrasshopperHost.Inert
            let left = new Relay { UserName = "left" }
            let right = new Relay { UserName = "right" }
            let history = document.Undo
            from built in document.Edit(("Build", "Pair"), DocumentEdit.Place(left, PointF.Empty), DocumentEdit.Place(right, new PointF(200, 0)))
            let placement = history.FirstUndo
            from earlier in document.Edit(("Rename", "Left"), DocumentEdit.Rename(left, "width"))
            let rename = history.FirstUndo
            from later in document.Edit(("Rename", "Right"), DocumentEdit.Rename(right, "height"))
            let last = history.FirstUndo
            from refused in earlier.Withdraw
            let retained = last.Parent
            from removed in history.Withdraw(rename)
            from observed in IO.lift(() => {
                Assert.False(refused);
                Assert.Same(rename, retained);
                Assert.False(history.Root.IsDescendantNode(rename));
                Assert.Same(last, history.FirstUndo);
                Assert.Equal(("width", "height"), (left.UserName, right.UserName));
                history.Undo();
                Assert.Equal("right", right.UserName);
                Assert.Same(placement, history.FirstUndo);
                history.Redo();
                Assert.Equal(("width", "height"), (left.UserName, right.UserName));
            })
            select unit);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task APreviewIsReplacedAndWithdrawnApartFromAnEarlierRenameOfTheSameObject()
        => RhinoHost.RunOnMainThreadAsync(
            from graph in RelayGraph.Of(1)
            from named in graph.Document.Edit(("Rename", "Stock"), DocumentEdit.Rename(graph[0], "ash"))
            from typed in graph.Document.ReplaceEdit(None, ("Edit", "Stock"), [DocumentEdit.Rename(graph[0], "o")])
            from replaced in graph.Document.ReplaceEdit(typed, ("Edit", "Stock"), [DocumentEdit.Rename(graph[0], "oak")])
            from stale in graph.Document.ReplaceEdit(typed, ("Edit", "Stock"), []).Try().Run().As()
            let shown = graph[0].UserName
            from withdrawn in replaced.Traverse(static preview => preview.Withdraw).As()
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(stale, RhinoReason.Mismatched);
                Assert.Equal(("oak", Some(value: true), "ash"), (shown, withdrawn, graph[0].UserName));
                Assert.Equal(named.Node, Some(Assert.Single(graph.Document.Undo.CentralUndoSequence)));
            })
            select unit);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ReturningToTheInitialValueRemovesThePreviewAndRestoresEverySelectedObject()
        => RhinoHost.RunOnMainThreadAsync(
            from graph in RelayGraph.Of(2)
            let pair = new ObjectQuery(Seq(graph[0].InstanceId, graph[1].InstanceId))
            from grouped in graph.Document.Edit(("Rename", "Pair"), DocumentEdit.Rename(pair, "pine"))
            from editing in graph.Document.ReplaceEdit(None, ("Edit", "Pair"), [DocumentEdit.Rename(pair, "elm")])
            from displayed in IO.lift(() => {
                Assert.Equal(("elm", "elm"), (graph[0].UserName, graph[1].UserName));
                Assert.Equal(2, Assert.Single(editing.ToSeq()).ActionCount);
            })
            from reset in graph.Document.ReplaceEdit(editing, ("Edit", "Pair"), [])
            from restored in IO.lift(() => {
                Assert.True(reset.IsNone);
                Assert.Equal(("pine", "pine"), (graph[0].UserName, graph[1].UserName));
                Assert.Same(Assert.Single(grouped.Node.ToSeq()), graph.Document.Undo.FirstUndo);
                Assert.Null(graph.Document.Undo.FirstRedo);
            })
            select unit);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task RestoringAcrossACompoundEditKeepsEveryActionWithItsOwnerOnBothSidesOfTheCursor()
        => RhinoHost.RunOnMainThreadAsync(
            from document in GrasshopperHost.Inert
            let left = new Relay { UserName = "first" }
            let right = new Relay { UserName = "last" }
            let history = document.Undo
            from placed in document.Edit(("Build", "Pair"), DocumentEdit.Place(left, PointF.Empty), DocumentEdit.Place(right, new PointF(200, 0)))
            let pair = history.FirstUndo
            from changed in document.Edit(("Rename", "First"), DocumentEdit.Rename(left, "saved"))
            let rename = history.FirstUndo
            from connected in document.Edit(("Connect", "Pair"), DocumentEdit.Connect(left, right))
            let connection = history.FirstUndo
            from reverted in history.Restore(rename)
            from actions in history.Actions
            from split in IO.lift(() => {
                Assert.Equal("first", left.UserName);
                Assert.Empty(right.Inputs.Forwards);
                Assert.Same(pair, history.FirstUndo);
                Assert.Equal([pair, pair, rename, connection], actions.Map(static row => row.Node));
                Assert.Equal([left.InstanceId, right.InstanceId], actions.Take(2).Map(static row => Assert.IsType<CreateObjectAction>(row.Action).InstanceId));
                Assert.Equal(left.InstanceId, Assert.IsType<RenameAction>(actions[2].Action).Id);
                WireData wire = Assert.IsType<ConnectAction>(actions[3].Action).Wire;
                Assert.Equal((left.InstanceId, right.InstanceId), (wire.Source, wire.Target));
            })
            from restored in history.Restore(connection)
            from final in IO.lift(() => {
                Assert.Equal("saved", left.UserName);
                Assert.True(Definition.Wired(left, right));
                Assert.Same(connection, history.FirstUndo);
            })
            select unit);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task RestoringAForeignNodeReportsThatNodeAndLeavesTheRedoBranchAvailable()
        => RhinoHost.RunOnMainThreadAsync(
            from document in GrasshopperHost.Inert
            from other in GrasshopperHost.Inert
            let relay = new Relay()
            from placed in document.Edit(("Place", "Relay"), DocumentEdit.Place(relay, PointF.Empty))
            from foreign in other.Edit(("Place", "Other"), DocumentEdit.Place(new Relay(), PointF.Empty))
            let node = other.Undo.FirstUndo
            from undone in IO.lift(document.Undo.Undo)
            from refused in document.Undo.Restore(node).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.Same(node, Expect.FailedReason(refused, RhinoReason.Missing).Subject);
                Assert.Empty(document.Objects.Forwards);
                document.Undo.Redo();
                Assert.IsType<Relay>(document.Objects.Find(relay.InstanceId));
            })
            select unit);
}
