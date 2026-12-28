using Rhino.DocObjects;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SelectionSetTests {
    [Fact]
    public async Task ARefusedReplacementKeepsTheSelectionAndARemovalKeepsThePersistentStateOfTheRest() {
        (Guid owner, Fin<Unit> refused, Seq<int> held, Seq<int> left) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc => {
            Seq<int> States(params Seq<Guid> ids) => ids.Map(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).IsSelected(false)).Strict();
            return from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                   let other = doc.Objects.AddPoint(new Point3d(2, 3, 5))
                   let owner = doc.Objects.AddLine(Point3d.Origin, new Point3d(2, 3, 5))
                   from selected in new SelectionSet([(first, ObjectSelection.Selected), (other, ObjectSelection.Persistent)], [], []).Select(doc, SelectionChange.Replace)
                   from refused in new SelectionSet([], [], [(new GripReference.Indexed(owner, Guid.Empty, 0), ObjectSelection.Persistent)]).Select(doc, SelectionChange.Replace).Try().Run().As()
                   let held = States(first, other, owner)
                   from removed in new SelectionSet([(first, ObjectSelection.Selected)], [], []).Select(doc, SelectionChange.Exclude)
                   select (owner, refused, held, States(first, other, owner));
        }));

        Assert.Equal(new GripReference.Indexed(owner, Guid.Empty, 0), Assert.IsType<GripReference.Indexed>(Expect.FailedReason(refused, RhinoReason.Missing).Subject));
        Assert.Equal((Seq(1, 2, 0), Seq(0, 2, 0)), (held, left));
    }
}
