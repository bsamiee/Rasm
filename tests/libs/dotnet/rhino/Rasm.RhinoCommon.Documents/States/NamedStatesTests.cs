using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.States;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.States;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NamedStatesTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task CancellingDuringASecondNamedSaveRestoresTheFirstAndSkipsTheRemainingSaves() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        StateName first = StateName.Validated("Steel").ThrowIfFail();
        StateName second = StateName.Validated("Glass").ThrowIfFail();
        StateName third = StateName.Validated("Timber").ThrowIfFail();

        await RhinoHost.RunAsync((
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from scope in use(() => EnvIO.New(token: source.Token))
            from original in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from replacement in IO.lift(() => doc.Objects.AddPoint(new Point3d(2d, 3d, 5d)))
            from seeded in Calls.Accepted(() => doc.NamedSelections.Save(first, [original]))
            from reached in atomIO(Seq<StateName>())
            from attempt in NamedStates.Apply(doc, [
                new SelectionState(first, new ObjectTarget.Ids([replacement]), SelectionChange.Replaced),
                new SelectionState(second, new ObjectTarget.Lookup(objects => {
                    reached.Swap(names => names.Add(second));
                    source.Cancel();
                    return [objects.FindId(replacement)];
                }), SelectionChange.Replaced),
                new SelectionState(third, new ObjectTarget.Lookup(objects => {
                    reached.Swap(names => names.Add(third));
                    return [objects.FindId(replacement)];
                }), SelectionChange.Replaced),
            ]).Scoped(Some(scope)).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.True(attempt.RequireFailure().Is(Errors.Cancelled));
                Assert.Equal(second, Assert.Single(reached.Value));
                Assert.Equal((string)first, Assert.Single(doc.NamedSelections.Names));
            })
            from selected in Calls.Accepted(() => doc.NamedSelections.Select(first) > 0)
            from restored in IO.lift(() => Assert.Equal(original, Assert.Single(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false)).Id))
            select unit).Bracket().OnMainThread);
    }
}
