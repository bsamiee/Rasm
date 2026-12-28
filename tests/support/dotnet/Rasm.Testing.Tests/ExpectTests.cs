using System.Numerics;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Testing.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record ProbeReason(string Message) : IFaultReason {
    public static readonly ProbeReason Missing = new("missing");
    public static readonly ProbeReason Invalid = new("invalid");
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ExpectTests {
    [Fact]
    public void AnExpectedReasonRefusesASuccessAnotherReasonAndAFaultWithoutOne() {
        Assert.Throws<FailException>(static () => Expect.FailedReason(Fin.Succ(42), ProbeReason.Missing));
        Assert.Throws<FailException>(static () => Expect.FailedReason(Fin.Fail<int>(Fault.Of(ProbeReason.Invalid, "a")), ProbeReason.Missing));
        Assert.Throws<FailException>(static () => Expect.FailedReason(Fin.Fail<int>(new Fault<ProbeReason>("plain", None)), ProbeReason.Missing));
        Assert.Throws<FailException>(static () => Expect.FailedReason(created: true, Fault.Of(ProbeReason.Missing, "a"), ProbeReason.Missing));
    }

    [Fact]
    public void ASingleFailureRefusesTwoMatches()
        => Assert.Throws<FailException>(static () =>
            Error.Many(Fault.Of(ProbeReason.Missing, "a"), Fault.Of(ProbeReason.Invalid, "b")).Single<Fault<ProbeReason>>());

    [Theory]
    [InlineData(0.25d, 0.25d, true)]
    [InlineData(0.5d, 0.25d, false)]
    [InlineData(double.NaN, 0.25d, false)]
    [InlineData(-1d, 0.25d, false)]
    [InlineData(0d, double.NaN, false)]
    [InlineData(0d, double.PositiveInfinity, false)]
    public void ADistanceIsCloseWithinAFiniteToleranceAlone(double distance, double tolerance, bool close)
        => Assert.Equal(close, Record.Exception(() => Expect.Close(0d, 0d, tolerance, (_, _) => distance)) is null);

    [Fact]
    public void PixelsRefuseAnotherLengthAnInfiniteToleranceAndNameTheFirstChannelApart() {
        Assert.Throws<FailException>(static () => Expect.Close([1f], [1f, 2f], 1f));
        Assert.Throws<FailException>(static () => Expect.Close([1f], [2f], float.PositiveInfinity));
        FailException apart = Assert.Throws<FailException>(static () => {
            ReadOnlySpan<Vector4> pixels = [Vector4.One, new(1f, 1f, float.NaN, 1f), Vector4.Zero];
            Expect.Close([Vector4.One, Vector4.One, Vector4.One], pixels, 0.5f);
        });
        Assert.Contains("pixels[1][2]", apart.Message, StringComparison.Ordinal);
    }
}
