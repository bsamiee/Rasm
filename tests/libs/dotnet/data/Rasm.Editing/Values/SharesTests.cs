using CsCheck;
using Rasm.Editing.Values;
using Rasm.Testing;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SharesTests {
    private static Shares Clays => Shares.Of([62d, 18d, 14d, 6d]).ThrowIfFail();

    // --- [TYPED]

    [Fact]
    public void AShareTakenToTheWholeAndBackReturnsTheOthersAsTheyWere()
        => Holds([0.62d, 0.18d, 0.14d, 0.06d], Clays.With(0, 1d).Bind(static mix => mix.With(0, 0.62d)));

    [Fact]
    public void AShareSetToZeroByHandStaysThereWhenAnotherGivesWay()
        => Holds([0.62d, 0d, 0.266d, 0.114d], Clays.With(1, 0d).Bind(static mix => mix.With(0, 1d)).Bind(static mix => mix.With(0, 0.62d)));

    [Fact]
    public void SharesThatWereNeverAboveZeroSplitWhatIsLeftEvenly()
        => Holds([0.4d, 0.3d, 0.3d], Shares.Of([1d, 0d, 0d]).Bind(static mix => mix.With(0, 0.4d)));

    [Fact]
    public void ATypedShareStopsAtWhatHeldRowsLeave()
        => Holds([0.62d, 0.38d, 0d, 0d], Clays.Holding(0, held: true).Bind(static mix => mix.With(1, 0.9d)));

    // --- [ROWS]

    [Fact]
    public void AnAddedRowTakesItsShareEvenWhereEveryOtherIsHeld()
        => Holds([0.45d, 0.45d, 0.1d], Shares.Of([1d, 1d]).Bind(static mix => mix.Holding(0, held: true)).Bind(static mix => mix.Holding(1, held: true)).Bind(static mix => mix.Added(0.1d)));

    [Fact]
    public void ARemovedRowGivesItsPartToTheFreeOnesInProportion()
        => Holds([0.62d, 0.285d, 0.095d], Clays.Holding(0, held: true).Bind(static mix => mix.Without(2)));

    [Fact]
    public void ABoundaryTradesWithItsNeighborAloneAndStopsAtNothing()
        => Holds([0.8d, 0d, 0.14d, 0.06d], Clays.Traded(0, 0.5d));

    [Fact]
    public void ABoundaryBesideAHeldRowIsRefused() => Expect.FailedReason(Clays.Holding(1, held: true).Bind(static mix => mix.Traded(0, 0.1d)), EditingReason.ReadOnly);

    [Fact]
    public void AnySequenceOfEditsLeavesPartsOfOneAndTheTotalOfItsWeights()
        => Gen.Select(Gen.Int[0, 4], Gen.Int[0, 4], Gen.Double[0d, 1d]).Array[1, 40].Sample(static edits => {
            Shares mixed = toSeq(edits).Fold(Clays, static (held, edit) => (edit.Item1 switch {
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

    // --- [READINGS]

    [Fact]
    public void WeightsNobodyEditedReturnInTheirOwnScale() => Assert.Equal(Seq(6d, 1d), Shares.Of([6d, 1d]).ThrowIfFail().Weights);

    [Theory]
    [InlineData(new[] { 62d, 18d, 14d, 6d }, 9, new[] { 5, 2, 1, 1 })]
    [InlineData(new[] { 97d, 1d, 1d, 1d }, 10, new[] { 7, 1, 1, 1 })]
    [InlineData(new[] { 90d, 0d, 9d, 1d }, 5, new[] { 3, 0, 1, 1 })]
    public void WholeUnitsAddUpToTheTotalWithOneForEveryShareAboveZero(double[] weights, int total, int[] expected)
        => Assert.Equal(toSeq(expected), Shares.Of(toSeq(weights)).Bind(mix => mix.Apportioned(total)).ThrowIfFail());

    [Fact]
    public void FewerUnitsThanSharesAboveZeroAreRefused() => Expect.FailedReason(Clays.Apportioned(3), EditingReason.Unfit);

    [Fact]
    public void HalfwayToAnotherMixIsTheMeanOfBothParts()
        => Holds([0.81d, 0.09d, 0.07d, 0.03d], Clays.Toward(Shares.Of([1d, 0d, 0d, 0d]).ThrowIfFail(), 0.5f).ToFin(Fault.Of(EditingReason.Missing, nameof(Shares.Toward))));

    private static void Holds(double[] expected, Fin<Shares> mix)
        => Expect.Close(toSeq(expected), mix.ThrowIfFail().Rows.Map(static row => row.Part).Strict(), 1e-12d,
            static (left, right) => left.Count == right.Count ? left.Zip(right, static (low, high) => double.Abs(high - low)).Max(0d) : double.PositiveInfinity);
}
