using Taraz.CSharp;
using Taraz.CSharp.Declarations;
using Xunit;

namespace Taraz.Tests.CSharp.RestatedDeclaration;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FuncEquivalentDelegateTests : CSharpRuleTest<FuncEquivalentDelegateRule> {
    [Fact]
    public Task ReportsADelegateAnActionOrFuncRestates()
        => VerifyAnalyzerAsync(
            """
            using System;

            internal delegate void {|TNET0108:Combine|}(ReadOnlySpan<float> values, Span<float> output);
            internal delegate int {|TNET0108:Measure|}(string value);
            internal delegate int {|TNET0108:AtLimit|}(
                int a, int b, int c, int d, int e, int f, int g, int h,
                int i, int j, int k, int l, int m, int n, int o, int p);
            internal delegate int BeyondLimit(
                int a, int b, int c, int d, int e, int f, int g, int h,
                int i, int j, int k, int l, int m, int n, int o, int p, int q);
            internal delegate void {|TNET0108:Move|}(int x, int y);
            """);

    [Fact]
    public Task KeepsADelegateWhoseSignatureCarriesAContractFuncCannotState()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.Diagnostics.CodeAnalysis;

            internal delegate void Broadcast(params int[] values);
            internal delegate void Retry(int attempts = 1);
            internal delegate ref int At(int index);
            internal delegate void ByRef(ref int value);
            internal delegate void ClrOnly(TypedReference value);
            internal delegate void Validate<T>(T value) where T : class;
            internal delegate void Handler(object sender, EventArgs arguments);

            [return: MaybeNull]
            internal delegate string ReadCaption();
            """);

    [Fact]
    public Task KeepsARefLikeParameterOnAFrameworkWhoseFuncRejectsIt()
        => new CSharpCodeFixTest<FuncEquivalentDelegateRule, CSharpCodeFix> {
            ReferenceAssemblies = new("netstandard2.0"),
            References = MetadataReferences.Standard,
            TestCode = """
                    internal ref struct Scratch { }
                    internal delegate int Measure(Scratch value);
                    """,
        }.RunAsync(TestContext.Current.CancellationToken);
}
