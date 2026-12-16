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

        Assert.Equal(new RowPlan<(int Id, string Name), string>.Change((7, "Ink"), "ink"), changes[0]);
        Assert.Equivalent(new[] {
            new RowPlan<(int Id, string Name), string>.Remove((9, "INK"), Prune.Purge),
            new RowPlan<(int Id, string Name), string>.Remove((11, "Pencil"), Prune.Purge),
        }, changes.Tail.ToArray(), strict: true);
    }

    [Fact]
    public void TwoSpecificationsForTheSameRowRefuseTheWholePurge()
        => Expect.FailedReason(RowPlan.Of(Seq("Ink", "Spare"), Seq("ink", "INK"), identity, identity,
            StringComparer.OrdinalIgnoreCase, Prune.Purge), RhinoReason.Repeated);
}
