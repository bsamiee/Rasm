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

    // --- [FAILED]

    [Fact]
    public void FailedReturnsSingleDirectError() {
        Fault<ProbeReason> fault = Fault.Of(ProbeReason.Missing, "entry");
        Assert.Same(fault, Fin.Fail<int>(fault).RequireFailure().Single<Fault<ProbeReason>>());
    }

    [Fact]
    public void FailedExtractsSingleMatchingErrorFromManyErrors() {
        Fault<ProbeReason> fault = Fault.Of(ProbeReason.Invalid, "entry");
        Error combined = Error.Many(Error.New("unrelated"), fault);
        Assert.Same(fault, Fin.Fail<int>(combined).RequireFailure().Single<Fault<ProbeReason>>());
    }

    [Fact]
    public void FailedRejectsSuccessAndMultipleMatchingErrors() {
        Assert.Throws<FailException>(static () => Fin.Succ(42).RequireFailure().Single<Fault<ProbeReason>>());
        Assert.Throws<FailException>(static () => Fin.Fail<int>(Error.New("plain")).RequireFailure().Single<Fault<ProbeReason>>());
        Error duplicated = Error.Many(Fault.Of(ProbeReason.Missing, "a"), Fault.Of(ProbeReason.Invalid, "b"));
        Assert.Throws<FailException>(() => Fin.Fail<int>(duplicated).RequireFailure().Single<Fault<ProbeReason>>());
    }

    // --- [FAILED_ALL]

    [Fact]
    public void FailedAllCollectsEveryMatchingLeafAcrossNestedManyErrors() =>
        Gen.Int[1, 6].Select(Gen.Int[0, 4]).Sample(static (matchingCount, noiseCount) => {
            Seq<Fault<ProbeReason>> matching = toSeq(Enumerable.Range(0, matchingCount).Select(static index => Fault.Of(ProbeReason.Invalid, index, index))).Strict();
            Seq<Error> matched = matching.Map<Error>(static fault => fault).Strict();
            Seq<Error> noise = toSeq(Enumerable.Range(0, noiseCount).Select(static index => (Error)Fault.Of(OtherReason.Denied, index))).Strict();
            Error nested = Error.Many(Error.Many(matched.Take(1) + noise), Error.Many(matched.Tail));
            Assert.Equal(matching, Fin.Fail<int>(nested).RequireFailure().Failures<Fault<ProbeReason>>());
        });

    [Fact]
    public void FailedAllRejectsSuccessEmptyManyErrorsAndUnmatchedErrors() {
        Assert.Throws<FailException>(static () => Fin.Succ(7).RequireFailure().Failures<Fault<ProbeReason>>());
        Assert.Throws<FailException>(static () => Fin.Fail<int>(ManyErrors.Empty).RequireFailure().Failures<Error>());
        Assert.Throws<FailException>(static () => Fin.Fail<int>(Fault.Of(OtherReason.Denied, "x")).RequireFailure().Failures<Fault<ProbeReason>>());
    }

    // --- [FAILED_REASON]

    [Fact]
    public void FailedReasonFindsExpectedReasonInDirectAndManyErrors() {
        Fault<ProbeReason> missing = Fault.Of(ProbeReason.Missing, "first");
        Fault<ProbeReason> invalid = Fault.Of(ProbeReason.Invalid, "second");
        Assert.Same(missing, Expect.FailedReason(Fin.Fail<int>(missing), ProbeReason.Missing));
        Error combined = Error.Many(Error.New("noise"), missing, invalid);
        Assert.Same(invalid, Expect.FailedReason(Fin.Fail<int>(combined), ProbeReason.Invalid));
    }

    [Fact]
    public void FailedReasonRejectsWrongReasonReasonlessFaultAndSuccess() {
        Assert.Throws<FailException>(static () => Expect.FailedReason(Fin.Succ(1), ProbeReason.Missing));
        Assert.Throws<FailException>(static () => Expect.FailedReason(Fin.Fail<int>(Fault.Of(ProbeReason.Invalid, "a")), ProbeReason.Missing));
        Assert.Throws<FailException>(static () => Expect.FailedReason(Fin.Fail<int>(new Fault<ProbeReason>("plain", None)), ProbeReason.Missing));
        Assert.Throws<FailException>(static () => Expect.FailedReason(Fin.Fail<int>(Error.Many(Fault.Of(ProbeReason.Invalid, "a"), Fault.Of(ProbeReason.Taken, "b"))), ProbeReason.Missing));
    }

    // --- [ASYNC]

    [Fact]
    public async Task FailAsyncAndFailReasonAsyncCaptureExpectedAndThrownFailures() {
        Fault<ProbeReason> fault = Fault.Of(ProbeReason.Taken, "slot");
        Assert.Same(fault, (await IO.fail<int>(Error.Many(Error.New("other"), fault)).RequireFailureAsync()).Single<Fault<ProbeReason>>());
        Assert.Same(fault, await Expect.FailReasonAsync(IO.fail<int>(Error.Many(Error.New("other"), fault)), ProbeReason.Taken));
        InvalidOperationException thrown = new("boom");
        Assert.Same(thrown, ((await IO.lift<int>(() => throw thrown).RequireFailureAsync()).Single<Error>()).ToException());
        await Assert.ThrowsAsync<FailException>(static () => IO.pure(1).RequireFailureAsync());
    }
}
