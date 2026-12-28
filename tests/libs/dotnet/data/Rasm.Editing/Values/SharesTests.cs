using CsCheck;
using Rasm.Editing.Values;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SharesTests {
    [Fact]
    public void AnySequenceOfEditsLeavesPartsOfOneAndTheTotalOfItsWeights()
        => Gen.Select(Gen.Int[0, 4], Gen.Int[0, 4], Gen.Double[0d, 1d]).Array[1, 40].Sample(static edits => {
            Shares mixed = toSeq(edits).Fold(Shares.Of([62d, 18d, 14d, 6d]).ThrowIfFail(), static (held, edit) => (edit.Item1 switch {
                0 => held.With(edit.Item2, edit.Item3),
                1 => held.Traded(edit.Item2, edit.Item3 - 0.5d),
                2 => held.Holding(edit.Item2, edit.Item3 > 0.5d),
                3 => held.Without(edit.Item2),
                _ => held.Added(edit.Item3),
            }).IfFail(held));

            Assert.All(mixed.Rows, static row => Assert.InRange(row.Part, 0d, 1d));
            Assert.Equal(1d, mixed.Rows.Sum(static row => row.Part), tolerance: 1e-9d);
            Assert.Equal(100d, mixed.Weights.Sum(static weight => weight), tolerance: 1e-7d);
        });
}
