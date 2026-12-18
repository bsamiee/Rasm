using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.QueryExpression;

public sealed class QueryKeywordNameTests : CodeFixVerifier<QueryKeywordNameRule, CSharpCodeFix, CSharpCodeFixTest<QueryKeywordNameRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AKeywordReadInsideQueriesIsReportedOnceAtItsDeclaration()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Linq;

        internal static class Reads {
            internal static int[] Shifted(int[] values, int {|TRZ3049:@on|}, int @On) => [
                @on,
                .. from row in values
                   from value in (from item in values select item + @on)
                   select row + value + @On,
            ];

            internal static int[] Grouped(int[] values) {
                int {|TRZ3049:@by|} = 2;
                return [.. from value in values where value > @by select value];
            }

            internal static int[] Named(int[] values) => [.. from value in values select Math.Clamp(value, min: Raised(@by: 2), max: 9)];

            internal static int[] Range(int[] values) => [.. from {|TRZ3049:@select|} in values select @select];

            private static int Raised(int @by) => @by + 1;

            internal static Func<int[], int[]> Lifted() => {|TRZ3049:@from|} => [.. from value in @from select value];
        }
        """);
}
