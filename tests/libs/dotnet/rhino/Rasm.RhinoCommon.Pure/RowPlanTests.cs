using Rasm.RhinoCommon.Document.Tables;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RowPlanTests {
    [Fact]
    public void RowsPlanClassifiesCreateChangeRemoveAndRejectsDuplicates() {
        Seq<string> existing = ["Keep", "drop"];
        Seq<string> wanted = ["keep", "add"];
        Seq<RowPlan<string, string>> retained = [
            new RowPlan<string, string>.Change("Keep", "keep"),
            new RowPlan<string, string>.Create("add"),
        ];

        Assert.Equal(retained, Rows.Plan(existing, wanted, identity, identity, StringComparer.OrdinalIgnoreCase, None).ThrowIfFail());
        Assert.All(Prune.Items, prune => Assert.Equal(retained.Add(new RowPlan<string, string>.Remove("drop", prune)),
            Rows.Plan(existing, wanted, identity, identity, StringComparer.OrdinalIgnoreCase, prune).ThrowIfFail()));

        _ = Expect.FailedReason(Rows.Plan(existing, ["dup", "DUP"], identity, identity, StringComparer.OrdinalIgnoreCase, None), RhinoReason.Repeated);
    }
}
