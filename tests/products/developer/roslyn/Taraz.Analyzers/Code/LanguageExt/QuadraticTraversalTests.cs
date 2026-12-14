using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QuadraticTraversalTests : CSharpCodeFixVerifier<QuadraticTraversalRule> {
    [Fact]
    public Task CallsTheLoopTheSolutionDeclares() => VerifyCodeFixAsync(
        """
        using System;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Traversals {
            internal static IO<Seq<B>> Each<A, B>(this Seq<A> items, Func<A, IO<B>> step) => IO.liftAsync(async env => {
                B[] held = new B[items.Count];
                for (int index = 0; index < held.Length; index++) held[index] = await step(items[index]).RunAsync(env);
                return toSeq(held);
            });
        }

        internal static class Files {
            internal static IO<Seq<int>> Sizes(Seq<string> names, Func<string, IO<int>> size) => names.{|TRZ1027:TraverseM(name => size(name))|}.As();
            internal static IO<Seq<int>> Direct(Seq<string> names, Func<string, IO<int>> size) => +names.{|TRZ1027:TraverseM(size)|};
        }
        """,
        """
        using System;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Traversals {
            internal static IO<Seq<B>> Each<A, B>(this Seq<A> items, Func<A, IO<B>> step) => IO.liftAsync(async env => {
                B[] held = new B[items.Count];
                for (int index = 0; index < held.Length; index++) held[index] = await step(items[index]).RunAsync(env);
                return toSeq(held);
            });
        }

        internal static class Files {
            internal static IO<Seq<int>> Sizes(Seq<string> names, Func<string, IO<int>> size) => names.Each(name => size(name));
            internal static IO<Seq<int>> Direct(Seq<string> names, Func<string, IO<int>> size) => names.Each(size);
        }
        """);

    [Fact]
    public Task KeepsLinearAndSingleTraversals() => VerifyAnalyzerAsync(
        """
        using System;
        using LanguageExt;

        internal static class Files {
            internal static IO<Seq<int>> Alone(Seq<string> names, Func<string, IO<int>> size) => names.{|TRZ1027:TraverseM(size)|}.As();
            internal static IO<Option<int>> Single(Option<string> name, Func<string, IO<int>> size) => name.TraverseM(size).As();
            internal static IO<Seq<int>> Together(Seq<string> names, Func<string, IO<int>> size) => names.Traverse(size).As();
            internal static Fin<Seq<int>> Parsed(Seq<string> names, Func<string, Fin<int>> size) => names.TraverseM(size).As();
        }
        """);
}
