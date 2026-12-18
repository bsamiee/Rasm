using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.ErrorIdentity;

public sealed class ErrorMessageTemplateTests : CodeFixVerifier<ErrorMessageTemplateRule, CSharpCodeFix, CSharpCodeFixTest<ErrorMessageTemplateRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AnErrorConstructorDoesNotInterpolateANamedHoleOrItsFormat()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;
        using LanguageExt.Common;

        internal sealed record Rejected(string Detail, string Tag) : Expected(Detail, 1_001);

        internal static class Failures {
            internal static Error Created() => Error.New({|TRZ1018:"{key} is missing"|});
            internal static Error Expecting() => new Expected({|TRZ1018:"unpaid {amount:C2}"|}, 1_001);
            internal static Error Derived() => new Rejected(Tag: "{category}", Detail: {|TRZ1018:"{όνομα} is invalid"|});
            internal static Error Joined() => Error.New({|TRZ1018:"{key}" + " is missing"|});
            internal static Error Escaped() => Error.New("{{key}} is missing");
            internal static Error Interpolated(string key) => Error.New($"{key} is missing");
            internal static Error Positional() => Error.New("{0} is missing");
        }
        """);
}
