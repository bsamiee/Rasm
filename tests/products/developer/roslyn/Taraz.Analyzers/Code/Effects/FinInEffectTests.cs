using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FinInEffectTests : CSharpAnalyzerVerifier<FinInEffectRule> {
    [Fact]
    public Task ReportsAResultInsideAnEffectAndKeepsANestedOption() => VerifyAnalyzerAsync(
        """
        using LanguageExt;

        internal static class Loaded {
            internal static IO<Fin<int>> {|#0:Load|}(Fin<int> value) => IO.pure(value);
            internal static IO<Option<int>> Find(Option<int> value) => IO.pure(value);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("IO<Fin<int>>"));
}
