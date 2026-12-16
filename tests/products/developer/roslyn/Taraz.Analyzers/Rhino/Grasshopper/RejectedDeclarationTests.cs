extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RejectedDeclarationTests : CSharpAnalyzerVerifier<RejectedDeclarationRule> {
    [Fact]
    public Task ReportsAMeritConversionThatReturnsAValue() => VerifyAnalyzerAsync(
        """
        using Grasshopper2.Types.Conversion;

        public static class Conversions {
            [Merit(Merit.Fair)]
            public static int {|#0:Counted|}(string text) => text.Length;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Counted", "returns a value", "never adds it as a conversion"));

    [Fact]
    public Task KeepsAMeritConversionThroughAnOutResult() => VerifyAnalyzerAsync(
        """
        using Grasshopper2.Types.Conversion;

        public static class Conversions {
            [Merit(Merit.Fair)]
            public static void Counted(string text, out int count) => count = text.Length;
        }
        """);
}
