using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp;

public sealed class NestingDepthTests : CodeFixVerifier<NestingDepthRule, CSharpCodeFix, CSharpCodeFixTest<NestingDepthRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ABranchingCallbackUnderTwoLoopsReachesTheFourthLevel()
        => VerifyAnalyzerAsync(
            """
            using System.Linq;

            internal static class Counts {
                internal static int Score(int[][] rows) {
                    int total = 0;
                    foreach (int[] row in rows)
                        foreach (int cell in row)
                            total += row.Sum(other => {|TRZ3047:other|} > cell ? 2 : 1);
                    return total;
                }
            }
            """);

    [Theory]
    [InlineData("\r")]
    [InlineData("\n")]
    [InlineData("\r\n")]
    public Task EachFourthLevelRegionReportsItsOwnFirstLine(string lineEnding)
        => VerifyAnalyzerAsync(
            """
        internal static class Counts {
            internal static int Total(int[][] rows) {
                int total = 0;
                foreach (int[] row in rows)
                    foreach (int cell in row)
                        if (cell > 0) {
                            {|#0:foreach|} (int other in row) {
                                if (other > cell) total += 1;
                            }

                            total += {|TRZ3047:cell|} % 2 == 0 ? 2 : 1;
                        }

                return total;
            }
        }
        """.ReplaceLineEndings(lineEnding),
            Diagnostic("TRZ3047").WithLocation(0).WithArguments("foreach (int other in row)", 4));

    [Fact]
    public Task KeepsElseIfChainsConditionalChainsAndLambdasOfOneExpressionAtTheThirdLevel()
        => VerifyAnalyzerAsync(
            """
        using System.Linq;

        internal static class Counts {
            internal static int Total(int[][] rows) {
                int total = 0;
                foreach (int[] row in rows)
                    foreach (int cell in row)
                        if ((cell > 9 ? cell : 0) > 0) total += row.Count(other => other > cell);
                        else if (cell > 0) total += 1;
                        else total -= 1;

                return total > 9 ? 2 : total > 0 ? 1 : 0;
            }
        }
        """);
}
