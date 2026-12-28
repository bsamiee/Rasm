using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RowsTests {
    [Fact]
    public void PruningKeepsTheFirstMatchingRowAliveWhenNamesDifferOnlyInCase()
        => Gen.Int[2, 12].Select(Gen.Int[1, 100]).Sample(static (count, start) => {
            Seq<(int Id, string Name)> matching = toSeq(Enumerable.Range(start, count).Reverse()
                .Select(static id => (Id: id, Name: int.IsEvenInteger(id) ? "INK" : "Ink")));
            Seq<(int Id, string Name)> rows = Seq((Id: 0, Name: "Pencil")) + matching;
            Seq<RowPlan<(int Id, string Name), string>> plan = RowPlan.Of(
                rows, Seq("ink"), static row => row.Name, identity, StringComparer.OrdinalIgnoreCase, Prune.Purge).ThrowIfFail();
            RowPlan<(int Id, string Name), string>.Change retained = Assert.IsType<RowPlan<(int Id, string Name), string>.Change>(plan[0]);
            Seq<int> erased = plan.Tail.Map(static row => Assert.IsType<RowPlan<(int Id, string Name), string>.Remove>(row).Row.Id);

            Assert.Equal(start + count - 1, retained.Row.Id);
            Assert.Equal(Enumerable.Range(start, count - 1).Prepend(0), erased.Order());
        });

    [Fact]
    public void TwoSpecificationsForTheSameRowRefuseTheWholePurge()
        => Expect.FailedReason(RowPlan.Of(Seq("Ink", "Spare"), Seq("ink", "INK"), identity, identity,
            StringComparer.OrdinalIgnoreCase, Prune.Purge), RhinoReason.Repeated);
}
