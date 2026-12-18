using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.QueryExpression;

public sealed class QueryKeywordNameTests : CodeFixVerifier<QueryKeywordNameRule, CSharpCodeFix, CSharpCodeFixTest<QueryKeywordNameRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AKeywordReadInsideNestedQueriesIsReportedOnlyOnce() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Linq;

        internal static class Reads {
            internal static int[] Shifted(int[] values, int @on, int @On) => [
                @on,
                .. from row in values
                   from value in (from item in values select item + {|TRZ3049:@on|})
                   select row + value + @On,
            ];

            internal static int[] Grouped(int[] values) {
                int @by = 2;
                return [.. from value in values where value > {|TRZ3049:@by|} select value];
            }

            internal static int[] Named(int[] values) => [.. from value in values select Math.Clamp(value, min: Raised(@by: 2), max: 9)];

            internal static int[] Range(int[] values) => [.. from @select in values select {|TRZ3049:@select|}];

            private static int Raised(int @by) => @by + 1;

            internal static Func<int[], int[]> Lifted() => @from => [.. from value in {|TRZ3049:@from|} select value];
        }
        """);
}
