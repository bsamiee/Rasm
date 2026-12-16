using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Names;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QueryKeywordNameTests : CSharpAnalyzerVerifier<QueryKeywordNameRule> {
    [Fact]
    public Task ReportsAParameterLocalOrLambdaParameterNamedForAQueryKeywordReadInAQuery() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Linq;

        internal static class Reads {
            internal static int[] Shifted(int[] values, int @on) => [.. from value in values select value + {|#0:@on|}];

            internal static int[] Grouped(int[] values) {
                int @by = 2;
                return [.. from value in values where value > {|#1:@by|} select value];
            }

            internal static Func<int[], int[]> Lifted() => @from => [.. from value in {|#2:@from|} select value];
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("on"),
        Diagnostic().WithLocation(1).WithArguments("by"),
        Diagnostic().WithLocation(2).WithArguments("from"));

    [Fact]
    public Task KeepsAKeywordNameReadOutsideAQueryAndOtherNamesInside() => VerifyAnalyzerAsync(
        """
        using System.Linq;

        internal static class Reads {
            internal static int Plain(int @on) => @on + 1;

            internal static int[] Shifted(int[] values, int offset) => [.. from value in values select value + offset];
        }
        """);
}
