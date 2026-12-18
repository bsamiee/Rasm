using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.LanguageExt;
using Xunit;

namespace Taraz.Analyzers.Tests.LanguageExt.QuadraticChain;

public sealed class QuadraticTraversalTests : CodeFixVerifier<QuadraticTraversalRule, CSharpCodeFix, CSharpCodeFixTest<QuadraticTraversalRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyMonadicTraversalOfASequenceUnderIORepeatsWork()
        => VerifyAnalyzerAsync(
            """
            using System;
            using LanguageExt;

            internal static class Files {
                internal static IO<Seq<int>> Alone(Seq<string> names, Func<string, IO<int>> size) => names.{|TRZ1027:TraverseM(size)|}.As();
                internal static IO<Option<int>> Single(Option<string> name, Func<string, IO<int>> size) => name.TraverseM(size).As();
                internal static IO<Seq<int>> Together(Seq<string> names, Func<string, IO<int>> size) => names.Traverse(size).As();
                internal static Fin<Seq<IO<int>>> Prepared(Seq<string> names, Func<string, Fin<IO<int>>> prepare) =>
                    names.TraverseM(prepare).As();

            }
            """);
}
