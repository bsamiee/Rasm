using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MainLoopTests {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task OneMailboxTurnKeepsTheLatestValueForEachKey() {
        Atom<Seq<HashMap<int, int>>> batches = Atom(Seq<HashMap<int, int>>());
        await RhinoHost.RunAsync(RhinoHost.Bound(
            from post in MainLoop.Mailbox<int, int>(rows => ignore(batches.Swap(prior => prior.Add(rows))).Return(unitIO))
            from messages in post(1, 2) >> post(2, 3) >> post(1, 5)
            from idle in RhinoHost.Observed(MainLoop.Idle, unitIO)
            select unit));
        Assert.Equal(HashMap((1, 5), (2, 3)), Assert.Single(batches.Value));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AThrowingPostLeavesTheRestOfItsIdleBatchToRun() {
        Point3d marker = new(2, 3, 5);
        Point3d[] placed = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from first in MainLoop.Post(IO.lift(static Unit () => throw new InvalidOperationException()))
            from second in MainLoop.Post(use(() => new Point(marker)).Bind(point => ObjectEdits.Add(doc, [new GeometryPair(point, None)])).Map(unit))
            from idle in RhinoHost.Observed(MainLoop.Idle, unitIO)
            select doc.Objects.Select(static found => Assert.IsType<PointObject>(found).PointGeometry.Location).ToArray())));
        Assert.Equal(marker, Assert.Single(placed));
    }
}
