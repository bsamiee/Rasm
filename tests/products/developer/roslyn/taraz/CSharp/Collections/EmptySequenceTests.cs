using Taraz.CSharp.Collections;
using Xunit;

namespace Taraz.Tests.CSharp.Collections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EmptySequenceTests : CSharpRuleTest<EmptySequenceRule> {
    [Fact]
    public Task MatchingSubsetProvesTheSourceHasElementsButNotAnotherSubset()
        => VerifyAnalyzerAsync(
            """
        using System.Linq;

        internal static class Stops {
            internal static int Minimum(int[] values) {
                var stops = values.Where(x => x > 0).ToArray();
                return stops.Any(x => x > 3) ? (int?)stops.Min() ?? -1 : 0;
            }

            internal static int Higher(int[] values) {
                var stops = values.Where(x => x > 0).ToArray();
                return stops.Any(x => x > 3) ? (int?){|TNET0507:stops.First(x => x > 9)|} ?? -1 : 0;
            }
        }
        """);
}
