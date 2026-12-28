using Rasm.RhinoCommon.Documents.Objects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SelectionTests {
    [Fact]
    public async Task ARefusedReplacementKeepsTheSelectionAndARemovalKeepsThePersistentStateOfTheRest() {
        (Guid owner, Fin<Unit> refused, (int, int) held, (int, int) left) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc => {
            (int, int) States(Guid first, Guid second) => (doc.Objects.FindId(first).IsSelected(false), doc.Objects.FindId(second).IsSelected(false));
            return from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                   let other = doc.Objects.AddPoint(new Point3d(2, 3, 5))
                   let owner = doc.Objects.AddLine(Point3d.Origin, new Point3d(2, 3, 5))
                   from selected in new Selection([(first, ObjectSelection.Selected), (other, ObjectSelection.Persistent)], [], []).Select(doc, SelectionChange.Replaced)
                   from refused in new Selection([], [], [new GripReference.Indexed(owner, Guid.Empty, 0)]).Select(doc, SelectionChange.Replaced).Try().Run().As()
                   let held = States(first, other)
                   from removed in new Selection([(first, ObjectSelection.Selected)], [], []).Select(doc, SelectionChange.Removed)
                   select (owner, refused, held, States(first, other));
        }));

        Assert.Equal(new GripReference.Indexed(owner, Guid.Empty, 0), Assert.IsType<GripReference.Indexed>(Expect.FailedReason(refused, RhinoReason.Missing).Subject));
        Assert.Equal(((1, 2), (0, 2)), (held, left));
    }
}
