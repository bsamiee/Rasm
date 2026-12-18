using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.RestatedDeclaration;

public sealed class FuncEquivalentDelegateTests : CodeFixVerifier<FuncEquivalentDelegateRule, CSharpCodeFix, CSharpCodeFixTest<FuncEquivalentDelegateRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsADelegateAnActionOrFuncRestates()
        => VerifyAnalyzerAsync(
            """
            using System;

            internal delegate void {|TRZ3017:Combine|}(ReadOnlySpan<float> values, Span<float> output);
            internal delegate int {|TRZ3017:Measure|}(string value);
            internal delegate int {|TRZ3017:AtLimit|}(
                int a, int b, int c, int d, int e, int f, int g, int h,
                int i, int j, int k, int l, int m, int n, int o, int p);
            internal delegate int BeyondLimit(
                int a, int b, int c, int d, int e, int f, int g, int h,
                int i, int j, int k, int l, int m, int n, int o, int p, int q);
            internal delegate void {|TRZ3017:Move|}(int x, int y);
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
            ReferenceAssemblies = ReferenceAssemblies.NetStandard.NetStandard20,
            PackageReferences = [],
            TestCode = """
                    internal ref struct Scratch { }
                    internal delegate int Measure(Scratch value);
                    """,
        }.RunAsync(TestContext.Current.CancellationToken);
}
