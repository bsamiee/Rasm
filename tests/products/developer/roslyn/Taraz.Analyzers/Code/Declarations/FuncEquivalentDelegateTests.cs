using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Declarations;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FuncEquivalentDelegateTests : CSharpAnalyzerVerifier<FuncEquivalentDelegateRule> {
    [Fact]
    public Task ReportsADelegateAnActionOrFuncRestates()
        => VerifyAnalyzerAsync(
            """
            using System;

            internal delegate void {|#0:Combine|}(ReadOnlySpan<float> values, Span<float> output);
            internal delegate int {|#1:Measure|}(string value);
            """,
            Diagnostic().WithLocation(0).WithArguments("Combine"),
            Diagnostic().WithLocation(1).WithArguments("Measure"));

    [Fact]
    public Task KeepsADelegateWhoseSignatureCarriesAContractFuncCannotState()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.Diagnostics.CodeAnalysis;

            internal delegate void Two(int first, int second);
            internal delegate void ByRef(ref int value);
            internal delegate void ClrOnly(TypedReference value);
            internal delegate void Validate<T>(T value) where T : class;
            internal delegate void Handler(object sender, EventArgs arguments);

            [return: MaybeNull]
            internal delegate string ReadCaption();
            """);

    [Fact]
    public Task KeepsARefLikeParameterOnAFrameworkWhoseFuncRejectsIt()
        => VerifyAsync(
            new() {
                ReferenceAssemblies = ReferenceAssemblies.NetStandard.NetStandard20,
                PackageReferences = [],
                TestCode = """
                    internal ref struct Scratch { }
                    internal delegate int Measure(Scratch value);
                    """,
            });
}
