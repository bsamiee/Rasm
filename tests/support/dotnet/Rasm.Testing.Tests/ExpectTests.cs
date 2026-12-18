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
            Seq<Error> matched = matching.Map<Error>(static fault => fault).Strict();
            Seq<Error> noise = toSeq(Enumerable.Range(0, noiseCount).Select(static index => (Error)Fault.Of(OtherReason.Denied, index))).Strict();
            Error nested = Error.Many(Error.Many(matched.Take(1) + noise), Error.Many(matched.Tail));
            Assert.Equal(matching, Fin.Fail<int>(nested).RequireFailure().Failures<Fault<ProbeReason>>());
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
    }

    [Fact]
    public void AChannelAtTheToleranceIsCloseWhileANaNChannelIsNot() {
        Expect.Close([1f, 2f], [1.5f, 2f], 0.5f);
        Assert.ThrowsAny<XunitException>(static () => Expect.Close([1f, 2f], [1f, float.NaN], 0.5f));
    }
}
