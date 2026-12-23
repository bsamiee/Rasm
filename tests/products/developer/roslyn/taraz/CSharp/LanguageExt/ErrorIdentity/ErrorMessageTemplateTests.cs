using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.ErrorIdentity;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ErrorMessageTemplateTests : CSharpRuleTest<ErrorMessageTemplateRule> {
    [Fact]
    public Task AnErrorConstructorDoesNotInterpolateANamedHoleOrItsFormat()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;
        using LanguageExt.Common;

        internal sealed record Rejected(string Detail, string Tag) : Expected(Detail, 1_001);

        internal static class Failures {
            internal static Error Created() => Error.New({|TNET0811:"{key} is missing"|});
            internal static Error Expecting() => new Expected({|TNET0811:"unpaid {amount:C2}"|}, 1_001);
            internal static Error Derived() => new Rejected(Tag: "{category}", Detail: {|TNET0811:"{όνομα} is invalid"|});
            internal static Error Joined() => Error.New({|TNET0811:"{key}" + " is missing"|});
            internal static Error Escaped() => Error.New("{{key}} is missing");
            internal static Error Interpolated(string key) => Error.New($"{key} is missing");
            internal static Error Positional() => Error.New("{0} is missing");
        }
        """);
}
