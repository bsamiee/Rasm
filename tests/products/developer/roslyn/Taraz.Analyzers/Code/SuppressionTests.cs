using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SuppressionTests : CSharpAnalyzerVerifier<SuppressionAnalyzer> {
    [Fact]
    public Task TracksActiveDisablesAndRestoresAcrossItsOwnSuppression() => VerifyAsync(
        new() {
            TestBehaviors = TestBehaviors.SkipSuppressionCheck,
            TestCode = """
                using System.Diagnostics.CodeAnalysis;

                #if false
                #pragma warning disable CS0168
                #else
                {|#0:#pragma warning disable CS0168, CS0219|}
                #endif
                #pragma warning restore CS0168, CS0219
                {|#1:#pragma warning disable TRZ3120|}
                [System.Diagnostics.CodeAnalysis.SuppressMessage("Usage", "CA1000")]
                internal sealed class Hidden;
                #pragma warning restore TRZ3120

                [SuppressMessage]
                [{|#2:UnconditionalSuppressMessage(checkId: nameof(Example), category: "Usage")|}]
                internal sealed class Example;
                internal sealed class SuppressMessageAttribute : System.Attribute;
                """,
        },
        Diagnostic().WithLocation(0).WithArguments("#pragma warning disable", "`CS0168`, `CS0219`"),
        Diagnostic().WithLocation(1).WithArguments("#pragma warning disable", "`TRZ3120`"),
        Diagnostic().WithLocation(2).WithArguments("UnconditionalSuppressMessage", "`Example`"));
}
