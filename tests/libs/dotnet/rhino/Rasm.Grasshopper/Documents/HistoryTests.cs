using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.SpecialObjects;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Tests.Components;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class HistoryTests {

    // --- [RECORDS]

    [Fact]
    public Task APropertyChangeAcrossMixedOwnersRollsBackTheFirstAssignmentAndIdentifiesTheIncompatibleObject()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>()
            let relay = new Relay { UserName = "inlet" }
            from placed in IO.lift(() => Assert.True(graph.Document.Objects.Add(relay)))
            let both = new ObjectQuery.Ids(relay.InstanceId, graph.Component.InstanceId)
            let rename = ObjectChange.Setting(static (Relay owner) => owner.UserName, "edited")
            from refused in DocumentEdit.Apply(graph.Document, ("Rename", "Inputs"), new DocumentEdit.Change(both, rename)).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.Equal((graph.Component.InstanceId, typeof(Relay)), Expect.FailedReason(refused, RhinoReason.Mismatched).Subject);
                Assert.Equal("inlet", relay.UserName);
                Assert.Empty(graph.Document.Undo.CentralUndoSequence);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task ReplayingAGroupRestoresExactlyItsMembersAndTheirReverseMembership()
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            let left = new Relay()
            let right = new Relay()
            let outside = new Relay()
            from initial in IO.lift(() => Assert.All([left, outside, right], row => Assert.True(document.Objects.Add(row))))
            let members = new ObjectQuery.Ids(right.InstanceId, left.InstanceId, right.InstanceId)
            from grouped in DocumentEdit.Apply(document, ("Group", "Pair"), new DocumentEdit.Change(members, new ObjectChange.Grouped("bay", None)))
            let bay = Assert.IsType<GroupObject>(Assert.Single(grouped.Placed))
            let parents = new ObjectQuery.Related(members, Relationship.Groups)
            let contents = new ObjectQuery.Related(new ObjectQuery.Ids(bay.InstanceId), Relationship.Content)
            from observed in IO.lift(() => {
                Assert.Same(bay, Assert.Single(parents.Find(document)));
                Assert.Empty(document.Objects.ContainingGroups(outside.InstanceId));
                document.Undo.Undo();
                Assert.Empty(parents.Find(document));
                Assert.Null(document.Objects.Find(bay.InstanceId));
                document.Undo.Redo();
                Assert.Equal(bay.InstanceId, Assert.Single(parents.Find(document)).InstanceId);
                Assert.Equal(new[] { left.InstanceId, right.InstanceId }.Order(), contents.Find(document).Map(static row => row.InstanceId).Order());
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task WithdrawingAnEarlierRecordKeepsTheLaterEditUndoableAndRedoable()
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            let left = new Relay { UserName = "left" }
            let right = new Relay { UserName = "right" }
            from built in DocumentEdit.Apply(document, ("Build", "Pair"),
                new DocumentEdit.Place(new ObjectSource.Instance(left), PointF.Empty),
                new DocumentEdit.Place(new ObjectSource.Instance(right), new PointF(200, 0)))
            let placement = document.Undo.FirstUndo
            from earlier in DocumentEdit.Apply(document, ("Rename", "Left"),
                new DocumentEdit.Change(new ObjectQuery.Ids(left.InstanceId), new ObjectChange.Named("width")))
            let rename = document.Undo.FirstUndo
            from later in DocumentEdit.Apply(document, ("Rename", "Right"),
                new DocumentEdit.Change(new ObjectQuery.Ids(right.InstanceId), new ObjectChange.Named("height")))
            let last = document.Undo.FirstUndo
            from refused in earlier.Withdraw
            from retained in IO.lift(() => {
                Assert.False(refused);
                Assert.Same(rename, last.Parent);
            })
            from removed in DocumentHistory.Withdraw(document.Undo, rename)
            from observed in IO.lift(() => {
                Assert.False(document.Undo.Root.IsDescendantNode(rename));
                Assert.Same(last, document.Undo.FirstUndo);
                Assert.Equal(("width", "height"), (left.UserName, right.UserName));
                document.Undo.Undo();
                Assert.Equal("right", right.UserName);
                Assert.Same(placement, document.Undo.FirstUndo);
                document.Undo.Redo();
                Assert.Equal(("width", "height"), (left.UserName, right.UserName));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task RestoringAcrossACompoundEditKeepsEveryActionWithItsOwnerOnBothSidesOfTheCursor()
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            let left = new Relay { UserName = "first" }
            let right = new Relay { UserName = "last" }
            let history = document.Undo
            from placed in DocumentEdit.Apply(document, ("Build", "Pair"),
                new DocumentEdit.Place(new ObjectSource.Instance(left), PointF.Empty),
                new DocumentEdit.Place(new ObjectSource.Instance(right), new PointF(200, 0)))
            let pair = history.FirstUndo
            from changed in DocumentEdit.Apply(document, ("Rename", "First"),
                new DocumentEdit.Change(new ObjectQuery.Ids(left.InstanceId), new ObjectChange.Named("saved")))
            let rename = history.FirstUndo
            from connected in DocumentEdit.Apply(document, ("Connect", "Pair"), new DocumentEdit.Wire(new WireEdit.Connect(left, right)))
            let connection = history.FirstUndo
            from reverted in DocumentHistory.Restore(history, rename)
            from actions in DocumentHistory.Actions(history)
            from split in IO.lift(() => {
                Assert.Equal("first", left.UserName);
                Assert.Empty(right.Inputs.Forwards);
                Assert.Same(pair, history.FirstUndo);
                Assert.Equal([pair, pair, rename, connection], actions.Map(static row => row.Node));
                Assert.Equal(left.InstanceId, Assert.IsType<CreateObjectAction>(actions[0].Action).InstanceId);
                Assert.Equal(right.InstanceId, Assert.IsType<CreateObjectAction>(actions[1].Action).InstanceId);
                Assert.Equal(left.InstanceId, Assert.IsType<RenameAction>(actions[2].Action).Id);
                WireData wire = Assert.IsType<ConnectAction>(actions[3].Action).Wire;
                Assert.Equal((left.InstanceId, right.InstanceId), (wire.Source, wire.Target));
            })
            from restored in DocumentHistory.Restore(history, connection)
            from final in IO.lift(() => {
                Assert.Equal("saved", left.UserName);
                Assert.True(Definition.Wired(left, right));
                Assert.Same(connection, history.FirstUndo);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task RestoringAForeignNodeReportsThatNodeAndLeavesTheRedoBranchAvailable()
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            from other in GrasshopperHost.Inert
            let relay = new Relay()
            from placed in DocumentEdit.Apply(document, ("Place", "Relay"), new DocumentEdit.Place(new ObjectSource.Instance(relay), PointF.Empty))
            from foreign in DocumentEdit.Apply(other, ("Place", "Other"), new DocumentEdit.Place(new ObjectSource.Instance(new Relay()), PointF.Empty))
            let node = other.Undo.FirstUndo
            from undone in IO.lift(document.Undo.Undo)
            from refused in DocumentHistory.Restore(document.Undo, node).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.Same(node, Expect.FailedReason(refused, RhinoReason.Missing).Subject);
                Assert.Empty(document.Objects.Forwards);
                document.Undo.Redo();
                Assert.IsType<Relay>(document.Objects.Find(relay.InstanceId));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task CancellationAfterAssignmentRestoresTheLastSolvableInputsWithoutAnUndoStep() {
        (Fin<Applied> failure, double difference, int history) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([17d]), Garden.TreeFromList([3d]))
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from cancelled in IO.liftVAsync(() => DocumentEdit.Apply(graph.Document, ("Change", "Balance"),
                new DocumentEdit.Assign(graph.Component.Parameters.Input(0), Garden.TreeFromList([50d])),
                new DocumentEdit.Effect(_ => {
                    IParameter input = graph.Component.Parameters.Input(1);
                    return (new PersistentDataAction(input, Guid.NewGuid()),
                        IO.lift(() => ignore(input.PersistentDataWeak = Garden.TreeFromList([19d]))) >> RhinoHost.CancelBeforeResume(source));
                })).RunAsync(source.Token)).Try().Run().As()
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            select (cancelled, Assert.Single(Definition.Output<double>(graph.Component).AllItems), graph.Document.Undo.CentralUndoSequence.Count())).Bracket());
        Assert.True(failure.RequireFailure().Single<Error>().Is(Errors.Cancelled));
        Assert.Equal((14d, 0), (difference, history));
    }

    // --- [WIRES]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ARefusedLastWireRollsBackTheEarlierRenameAndKeepsTheRedoBranch() {
        (Fin<Applied> refused, string[] names, string redone) = await RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            from other in GrasshopperHost.Inert
            let a = new Relay { UserName = "source" }
            let b = new Relay { UserName = "target" }
            let foreign = new Relay()
            from placed in DocumentEdit.Apply(document, ("Build", "Chain"),
                new DocumentEdit.Place(new ObjectSource.Instance(a), PointF.Empty),
                new DocumentEdit.Place(new ObjectSource.Instance(b), new PointF(200, 0)),
                new DocumentEdit.Wire(new WireEdit.Connect(a, b)))
            from added in DocumentEdit.Apply(other, ("Place", "Other"), new DocumentEdit.Place(new ObjectSource.Instance(foreign), PointF.Empty))
            from changed in DocumentEdit.Apply(document, ("Rename", "Target"),
                new DocumentEdit.Change(new ObjectQuery.Ids(b.InstanceId), new ObjectChange.Named("saved")))
            from undone in IO.lift(document.Undo.Undo)
            from failed in DocumentEdit.Apply(document, ("Extend", "Chain"),
                new DocumentEdit.Wire(new WireEdit.Rename(a, Side.Output, "edited")),
                new DocumentEdit.Wire(new WireEdit.Connect(b, foreign))).Try().Run().As()
            let prior = new[] { a.UserName, b.UserName }
            from restored in IO.lift(document.Undo.Redo)
            select (failed, prior, b.UserName)).Bracket().OnMainThread);
        _ = Expect.FailedReason(refused, RhinoReason.Invalid);
        Assert.Equal(["source", "target"], names);
        Assert.Equal("saved", redone);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AConnectionCannotPublishUndoInADocumentThatOwnsNeitherEndpoint()
        => RhinoHost.RunAsync((
            from owner in GrasshopperHost.Inert
            from other in GrasshopperHost.Inert
            let source = new Relay()
            let target = new Relay()
            from placed in DocumentEdit.Apply(owner, ("Place", "Pair"),
                new DocumentEdit.Place(new ObjectSource.Instance(source), PointF.Empty),
                new DocumentEdit.Place(new ObjectSource.Instance(target), new PointF(200, 0)))
            from failed in DocumentEdit.Apply(other, ("Wire", "Pair"),
                new DocumentEdit.Wire(new WireEdit.Connect(source, target))).Try().Run().As()
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(failed, RhinoReason.Invalid);
                Assert.Empty(source.Outputs.Forwards);
                Assert.Empty(target.Inputs.Forwards);
                Assert.Empty(other.Undo.CentralUndoSequence);
            })
            select unit).Bracket());

    [Fact]
    public Task MovingAnExistingWireAtOneEndPreservesTheOtherOrderThroughUndoAndRedo()
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            let source = new Relay()
            let target = new Relay()
            let otherSource = new Relay()
            let otherTarget = new Relay()
            from initial in IO.lift(() => {
                Assert.All([source, target, otherSource, otherTarget], relay => Assert.True(document.Objects.Add(relay)));
                Assert.True(Connections.Connect(otherSource, target, ActionList.Empty));
                Assert.True(Connections.Connect(source, otherTarget, ActionList.Empty));
                Assert.True(Connections.Connect(source, target, ActionList.Empty));
            })
            from ordered in DocumentEdit.Apply(document, ("Reorder", "Wire"), new DocumentEdit.Wire(new WireEdit.Connect(source, target, AtTarget: 0)))
            from repeated in DocumentEdit.Apply(document, ("Reconnect", "Wire"), new DocumentEdit.Wire(new WireEdit.Connect(source, target)))
            from reversed in IO.lift(() => {
                Assert.True(repeated.Node.IsNone);
                Assert.Equal([source.InstanceId, otherSource.InstanceId], target.Inputs.Forwards);
                Assert.Equal([otherTarget.InstanceId, target.InstanceId], source.Outputs.Forwards);
                document.Undo.Undo();
                Assert.Equal([otherSource.InstanceId, source.InstanceId], target.Inputs.Forwards);
                Assert.Equal([otherTarget.InstanceId, target.InstanceId], source.Outputs.Forwards);
                document.Undo.Redo();
                Assert.Equal([source.InstanceId, otherSource.InstanceId], target.Inputs.Forwards);
                Assert.Equal([otherTarget.InstanceId, target.InstanceId], source.Outputs.Forwards);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task SplicingAFanOutReplacesTheMiddleAtEveryEndpointAndOneUndoRestoresIt()
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            let a = new Relay()
            let b = new Relay()
            let middle = new Relay()
            let x = new Relay()
            let y = new Relay()
            let prior = new Relay()
            from initial in IO.lift(() => {
                Assert.All([a, b, middle, x, y, prior], relay => Assert.True(document.Objects.Add(relay)));
                Assert.True(Connections.Connect(prior, x, ActionList.Empty));
                Assert.True(Connections.Connect(b, middle, ActionList.Empty));
                Assert.True(Connections.Connect(a, middle, ActionList.Empty));
                Assert.True(Connections.Connect(middle, y, ActionList.Empty));
                Assert.True(Connections.Connect(middle, x, ActionList.Empty));
            })
            from spliced in DocumentEdit.Apply(document, ("Splice", "Fan"), new DocumentEdit.Wire(new WireEdit.Splice(middle)))
            from inspected in IO.lift(() => {
                Assert.Null(document.Objects.Find(middle.InstanceId));
                Assert.Equal([prior.InstanceId, b.InstanceId, a.InstanceId], x.Inputs.Forwards);
                Assert.Equal([b.InstanceId, a.InstanceId], y.Inputs.Forwards);
                Assert.All([a, b], source => Assert.Equal([y.InstanceId, x.InstanceId], source.Outputs.Forwards));
                document.Undo.Undo();
                IParameter restored = Assert.IsType<IParameter>(document.Objects.Find(middle.InstanceId), exactMatch: false);
                Assert.Equal([b.InstanceId, a.InstanceId], restored.Inputs.Forwards);
                Assert.Equal([y.InstanceId, x.InstanceId], restored.Outputs.Forwards);
                Assert.Equal([prior.InstanceId, middle.InstanceId], x.Inputs.Forwards);
            })
            select unit).Bracket().OnMainThread);

    public static TheoryData<Func<IParameter, WireEdit>> DestructiveEdits
        => new() {
            static parameter => new WireEdit.Splice(parameter),
            static parameter => new WireEdit.Retype(parameter),
        };

    [Theory]
    [MemberData(nameof(DestructiveEdits), DisableDiscoveryEnumeration = true)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ReplacingAFloatingParameterRefusesAComponentPortEvenWhenWired(Func<IParameter, WireEdit> edit) {
        (Fin<Applied> result, bool wired) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>()
            let input = graph.Component.Parameters.Input(0)
            let source = new Relay()
            from connected in DocumentEdit.Apply(graph.Document, ("Wire", "Input"),
                new DocumentEdit.Place(new ObjectSource.Instance(source), PointF.Empty), new DocumentEdit.Wire(new WireEdit.Connect(source, input)))
            from refused in DocumentEdit.Apply(graph.Document, ("Replace", "Input"),
                new DocumentEdit.Wire(edit(input))).Try().Run().As()
            select (refused, Definition.Wired(source, graph.Component.Parameters.Input(0)))).Bracket());
        _ = Expect.FailedReason(result, RhinoReason.Invalid);
        Assert.True(wired);
    }
}
