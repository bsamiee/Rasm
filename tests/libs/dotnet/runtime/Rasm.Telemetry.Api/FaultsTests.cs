using System.Globalization;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Telemetry.Api.Tests;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SampleReason(string Message) : IFaultReason {
    public static readonly SampleReason Invalid = new("must be positive");
    public static readonly SampleReason Unreadable = new("could not be read");
}

internal sealed record SampleValue(string Text);

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FaultsTests {

    // --- [MESSAGES]

    [Fact]
    public void MessageFormatsNullEmptyScalarReasonAndIndexUsingInvariantCulture() {
        CultureInfo previous = CultureInfo.CurrentCulture;
        try {
            CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo("de-DE");
            Assert.Equal("must be positive", Fault.Of(SampleReason.Invalid, subject: null).Message);
            Assert.Equal("\"\" must be positive", Fault.Of(SampleReason.Invalid, "").Message);
            Assert.Equal("1.5 must be positive", Fault.Of(SampleReason.Invalid, 1.5d).Message);
            Assert.Equal("1.5 must be positive at index 3", Fault.Of(SampleReason.Invalid, 1.5d, index: 3).Message);
            Assert.Equal("at index 0", new Fault<SampleReason>(Subject: null, None, Index: 0).Message);
            Assert.Equal("", new Fault<SampleReason>(Subject: null, None).Message);
            Assert.Equal("raw note", new Fault<SampleReason>("raw note", None).Message);
            Assert.Equal("\"\"", new Fault<SampleReason>("", None).Message);
        } finally {
            CultureInfo.CurrentCulture = previous;
        }
    }

    // --- [GUARDS]

    [Fact]
    public void UnlessReturnsUnitWhenTrue() =>
        Gen.Int[-10, 10].Select(Gen.Int[0, 5]).Sample(static (value, index) =>
            Assert.True(Fault.Unless(flag: true, SampleReason.Invalid, value, index).IsSucc));

    [Fact]
    public void UnlessPreservesReasonSubjectAndIndexWhenFalse() =>
        Gen.Int[-10, 10].Select(Gen.Int[0, 5]).Sample(static (value, index) => {
            Fault<SampleReason> fault = Expect.FailedReason(Fault.Unless(flag: false, SampleReason.Invalid, value, index), SampleReason.Invalid);
            Assert.Equal(value, fault.Subject);
            Assert.Equal(Some(index), fault.Index);
        });

    // --- [VALIDATION]

    [Fact]
    public void RejectionPreservesSingleMatchingFaultAndWrapsOtherErrors() {
        Fault<SampleReason> direct = Fault.Of(SampleReason.Invalid, "alpha");
        Assert.Null(Fault.Rejection(Fin.Succ(12), SampleReason.Unreadable));
        Assert.Same(direct, Fault.Rejection(Fin.Fail<int>(direct), SampleReason.Unreadable));

        Error plain = Error.New("plain failure");
        Fault<SampleReason>? wrapped = Fault.Rejection(Fin.Fail<int>(plain), SampleReason.Unreadable);
        Assert.NotNull(wrapped);
        Assert.Equal(Some(SampleReason.Unreadable), wrapped.Reason);
        Assert.Equal(typeof(int), wrapped.Subject);
        Assert.Equal(Some(plain), wrapped.Inner);

        Error combined = Error.Many(direct, Fault.Of(SampleReason.Invalid, "beta"));
        Fault<SampleReason>? multi = Fault.Rejection(Fin.Fail<int>(combined), SampleReason.Unreadable);
        Assert.NotNull(multi);
        Assert.Equal(Some(SampleReason.Unreadable), multi.Reason);
        Assert.Equal(Some(combined), multi.Inner);
    }

    [Fact]
    public void ValidateHandlesNullValidSingleFaultAndUnrelatedFailure() {
        static Fin<SampleValue> Read(string raw) =>
            raw switch {
                "bad-fault" => Fault.Of(SampleReason.Invalid, raw),
                "bad-plain" => Error.New("not a fault"),
                _ => new SampleValue(raw),
            };

        Assert.Null(Fault.Validate(value: null, Read, SampleReason.Unreadable, out SampleValue? absent));
        Assert.Null(absent);

        Assert.Null(Fault.Validate("ok", Read, SampleReason.Unreadable, out SampleValue? parsed));
        Assert.Equal(new SampleValue("ok"), parsed);

        Fault<SampleReason>? single = Fault.Validate("bad-fault", Read, SampleReason.Unreadable, out SampleValue? rejected);
        Assert.Null(rejected);
        Assert.NotNull(single);
        Assert.Equal(Some(SampleReason.Invalid), single.Reason);
        Assert.Equal("bad-fault", single.Subject);

        Fault<SampleReason>? wrapped = Fault.Validate("bad-plain", Read, SampleReason.Unreadable, out SampleValue? failed);
        Assert.Null(failed);
        Assert.NotNull(wrapped);
        Assert.Equal(Some(SampleReason.Unreadable), wrapped.Reason);
        Assert.Equal(typeof(Option<SampleValue>), wrapped.Subject);
    }
}
