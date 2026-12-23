using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.QuadraticChain;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class QuadraticTraversalTests : CSharpRuleTest<QuadraticTraversalRule> {
    [Fact]
    public Task OnlyMonadicTraversalOfASequenceUnderIORepeatsWork()
        => VerifyAnalyzerAsync(
            """
            using System;
            using LanguageExt;

            internal static class Files {
                internal static IO<Seq<int>> Alone(Seq<string> names, Func<string, IO<int>> size) => names.{|TNET1003:TraverseM(size)|}.As();
                internal static IO<Option<int>> Single(Option<string> name, Func<string, IO<int>> size) => name.TraverseM(size).As();
                internal static IO<Seq<int>> Together(Seq<string> names, Func<string, IO<int>> size) => names.Traverse(size).As();
                internal static Fin<Seq<IO<int>>> Prepared(Seq<string> names, Func<string, Fin<IO<int>>> prepare) =>
                    names.TraverseM(prepare).As();
            }
            """);
}
