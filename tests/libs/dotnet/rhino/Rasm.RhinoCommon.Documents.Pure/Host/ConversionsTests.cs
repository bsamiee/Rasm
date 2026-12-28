using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Testing;
using Xunit;
using static NodaTime.Duration;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Host;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ConversionsTests {
    [Fact]
    public void AFrameCountNeverRoundsAwayAPartialStep()
        => Gen.Int[2, 100_000].Select(Gen.Int[0, 1_000_000]).Sample(static (step, count) => {
            long span = (long)step * count;
            Assert.Equal(count, Conversions.Whole(FromNanoseconds(span), FromNanoseconds(step)).ThrowIfFail());
            Expect.FailedReason(Conversions.Whole(FromNanoseconds(span + 1), FromNanoseconds(step)), RhinoReason.OutOfRange);
        });

    [Fact]
    public void AFrameCountReachesTheLargestIntegerButCannotWrapPastIt() {
        Assert.Equal(int.MaxValue, Conversions.Whole(FromNanoseconds(int.MaxValue), Epsilon).ThrowIfFail());
        Expect.FailedReason(Conversions.Whole(FromNanoseconds(int.MaxValue) + Epsilon, Epsilon), RhinoReason.OutOfRange);
    }

    [Theory]
    [InlineData(-3L, 1L)]
    [InlineData(-2L, -1L)]
    [InlineData(1L, 0L)]
    public void AFrameCountRefusesANegativeSpanAndANonPositiveStep(long span, long step)
        => Expect.FailedReason(Conversions.Whole(FromNanoseconds(span), FromNanoseconds(step)), RhinoReason.OutOfRange);
}
