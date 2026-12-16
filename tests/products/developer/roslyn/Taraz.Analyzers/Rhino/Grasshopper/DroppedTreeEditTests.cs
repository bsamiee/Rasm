extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DroppedTreeEditTests : CSharpAnalyzerVerifier<DroppedTreeEditRule> {
    [Fact]
    public Task ReportsATwigAddAndAModifierStandingAsStatements()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Data;

        internal static class Edits {
            internal static void Grow(Twig<double> twig) => twig.{|#0:Add(1.0)|};

            internal static void Sort(Modifiers modifiers) => modifiers.{|#1:WithSorting()|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Add", "Twig<double>"),
        Diagnostic().WithLocation(1).WithArguments("WithSorting", "Modifiers"));

    [Fact]
    public Task KeepsAnEditWhoseResultIsReturnedOrAssigned()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Data;

        internal static class Edits {
            internal static Twig<double> Grow(Twig<double> twig) => twig.Add(1.0);

            internal static Modifiers Sort(Modifiers modifiers) {
                Modifiers sorted = modifiers.WithSorting();
                return sorted;
            }
        }
        """);
}
