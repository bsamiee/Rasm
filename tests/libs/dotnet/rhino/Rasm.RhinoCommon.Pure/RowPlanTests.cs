using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

public sealed class RowPlanTests {
    [Fact]
    public void PruningKeepsTheFirstMatchingRowAliveWhenNamesDifferOnlyInCase() {
        Seq<(int Id, string Name)> rows = [(7, "Ink"), (9, "INK"), (11, "Pencil")];
        Seq<RowPlan<(int Id, string Name), string>> changes = RowPlan.Of(rows, Seq("ink"), static row => row.Name,
            identity, StringComparer.OrdinalIgnoreCase, Prune.Purge).ThrowIfFail();

        Assert.Equal(7, Assert.Single(changes.OfType<RowPlan<(int Id, string Name), string>.Change>()).Row.Id);
        Assert.Equal(Set(9, 11), toSet(changes.OfType<RowPlan<(int Id, string Name), string>.Remove>().Select(static removed => removed.Row.Id)));
    }

    [Fact]
    public void TwoSpecificationsForTheSameRowRefuseTheWholePurge()
        => Expect.FailedReason(RowPlan.Of(Seq("Ink", "Spare"), Seq("ink", "INK"), identity, identity,
            StringComparer.OrdinalIgnoreCase, Prune.Purge), RhinoReason.Repeated);
}
