using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.CallResult;

public sealed class DroppedTreeEditTests : CodeFixVerifier<DroppedTreeEditRule, RhinoCodeFix, CSharpCodeFixTest<DroppedTreeEditRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyTheLastEditOfADiscardedChainLosesItsResult()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Data;

        internal static class Paths {
            internal static void Drop(Twig<double> twig) => _ = twig.Add(2.0).{|#0:Insert(0, 1.0)|};

            internal static Twig<double> Keep(Twig<double> twig) => twig.Add(2.0).Insert(0, 1.0);

            internal static Modifiers Sort(Modifiers settings, Modifiers _) {
                _ = settings.WithSorting();
                return _;
            }

            internal static void Consume(Twig<double> twig, System.Action<Twig<double>> publish)
                => publish(twig.Add(2.0).Insert(0, 1.0));

            internal static void Drop(Modifiers settings) => settings.{|#1:WithSorting()|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Insert", "Twig<double>"),
        Diagnostic().WithLocation(1).WithArguments("WithSorting", "Modifiers"));
}
