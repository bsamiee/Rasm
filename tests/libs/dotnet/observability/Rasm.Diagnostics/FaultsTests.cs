using System.Globalization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Diagnostics.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record ValidationReason(string Message) : IFaultReason {
    public static readonly ValidationReason Positive = new("must be positive");
    public static readonly ValidationReason Unreadable = new("could not be read");
    public static readonly ValidationReason Missing = new("was not provided");
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FaultsTests {
    [Fact]
    public void IndexedMeasurementsStayUnambiguousUnderACommaDecimalCulture() {
        CultureInfo previous = CultureInfo.CurrentCulture;
        try {
            CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo("de-DE");

            Assert.Equal("-1.5 must be positive at index 0", Fault.Of(ValidationReason.Positive, -1.5d, 0).Message);
            Assert.Equal("((-1.5, 2.75), 0.125) must be positive", Fault.Of(ValidationReason.Positive, ((-1.5d, 2.75d), 0.125d)).Message);
        } finally {
            CultureInfo.CurrentCulture = previous;
        }
    }

    [Fact]
    public void MissingInputBypassesTheReaderWhileAnEmptyStringCanBeRejected() {
        Func<string, Fin<string>> read = static _ => Fault<ValidationReason>.Create("missing content");

        Assert.Equal((null, null), Fault.Validate(value: null, read, ValidationReason.Unreadable));
        (Fault<ValidationReason>? failure, string? item) = Fault.Validate("", read, ValidationReason.Unreadable);

        Assert.Null(item);
        Assert.Equal("\"\" could not be read", Assert.IsType<Fault<ValidationReason>>(failure).ToString());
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

        Fault<ValidationReason> failure = Assert.IsType<Fault<ValidationReason>>(Fault.Rejection(Fin.Fail<int>(errors), ValidationReason.Unreadable));
        Assert.Equal((Some(ValidationReason.Unreadable), Some(errors)), (failure.Reason, failure.Inner));
    }

    [Fact]
    public void GuardEvaluatesItsSubjectOnlyWhenTheConditionFails() {
        int calls = 0;

        Fin<Unit> passed = Fault.Guard(condition: true, ValidationReason.Positive, () => ++calls).ToFin();
        Fin<Unit> failed = Fault.Guard(condition: false, ValidationReason.Positive, () => ++calls, index: 2).ToFin();

        Assert.True(passed.IsSucc);
        Assert.Equal(1, calls);
        Fault<ValidationReason> fault = Assert.IsType<Fault<ValidationReason>>(failed.RequireFailure());
        Assert.Equal("1 must be positive at index 2", fault.Message);
    }

    [Fact]
    public void ContextualizePreservesCancellationsAndWrapsFailuresForTypedQueries() {
        Error cancelled = Error.Many(Errors.Cancelled, Errors.Cancelled);
        Error nested = Fault.Contextualize(
            Error.Many(Fault.Of(ValidationReason.Positive, -4, 0).MapReason<IFaultReason>(static reason => reason), Error.New("detail")),
            ValidationReason.Unreadable,
            "input");

        Assert.Same(cancelled, Fault.Contextualize(cancelled, ValidationReason.Unreadable, "input"));
        Assert.Equal([ValidationReason.Unreadable, ValidationReason.Positive], nested.Reasons<ValidationReason>());
        Assert.True(nested.HasReason(ValidationReason.Positive));
        Assert.True(nested.HasReason<ValidationReason>(static reason => reason == ValidationReason.Unreadable));
        Assert.False(nested.HasReason(ValidationReason.Missing));
        Assert.Equal(Some(0), nested.FindFault<IFaultReason>(ValidationReason.Positive).Bind(static fault => fault.Index));
    }
}
