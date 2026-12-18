using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp;

public sealed class SuppressionTests : CodeFixVerifier<SuppressionRule, CSharpCodeFix, CSharpCodeFixTest<SuppressionRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task RestoringTheRuleMakesBothSuppressionAttributesVisibleAgain()
        => new CSharpCodeFixTest<SuppressionRule, CSharpCodeFix> {
            TestBehaviors = TestBehaviors.SkipSuppressionCheck,
            TestCode = """
                    using System.Diagnostics.CodeAnalysis;
                    using Unconditional = System.Diagnostics.CodeAnalysis.UnconditionalSuppressMessageAttribute;

                    {|#0:#pragma warning disable CS0168, CS0219|}
                    #pragma warning restore CS0168, CS0219
                    {|#1:#pragma warning disable TRZ3120|}
                    [SuppressMessage("Usage", "CA1000")]
                    internal sealed class Hidden;
                    #pragma warning restore TRZ3120

                    [{|#3:SuppressMessage("Usage", "CA1000")|}]
                    [{|#2:Unconditional(checkId: nameof(Example), category: "Usage")|}]
                    internal sealed class Example;
                    """,
            ExpectedDiagnostics = {
                    Diagnostic("TRZ3120").WithLocation(0).WithArguments("#pragma warning disable", "`CS0168`, `CS0219`"),
                    Diagnostic("TRZ3120").WithLocation(1).WithArguments("#pragma warning disable", "`TRZ3120`"),
                    Diagnostic("TRZ3120").WithLocation(2).WithArguments("Unconditional", "`Example`"),
                    Diagnostic("TRZ3120").WithLocation(3).WithArguments("SuppressMessage", "`CA1000`"),
                },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task KeepsAnInactiveDisableARestoreAndAnAttributeOfTheSameName()
        => VerifyAnalyzerAsync(
            """
            #if false
            #pragma warning disable CS0168
            #endif
            #pragma warning restore CS0168

            [SuppressMessage]
            internal sealed class Example;

            internal sealed class SuppressMessageAttribute : System.Attribute;
            """);
}
