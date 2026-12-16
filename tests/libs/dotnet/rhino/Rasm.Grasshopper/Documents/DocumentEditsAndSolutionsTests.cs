using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class DocumentEditsAndSolutionsTests {

    // --- [HISTORY]

    [Fact]
    public async Task FailedCommitRestoresBothRenamedObjectsWithoutPublishingAnUndoRecord()
        => await RhinoHost.RunAsync((
            from document in Inert
            from a in Placed(document, new Relay { UserName = "source" })
            from b in Placed(document, new Relay { UserName = "target" })
            from wire in Wired(document, new WireEdit.Connect(a, b))
            from before in IO.lift(() => document.Undo.CentralUndoSequence.Count())
            from failure in IO.liftVAsync(environment => DocumentEdit.Apply(document, new VerbNoun("Rename", "Chain"),
                new DocumentEdit.Wire(new WireEdit.Rename(a, Side.Output, "edited")),
                new DocumentEdit.Effect(static _ => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, "abort")))).RunSafeAsync(environment))
            select AssertRestored(a, b, before, document, failure.Map(static _ => unit))).Bracket());

    [Fact]
    public Task CancellationRestoresRenamedObjectsAndLeavesUndoHistoryUnchanged()
        => RhinoHost.RunAsync((
            from document in Inert
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from a in Placed(document, new Relay { UserName = "source" })
            from b in Placed(document, new Relay { UserName = "target" })
            from wire in Wired(document, new WireEdit.Connect(a, b))
            let before = document.Undo.CentralUndoSequence.Count()
            from failure in IO.liftAsync(async () => {
                using EnvIO environment = EnvIO.New(token: source.Token);
                return await DocumentEdit.Apply(document, new VerbNoun("Rename", "Chain"),
                    new DocumentEdit.Wire(new WireEdit.Rename(a, Side.Output, "edited")),
                    new DocumentEdit.Effect(_ => RhinoHost.CancelBeforeResume(source))).RunAsync(environment);
            }).Try().Run().As()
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
            from a in Placed(document, new Relay())
            from b in Placed(document, new Relay())
            from first in Wired(document, new WireEdit.Connect(a, b))
            from second in Wired(document, new WireEdit.Connect(a, b))
            select (toSeq(b.Inputs.Forwards).Strict(), toSeq(a.Outputs.Forwards).Strict(), a.InstanceId, b.InstanceId)).Bracket());
        Assert.Equal(Seq(source), inputs);
        Assert.Equal(Seq(target), outputs);
    }

    [Fact]
    public Task ReorderingAnExistingWireRetainsBothEndpointOrdersAcrossUndoAndRedo()
        => RhinoHost.RunAsync((
            from document in Inert
            from source in Placed(document, new Relay())
            from target in Placed(document, new Relay())
            from otherSource in Placed(document, new Relay())
            from otherTarget in Placed(document, new Relay())
            from initial in Wired(document, new WireEdit.Connect(otherSource, target), new WireEdit.Connect(source, otherTarget), new WireEdit.Connect(source, target))
            from ordered in Wired(document, new WireEdit.Connect(source, target, AtSource: 0, AtTarget: 0))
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
            from a in Placed(left, new Relay())
            from b in Placed(right, new Relay())
            from failed in IO.liftVAsync(environment => Wired(left, new WireEdit.Connect(a, b)).RunSafeAsync(environment))
            select AssertDisconnected(a, b, failed)).Bracket());

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task SpliceAndRetypeRefuseComponentParametersRatherThanRemovingThem(bool splice)
        => await RhinoHost.RunAsync((
            from document in Inert
            from component in Placed(document, new ModularHost<Subtraction>())
            let input = component.Parameters.Input(0)
            from failed in IO.liftVAsync(environment => Wired(document, splice ? new WireEdit.Splice(input) : new WireEdit.Retype(input)).RunSafeAsync(environment))
            select AssertAttached(component, input, failed)).Bracket());

    [Fact]
    public async Task RenamePropagatesThroughFloatingRelaysButStopsAtComponentInputs() {
        (string source, string middle, string endpoint, string downstream) = await RhinoHost.RunAsync((
            from document in Inert
            from a in Placed(document, new Relay { UserName = "a" })
            from b in Placed(document, new Relay { UserName = "b" })
            from component in Placed(document, new ModularHost<Subtraction>())
            from c in Placed(document, new Relay { UserName = "c" })
            let input = component.Parameters.Input(0)
            from wired in Wired(document, new WireEdit.Connect(a, b), new WireEdit.Connect(b, input), new WireEdit.Connect(component.Parameters.Output(0), c))
            from changed in Wired(document, new WireEdit.Rename(a, Side.Output, "renamed"))
            select (a.UserName, b.UserName, input.UserName, c.UserName)).Bracket());
        Assert.Equal(("renamed", "renamed", "renamed", "c"), (source, middle, endpoint, downstream));
    }

    // --- [SOLUTIONS]

    [Fact]
    public async Task DisabledSolutionsFailAsDeclinedAndTheSameDocumentCanSolveAfterRestoration() {
        (Fin<SolutionReport> declined, Seq<double> output) = await RhinoHost.RunAsync((
            from placed in Subtraction.Placed([11.0], [3.0])
            from refused in Solutions.Paused([], IO.liftVAsync(environment => Solutions.Solve(placed.Document, SolutionMode.Headless).RunSafeAsync(environment)))
            from solved in Solutions.Solve(placed.Document, SolutionMode.Headless)
            select (refused, Subtraction.Solved(placed.Component))).Bracket());
        Assert.Equal(RhinoReason.Declined, declined.RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Equal(Seq(8.0), output);
    }

    // --- [INPUTS]

    private static IO<Document> Inert => use(static () => Document.NewInertDocument(), static held => IO.lift(held.Close));

    private static IO<T> Placed<T>(Document document, T member) where T : IDocumentObject
        => DocumentEdit.Apply(document, new VerbNoun("Place", member.Nomen.Name), new DocumentEdit.Place(new ObjectSource.Instance(member), PointF.Empty)).Map(_ => member);

    private static IO<Unit> Wired(Document document, params Seq<WireEdit> edits)
        => DocumentEdit.Apply(document, new VerbNoun("Wire", "Objects"), edits.Map(static edit => (DocumentEdit)new DocumentEdit.Wire(edit))).Map(static _ => unit);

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

    private static Unit AssertAttached(ModularHost<Subtraction> component, IParameter input, Fin<Unit> result) {
        Assert.Equal(RhinoReason.Invalid, result.RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Same(input, component.Parameters.Input(0));
        Assert.Same(component.Document, input.Document);
        return unit;
    }
}
