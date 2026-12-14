using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QuadraticTraversalTests : CSharpCodeFixVerifier<QuadraticTraversalRule> {
    [Fact]
    public Task NeverSubstitutesAnUnrelatedTraversal() {
        const string Traversals =
            """
            using System;
            using LanguageExt;

            internal static class Files {
                internal static IO<Seq<B>> Concurrent<A, B>(this Seq<A> items, Func<A, IO<B>> step) => items.Traverse(step).As();
                internal static IO<Seq<int>> Direct(Seq<string> names, Func<string, IO<int>> size) => +names.{|TRZ1027:TraverseM(name => size(name))|};
                internal static IO<Seq<int>> Alone(Seq<string> names, Func<string, IO<int>> size) => names.{|TRZ1027:TraverseM(size)|}.As();
                internal static IO<Option<int>> Single(Option<string> name, Func<string, IO<int>> size) => name.TraverseM(size).As();
                internal static IO<Seq<int>> Together(Seq<string> names, Func<string, IO<int>> size) => names.Traverse(size).As();
                internal static Fin<Seq<int>> Parsed(Seq<string> names, Func<string, Fin<int>> size) => names.TraverseM(size).As();
            }
            """;
        return VerifyCodeFixAsync(Traversals, Traversals);
    }
}
