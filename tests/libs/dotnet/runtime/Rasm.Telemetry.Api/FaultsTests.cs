using System.Globalization;
using Xunit;

namespace Rasm.Telemetry.Api.Tests;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ValidationReason(string Message) : IFaultReason {
    public static readonly ValidationReason Positive = new("must be positive");
    public static readonly ValidationReason Unreadable = new("could not be read");
    public static readonly ValidationReason Missing = new("was not provided");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FaultsTests {

    // --- [MESSAGES]

    [Fact]
    public void IndexedMeasurementsStayUnambiguousUnderACommaDecimalCulture() {
        CultureInfo previous = CultureInfo.CurrentCulture;
        try {
            CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo("de-DE");

            Assert.Equal("-1.5 must be positive at index 0", Fault.Of(ValidationReason.Positive, -1.5d, 0).Message);
        } finally {
            CultureInfo.CurrentCulture = previous;
        }
    }

    [Fact]
    public void MessageFormattingHandlesMissingSubjectPlainTextAndStructuralRefinements() {
        Fault<ValidationReason> plain = Fault<ValidationReason>.Create("plain detail");
        Fault<ValidationReason> reasonOnly = Fault.Of(ValidationReason.Missing, subject: null);
        Fault<ValidationReason> indexed = reasonOnly.At(4);
        Error cause = Error.New("root");
        Fault<ValidationReason> wrapped = Fault.Of(ValidationReason.Positive, -2).WithInner(cause);

        Assert.Equal("plain detail", plain.Message);
        Assert.Equal("was not provided", reasonOnly.Message);
        Assert.Equal("was not provided at index 4", indexed.Message);
        Assert.Equal(Some(cause), wrapped.Inner);
        Assert.Equal(["-2 must be positive", "root"], wrapped.CausalChain().Select(static item => item.Message));
        Assert.True(wrapped.HasReason(ValidationReason.Positive));
        Assert.Equal(Some(-2), wrapped.SubjectAs<int>());
        Assert.Equal(None, wrapped.SubjectAs<string>());

        IFault untyped = indexed;
        Assert.Equal(typeof(ValidationReason), untyped.ReasonType);
        Assert.Null(untyped.Subject);
        Assert.Equal(Some<IFaultReason>(ValidationReason.Missing), untyped.Reason);
        Assert.Equal(Some(4), untyped.Index);
    }

    // --- [VALIDATION]

    [Fact]
    public void MissingInputBypassesTheReaderWhileAnEmptyStringCanBeRejected() {
        Func<string, Fin<string>> read = static text => Fault.Of(ValidationReason.Unreadable, text);

        Assert.Equal((null, null), Fault.Validate(value: null, read, ValidationReason.Unreadable));
        (Fault<ValidationReason>? failure, string? item) = Fault.Validate("", read, ValidationReason.Unreadable);

        Assert.Null(item);
        Assert.NotNull(failure);
        Assert.Equal("\"\" could not be read", failure.Message);
    }

    [Fact]
    public void AFieldRefusalKeepsItsIndexInsteadOfBeingReplacedByTheReadersGeneralReason() {
        Fault<ValidationReason> refusal = Fault.Of(ValidationReason.Positive, -1, 3);

        (Fault<ValidationReason>? failure, string? value) = Fault.Validate<ValidationReason, string>("−1", _ => refusal, ValidationReason.Unreadable);

        Assert.Null(value);
        Assert.Same(refusal, failure);
    }

    [Fact]
    public void OneRecognizedFaultCannotHideASiblingFailure() {
        Error errors = Error.Many(Fault.Of(ValidationReason.Positive, -1, 0), Error.New("truncated input"));

        Fault<ValidationReason>? failure = Fault.Rejection(Fin.Fail<int>(errors), ValidationReason.Unreadable);

        Assert.NotNull(failure);
        Assert.Equal(Some(ValidationReason.Unreadable), failure.Reason);
        Assert.Equal(Some(errors), failure.Inner);
    }

    // --- [COMBINATORS]

    [Fact]
    public void GuardEvaluatesItsSubjectOnlyWhenTheConditionFails() {
        int calls = 0;

        Fin<Unit> passed = Fault.Guard(true, ValidationReason.Positive, () => ++calls).ToFin();
        Fin<Unit> failed = Fault.Guard(false, ValidationReason.Positive, () => ++calls, index: 2).ToFin();

        Assert.True(passed.IsSucc);
        Assert.Equal(1, calls);
        Fault<ValidationReason> fault = Assert.IsType<Fault<ValidationReason>>(failed.Match(Succ: static _ => Errors.None, Fail: identity));
        Assert.Equal("1 must be positive at index 2", fault.Message);
    }

    [Fact]
    public void RequireAndEnsureProduceTypedFaultsOnlyOnAbsenceOrViolation() {
        Assert.Equal(Fin.Succ(7), Fault.Require(Some(7), ValidationReason.Missing, "count"));
        Assert.True(Fault.Require(Option<int>.None, ValidationReason.Missing, "count").IsFail);
        Assert.Equal(Fin.Succ(5), Fault.Ensure(5, static value => value > 0, ValidationReason.Positive));
        Fin<int> rejected = Fault.Ensure(-3, static value => value > 0, ValidationReason.Positive, index: 1);
        Fault<ValidationReason> fault = Assert.IsType<Fault<ValidationReason>>(rejected.Match(Succ: static _ => Errors.None, Fail: identity));
        Assert.Equal("-3 must be positive at index 1", fault.Message);
    }

    [Fact]
    public void ContextualizePreservesCancellationsAndWrapsFailuresForTypedQueries() {
        Error cancelled = Error.Many(Errors.Cancelled, Errors.Cancelled);
        Error nested = Fault.Contextualize(
            Error.Many(Fault.Of(ValidationReason.Positive, -4, 0), Error.New("detail")),
            ValidationReason.Unreadable,
            "input");

        Assert.Same(cancelled, Fault.Contextualize(cancelled, ValidationReason.Unreadable, "input"));
        Assert.Equal([ValidationReason.Unreadable, ValidationReason.Positive], nested.Reasons<ValidationReason>());
        Assert.True(nested.HasReason(ValidationReason.Positive));
        Assert.True(nested.HasReason<ValidationReason>(static reason => reason == ValidationReason.Unreadable));
        Assert.False(nested.HasReason(ValidationReason.Missing));
        Assert.Equal(Some(0), nested.FindFault(ValidationReason.Positive).Bind(static fault => fault.Index));
    }
}
