using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RowsTests {
    [Fact]
    public void PruningKeepsTheFirstMatchingRowAliveWhenNamesDifferOnlyInCase() {
        Seq<(int Id, string Name)> rows = [(0, "Pencil"), (3, "INK"), (2, "Ink"), (1, "ink")];

        Seq<RowPlan<(int Id, string Name), string>> plan = RowPlan.Of(
            rows, Seq("ink"), static row => row.Name, identity, StringComparer.OrdinalIgnoreCase, Prune.Purge).ThrowIfFail();

        Assert.Equal((3, "INK"), Assert.IsType<RowPlan<(int Id, string Name), string>.Change>(plan[0]).Row);
        Assert.Equal([0, 1, 2], plan.Tail.Map(static step => Assert.IsType<RowPlan<(int Id, string Name), string>.Remove>(step).Row.Id).Order());
    }

    [Fact]
    public void TwoSpecificationsForTheSameRowRefuseTheWholePurge()
        => Expect.FailedReason(RowPlan.Of(Seq("Ink", "Spare"), Seq("ink", "INK"), identity, identity,
            StringComparer.OrdinalIgnoreCase, Prune.Purge), RhinoReason.Repeated);
}
