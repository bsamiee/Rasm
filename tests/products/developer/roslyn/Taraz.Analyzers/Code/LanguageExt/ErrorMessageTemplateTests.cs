using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ErrorMessageTemplateTests : CSharpAnalyzerVerifier<ErrorMessageTemplateRule> {
    [Fact]
    public Task ReportsAPlaceholderLiteralInEveryErrorConstruction() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using LanguageExt.Common;

        internal sealed record Rejected(string Message) : Expected(Message, 1_001);

        internal static class Failures {
            internal static Error Created() => Error.New({|#0:"{key} is missing"|});
            internal static Error Expecting() => new Expected({|#1:"{key} is missing"|}, 1_001);
            internal static Error Derived() => new Rejected({|#2:"{name} is invalid"|});
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("\"{key} is missing\""),
        Diagnostic().WithLocation(1).WithArguments("\"{key} is missing\""),
        Diagnostic().WithLocation(2).WithArguments("\"{name} is invalid\""));

    [Fact]
    public Task KeepsInterpolatedMessagesPositionalBracesAndOtherCalls() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using LanguageExt.Common;

        internal static class Failures {
            internal static Error Interpolated(string key) => Error.New($"{key} is missing");
            internal static Error Positional() => Error.New("{0} is missing");
            internal static string Formatted(string key) => string.Format("{key} {0}", key);
        }
        """);
}
