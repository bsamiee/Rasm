using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Folding;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NestingDepthTests : CSharpAnalyzerVerifier<NestingDepthRule> {
    [Fact]
    public Task ReportsTheConditionalThatOpensAFourthLevelUnderTwoLoopsAndABranch() => VerifyAnalyzerAsync(
        """
        internal static class Counts {
            internal static int Total(int[][] rows) {
                int total = 0;
                foreach (int[] row in rows)
                    foreach (int cell in row)
                        if (cell > 0)
                            total += {|#0:cell|} % 2 == 0 ? 2 : 1;

                return total;
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("cell % 2 == 0 ? 2 : 1"));

    [Fact]
    public Task ReportsEachFourthLevelRegionOfOneMemberOnce() => VerifyAnalyzerAsync(
        """
        internal static class Counts {
            internal static int Total(int[][] rows) {
                int total = 0;
                foreach (int[] row in rows)
                    foreach (int cell in row)
                        if (cell > 0) {
                            {|#0:foreach|} (int other in row)
                                if (other > cell) total += 1;

                            total += {|#1:cell|} % 2 == 0 ? 2 : 1;
                        }

                return total;
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("foreach (int other in row)"),
        Diagnostic().WithLocation(1).WithArguments("cell % 2 == 0 ? 2 : 1"));

    [Fact]
    public Task KeepsElseIfChainsConditionalChainsAndLambdasOfOneExpressionAtTheThirdLevel() => VerifyAnalyzerAsync(
        """
        using System.Linq;

        internal static class Counts {
            internal static int Total(int[][] rows) {
                int total = 0;
                foreach (int[] row in rows)
                    foreach (int cell in row)
                        if (cell > 9) total += row.Count(other => other > cell);
                        else if (cell > 0) total += 1;
                        else total -= 1;

                return total > 9 ? 2 : total > 0 ? 1 : 0;
            }
        }
        """);
}
