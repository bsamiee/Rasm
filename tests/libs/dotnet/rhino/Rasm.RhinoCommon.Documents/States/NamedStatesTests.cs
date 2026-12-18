using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.States;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.States;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NamedStatesTests(Fixtures fixtures) {
    [Fact]
    public async Task CancellingDuringASecondNamedSaveRestoresTheFirstAndSkipsTheRemainingSaves() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        StateName first = StateName.Validated("Steel").ThrowIfFail();
        StateName second = StateName.Validated("Glass").ThrowIfFail();
        StateName third = StateName.Validated("Timber").ThrowIfFail();

        await RhinoHost.RunAsync((
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from scope in use(() => EnvIO.New(token: source.Token))
            from original in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let replacement = doc.Objects.AddPoint(new Point3d(2d, 3d, 5d))
            from seeded in Calls.Accepted(() => doc.NamedSelections.Save(first, [original]))
            let reached = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)
            from attempt in IO.liftVAsync(() => NamedStates.Apply(doc, [
                new SelectionState(first, new ObjectTarget.Ids([replacement]), SelectionChange.Replaced),
                new SelectionState(second, new ObjectTarget.Lookup(objects => {
                    source.Cancel();
                    return [objects.FindId(replacement)];
                }), SelectionChange.Replaced),
                new SelectionState(third, new ObjectTarget.Lookup(objects => {
                    reached.SetResult();
                    return [objects.FindId(replacement)];
                }), SelectionChange.Replaced),
            ]).RunAsync(scope)).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.True(attempt.RequireFailure().Is(Errors.Cancelled));
                Assert.False(reached.Task.IsCompleted);
                Assert.Equal((string)first, Assert.Single(doc.NamedSelections.Names));
            })
            from selected in Calls.Accepted(() => doc.NamedSelections.Select(first) > 0)
            from restored in IO.lift(() => Assert.Equal(original, Assert.Single(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false)).Id))
            select unit).Bracket().OnMainThread);
    }
}
