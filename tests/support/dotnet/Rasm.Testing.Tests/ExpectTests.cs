using System.Globalization;
using System.Numerics;
using CsCheck;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Testing.Tests;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ProbeReason(string Message) : IFaultReason {
    public static readonly ProbeReason Missing = new("missing");
    public static readonly ProbeReason Invalid = new("invalid");
    public static readonly ProbeReason Taken = new("taken");
}

internal sealed record OtherReason(string Message) : IFaultReason {
    public static readonly OtherReason Denied = new("denied");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ExpectTests {

    // --- [FAILURES]

    [Fact]
    public void SingleIgnoresUnrelatedErrorsInAnAggregate() {
        Fault<ProbeReason> fault = Fault.Of(ProbeReason.Invalid, "entry");
        Error combined = Error.Many(Error.New("unrelated"), fault);
        Assert.Same(fault, Fin.Fail<int>(combined).RequireFailure().Single<Fault<ProbeReason>>());
    }

    [Fact]
    public void SingleRefusesTwoMatchesInsteadOfPickingOne()
        => Assert.Throws<FailException>(static () =>
            Fin.Fail<int>(Error.Many(Fault.Of(ProbeReason.Missing, "a"), Fault.Of(ProbeReason.Invalid, "b"))).RequireFailure().Single<Fault<ProbeReason>>());

    [Fact]
    public void FailuresCollectEveryMatchingLeafAcrossNestedManyErrors()
        => Gen.Int[1, 6].Select(Gen.Int[0, 4]).Sample(static (matchingCount, noiseCount) => {
            Seq<Fault<ProbeReason>> matching = toSeq(Enumerable.Range(0, matchingCount).Select(static index => Fault.Of(ProbeReason.Invalid, index, index))).Strict();
            Seq<Error> matched = matching.Map<Error>(static fault => fault);
            Seq<Error> noise = toSeq(Enumerable.Range(0, noiseCount).Select(static index => (Error)Fault.Of(OtherReason.Denied, index)));
            Error cause = Error.New("wrapped", inner: Fault.Of(ProbeReason.Invalid, "inner cause"));
            Error nested = new ManyErrors([new ManyErrors(matched.Take(1) + noise), cause, ManyErrors.Empty, new ManyErrors(matched.Tail)]);
            Assert.Collection(nested.Failures<Fault<ProbeReason>>(), [.. matching.Map<Action<Fault<ProbeReason>>>(fault => actual => Assert.Same(fault, actual))]);
        });

    [Fact]
    public void FailuresRejectSuccessEmptyManyErrorsAndUnmatchedErrors() {
        Assert.Throws<FailException>(static () => Fin.Succ(7).RequireFailure().Failures<Fault<ProbeReason>>());
        Assert.Throws<FailException>(static () => Fin.Fail<int>(ManyErrors.Empty).RequireFailure().Failures<Error>());
        Assert.Throws<FailException>(static () => Fin.Fail<int>(Fault.Of(OtherReason.Denied, "x")).RequireFailure().Failures<Fault<ProbeReason>>());
    }

    // --- [REASONS]

    [Fact]
    public void FailedReasonDistinguishesReasonsOfTheSameType() {
        Fault<ProbeReason> expected = Fault.Of(ProbeReason.Invalid, "second");
        Error combined = Error.Many(Fault.Of(ProbeReason.Missing, "first"), expected);
        Assert.Same(expected, Expect.FailedReason(Fin.Fail<int>(combined), ProbeReason.Invalid));
    }

    [Fact]
    public void FailedReasonRefusesAnotherReasonAndAReasonlessFault() {
        Assert.Throws<FailException>(static () => Expect.FailedReason(Fin.Fail<int>(Fault.Of(ProbeReason.Invalid, "a")), ProbeReason.Missing));
        Assert.Throws<FailException>(static () => Expect.FailedReason(Fin.Fail<int>(new Fault<ProbeReason>("plain", None)), ProbeReason.Missing));
        FailException wrongType = Assert.Throws<FailException>(static () => Expect.FailedReason(Fin.Fail<int>(Fault.Of(OtherReason.Denied, "b")), ProbeReason.Missing));
        Assert.Contains(ProbeReason.Missing.Message, wrongType.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void FailedReasonReportsTheExpectedReasonWhenTheOperationSucceeds() {
        const int Result = 42;
        FailException failure = Assert.Throws<FailException>(static () => Expect.FailedReason(Fin.Succ(Result), ProbeReason.Taken));
        Assert.Contains(ProbeReason.Taken.Message, failure.Message, StringComparison.Ordinal);
        Assert.Contains(Result.ToString(CultureInfo.InvariantCulture), failure.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task ARunEffectKeepsTheIdentityOfItsFaultAndOfItsThrownException() {
        Fault<ProbeReason> fault = Fault.Of(ProbeReason.Taken, "slot");
        InvalidOperationException thrown = new("boom");
        Assert.Same(fault, await Expect.FailReasonAsync(IO.fail<int>(Error.Many(Error.New("other"), fault)), ProbeReason.Taken));
        Assert.Same(thrown, (await IO.lift<int>(() => throw thrown).RequireFailureAsync()).Single<Error>().ToException());
    }

    // --- [CLOSENESS]

    [Fact]
    public void ADistanceEqualToTheToleranceIsCloseWhileOneBeyondItOrNaNIsNot() {
        Func<double, double, double> distance = static (expected, actual) => double.Abs(expected - actual);
        Expect.Close(1d, 1.25d, 0.25d, distance);
        Assert.ThrowsAny<XunitException>(() => Expect.Close(1d, 1.5d, 0.25d, distance));
        Assert.ThrowsAny<XunitException>(() => Expect.Close(1d, double.NaN, 0.25d, distance));
        Expect.Close(Vector2.Zero, new Vector2(float.MaxValue, 0f), float.MaxValue);
        Assert.ThrowsAny<XunitException>(static () => Expect.Close(Vector3.Zero, new Vector3(0f, float.Epsilon, 0f), 0d));
    }

    [Fact]
    public void ChannelComparisonReportsTheFirstDifferenceAndRejectsNonfiniteChannels() {
        Expect.Close([1f, 2f], [1.5f, 2f], 0.5f);
        Assert.ThrowsAny<XunitException>(static () => Expect.Close([1f], [-float.ScaleB(1f, -25)], 1f));
        Assert.ThrowsAny<XunitException>(static () => Expect.Close([1f], [1f, 2f], 0f));
        Assert.ThrowsAny<XunitException>(static () => {
            ReadOnlySpan<float> invalid = [float.PositiveInfinity];
            Expect.Close(invalid, invalid, 0f);
        });
        XunitException mismatch = Assert.ThrowsAny<XunitException>(static () => {
            ReadOnlySpan<Vector4> pixels = [Vector4.One, new(1f, 1f, float.NaN, 1f), Vector4.Zero];
            Expect.Close([Vector4.One, Vector4.One, Vector4.One], pixels, 0.5f);
        });
        Assert.Contains("pixels[1][2]", mismatch.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(1f, -float.Epsilon)]
    [InlineData(-float.Epsilon, 1f)]
    [InlineData(-1f, float.Epsilon)]
    [InlineData(float.Epsilon, -1f)]
    public void ChannelsRejectADistanceAboveToleranceEvenWhenSubtractionRoundsDown(float expected, float actual)
        => Assert.Throws<FailException>(() => Expect.Close([expected], [actual], 1f));

    [Theory]
    [InlineData(1f, float.Epsilon)]
    [InlineData(float.Epsilon, 1f)]
    [InlineData(-1f, -float.Epsilon)]
    [InlineData(-float.Epsilon, -1f)]
    public void ChannelsAcceptADistanceBelowToleranceEvenWhenSubtractionRoundsUp(float expected, float actual)
        => Expect.Close([expected], [actual], 1f);

    [Theory]
    [InlineData(-1f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    public void InvalidToleranceIsRejectedBeforeAnyDistanceIsMeasured(float tolerance) {
        Assert.Throws<ArgumentOutOfRangeException>(nameof(tolerance), () => Expect.Close(0d, 0d, tolerance, static (_, _) => throw new InvalidOperationException()));
        Assert.Throws<ArgumentOutOfRangeException>(nameof(tolerance), () => Expect.Close([0f], [0f], tolerance));
    }
}
