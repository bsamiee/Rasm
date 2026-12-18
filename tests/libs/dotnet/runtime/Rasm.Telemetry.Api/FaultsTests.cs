using System.Globalization;
using CsCheck;
using Xunit;

namespace Rasm.Telemetry.Api.Tests;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ValidationReason(string Message) : IFaultReason {
    public static readonly ValidationReason Positive = new("must be positive");
    public static readonly ValidationReason Unreadable = new("could not be read");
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
    public void AFieldRefusalKeepsItsIndexInsteadOfBeingReplacedByTheReadersGeneralReason()
        => Gen.Int[0, 1000].Sample(static index => {
            Fault<ValidationReason> refusal = Fault.Of(ValidationReason.Positive, -1, index);

            (Fault<ValidationReason>? failure, string? value) = Fault.Validate<ValidationReason, string>("−1", _ => refusal, ValidationReason.Unreadable);

            Assert.Null(value);
            Assert.Same(refusal, failure);
        });

    [Fact]
    public void OneRecognizedFaultCannotHideASiblingFailure() {
        Error errors = Error.Many(Fault.Of(ValidationReason.Positive, -1, 0), Error.New("truncated input"));

        Fault<ValidationReason>? failure = Fault.Rejection(Fin.Fail<int>(errors), ValidationReason.Unreadable);

        Assert.NotNull(failure);
        Assert.Equal(Some(ValidationReason.Unreadable), failure.Reason);
        Assert.Equal(Some(errors), failure.Inner);
    }
}
