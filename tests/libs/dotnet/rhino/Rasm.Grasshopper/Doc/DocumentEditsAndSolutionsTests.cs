using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Doc;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon;
using Xunit;

namespace Rasm.Grasshopper.Tests.Doc;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class DocumentEditsAndSolutionsTests {

    // --- [HISTORY]

    [Fact]
    public async Task FailedCommitRestoresBothRenamedObjectsWithoutPublishingAnUndoRecord()
        => await RhinoHost.RunAsync((
            from document in Inert
            from a in DocumentEdits.Add(document, new Relay { UserName = "source" })
            from b in DocumentEdits.Add(document, new Relay { UserName = "target" })
            from wire in DocumentEdits.Connect(a, b, ActionList.Empty)
            from before in IO.lift(() => document.Undo.CentralUndoSequence.Count())
            from failure in IO.liftAsync(() => DocumentEdits.Commit(document, new VerbNoun("Rename", "Chain"),
                actions => DocumentEdits.Rename(a, Side.Output, "edited", actions)
                    >> IO.fail<Unit>(Fault.Of(RhinoReason.Declined, "abort"))).RunSafeAsync().AsTask())
            select AssertRestored(a, b, before, document, failure)).Bracket());

    [Fact]
    public Task CancellationRestoresRenamedObjectsAndLeavesUndoHistoryUnchanged()
        => RhinoHost.RunAsync((
            from document in Inert
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from a in DocumentEdits.Add(document, new Relay { UserName = "source" })
            from b in DocumentEdits.Add(document, new Relay { UserName = "target" })
            from wire in DocumentEdits.Connect(a, b, ActionList.Empty)
            let before = document.Undo.CentralUndoSequence.Count()
            from failure in IO.liftAsync(() => Session.RunSafeAsync(DocumentEdits.Commit(document, new VerbNoun("Rename", "Chain"),
                actions => DocumentEdits.Rename(a, Side.Output, "edited", actions)
                    >> IO.liftAsync(() => source.CancelAsync().ToUnit())), source.Token))
            from restored in IO.lift(() => {
                Assert.True(failure.RequireFailure().Single<Error>().Is(Errors.Cancelled));
                Assert.Equal(("source", "target", before), (a.UserName, b.UserName, document.Undo.CentralUndoSequence.Count()));
            })
            select unit).Bracket());

    // --- [CONNECTIONS]

    [Fact]
    public async Task ConnectingTheSameEndpointsTwiceCreatesOneWireInBothDirections() {
        (Seq<Guid> inputs, Seq<Guid> outputs, Guid source, Guid target) = await RhinoHost.RunAsync((
            from document in Inert
            from a in DocumentEdits.Add(document, new Relay())
            from b in DocumentEdits.Add(document, new Relay())
            from first in DocumentEdits.Connect(a, b, ActionList.Empty)
            from second in DocumentEdits.Connect(a, b, ActionList.Empty)
            select (toSeq(b.Inputs.Forwards).Strict(), toSeq(a.Outputs.Forwards).Strict(), a.InstanceId, b.InstanceId)).Bracket());
        Assert.Equal(Seq(source), inputs);
        Assert.Equal(Seq(target), outputs);
    }

    [Fact]
    public Task ReorderingAnExistingWireRetainsBothEndpointOrdersAcrossUndoAndRedo()
        => RhinoHost.RunAsync((
            from document in Inert
            from source in DocumentEdits.Add(document, new Relay())
            from target in DocumentEdits.Add(document, new Relay())
            from otherSource in DocumentEdits.Add(document, new Relay())
            from otherTarget in DocumentEdits.Add(document, new Relay())
            from initial in DocumentEdits.Connect(otherSource, target, ActionList.Empty)
                >> DocumentEdits.Connect(source, otherTarget, ActionList.Empty)
                >> DocumentEdits.Connect(source, target, ActionList.Empty)
            from ordered in DocumentEdits.Commit(document, new VerbNoun("Reorder", "Wire"),
                actions => DocumentEdits.Connect(source, target, actions, atSource: 0, atTarget: 0))
            from reversed in IO.lift(() => {
                Assert.Equal([source.InstanceId, otherSource.InstanceId], target.Inputs.Forwards);
                Assert.Equal([target.InstanceId, otherTarget.InstanceId], source.Outputs.Forwards);
                document.Undo.Undo();
                Assert.Equal([otherSource.InstanceId, source.InstanceId], target.Inputs.Forwards);
                Assert.Equal([otherTarget.InstanceId, target.InstanceId], source.Outputs.Forwards);
                document.Undo.Redo();
                Assert.Equal([source.InstanceId, otherSource.InstanceId], target.Inputs.Forwards);
                Assert.Equal([target.InstanceId, otherTarget.InstanceId], source.Outputs.Forwards);
            })
            select unit).Bracket());

    [Fact]
    public async Task CrossDocumentConnectionFailsWithoutMutatingEitherEndpoint()
        => await RhinoHost.RunAsync((
            from left in Inert
            from right in Inert
            from a in DocumentEdits.Add(left, new Relay())
            from b in DocumentEdits.Add(right, new Relay())
            from failed in IO.liftAsync(() => DocumentEdits.Connect(a, b, ActionList.Empty).RunSafeAsync().AsTask())
            select AssertDisconnected(a, b, failed)).Bracket());

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task SpliceAndRetypeRefuseComponentParametersRatherThanRemovingThem(bool splice)
        => await RhinoHost.RunAsync((
            from document in Inert
            from component in DocumentEdits.Add(document, new Subtraction())
            let input = component.Parameters.Input(0)
            from failed in IO.liftAsync(() => (splice ? DocumentEdits.Splice(input, ActionList.Empty) : DocumentEdits.Retype(input, ActionList.Empty).Map(static _ => unit)).RunSafeAsync().AsTask())
            select AssertAttached(component, input, failed)).Bracket());

    [Fact]
    public async Task RenamePropagatesThroughFloatingRelaysButStopsAtComponentInputs() {
        (string source, string middle, string endpoint, string downstream) = await RhinoHost.RunAsync((
            from document in Inert
            from a in DocumentEdits.Add(document, new Relay { UserName = "a" })
            from b in DocumentEdits.Add(document, new Relay { UserName = "b" })
            from component in DocumentEdits.Add(document, new Subtraction())
            from c in DocumentEdits.Add(document, new Relay { UserName = "c" })
            let input = component.Parameters.Input(0)
            from first in DocumentEdits.Connect(a, b, ActionList.Empty)
            from second in DocumentEdits.Connect(b, input, ActionList.Empty)
            from third in DocumentEdits.Connect(component.Parameters.Output(0), c, ActionList.Empty)
            from changed in DocumentEdits.Rename(a, Side.Output, "renamed", ActionList.Empty)
            select (a.UserName, b.UserName, input.UserName, c.UserName)).Bracket());
        Assert.Equal(("renamed", "renamed", "renamed", "c"), (source, middle, endpoint, downstream));
    }

    // --- [SOLUTIONS]

    [Fact]
    public async Task DisabledSolutionsFailAsDeclinedAndTheSameDocumentCanSolveAfterRestoration() {
        (Fin<Solution> declined, Seq<double> output) = await RhinoHost.RunAsync((
            from placed in Subtraction.Placed([11.0], [3.0])
            from refused in Solutions.Paused([], IO.liftAsync(() => Solutions.Run(placed.Document, SolutionMode.Headless).RunSafeAsync().AsTask()))
            from solved in Solutions.Run(placed.Document, SolutionMode.Headless)
            select (refused, Subtraction.Solved(placed.Component))).Bracket());
        Assert.Equal(RhinoReason.Declined, declined.RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Equal(Seq(8.0), output);
    }

    // --- [INPUTS]

    private static IO<Document> Inert => use(static () => Document.NewInertDocument(), static held => IO.lift(held.Close));

    private static Unit AssertRestored(Relay a, Relay b, int before, Document document, Fin<Unit> result) {
        Assert.Equal(RhinoReason.Declined, result.RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Equal(("source", "target", before), (a.UserName, b.UserName, document.Undo.CentralUndoSequence.Count()));
        return unit;
    }

    private static Unit AssertDisconnected(Relay a, Relay b, Fin<Unit> result) {
        Assert.Equal(RhinoReason.Invalid, result.RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Empty(a.Outputs.Forwards);
        Assert.Empty(b.Inputs.Forwards);
        return unit;
    }

    private static Unit AssertAttached(Subtraction component, IParameter input, Fin<Unit> result) {
        Assert.Equal(RhinoReason.Invalid, result.RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Same(input, component.Parameters.Input(0));
        Assert.Same(component.Document, input.Document);
        return unit;
    }
}
