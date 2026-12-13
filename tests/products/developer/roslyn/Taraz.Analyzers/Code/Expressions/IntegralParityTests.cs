using Taraz.Analyzers.Code;
using Taraz.Analyzers.CodeFixes.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Expressions;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class IntegralParityTests : CSharpCodeFixVerifier<IntegralParityAnalyzer, ExpressionsCodeFix> {

    [Fact]
    public Task RewritesEquivalentIntegerPredicates() => VerifyCodeFixAsync(
        """
        internal static class Grid {
            internal static bool Pairs(int count) => {|TRZ3027:count % 2 is 0|};
            internal static bool Signed(long row) => {|TRZ3027:row % 2L is 1L or -1L|};
            internal static bool Unsigned(ulong row) => {|TRZ3027:row % 2uL == 1uL|};
            internal static bool Offset(byte row) => {|TRZ3027:1 == row % 2|};
            internal static bool Positive(uint row) => {|TRZ3027:row % 2u > 0u|};
            internal static bool Span(short length) => {|TRZ3027:(length % 2) is not 0|};
            internal static bool Negative(int row) => {|TRZ3027:row % 2 is > -1 and < 1|};
        }
        """,
        """
        internal static class Grid {
            internal static bool Pairs(int count) => int.IsEvenInteger(count);
            internal static bool Signed(long row) => long.IsOddInteger(row);
            internal static bool Unsigned(ulong row) => ulong.IsOddInteger(row);
            internal static bool Offset(byte row) => int.IsOddInteger(row);
            internal static bool Positive(uint row) => uint.IsOddInteger(row);
            internal static bool Span(short length) => int.IsOddInteger(length);
            internal static bool Negative(int row) => int.IsEvenInteger(row);
        }
        """);

    [Fact]
    public Task PreservesSignedRemaindersAndObservableExpressions() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Linq.Expressions;
        using System.Runtime.CompilerServices;

        internal static class Grid {
            internal const bool Always = 6 % 2 == 0;

            internal static bool PositiveOdd(int value) => value % 2 == 1;
            internal static bool Unpaired(int? value) => value % 2 != 0;
            internal static bool Tiled(int value) => value % 4 == 0;
            internal static bool Aligned(int value) => value % sizeof(char) is not 0;
            internal static bool Packed(int value) => (value & 1) == 1;
            internal static int Index(int value) => value & 1;
            internal static bool Boxed(int value) => (object)(value & 1) == (object)0;
            internal static bool Caption(int value) => Seen(value % 2 == 0) == "value % 2 == 0";
            internal static Expression<Func<int, bool>> Filter() => value => value % 2 == 0;
            internal static bool Documented(int value) => value % /* period */ 2 == 0;

            private static string Seen(bool result, [CallerArgumentExpression(nameof(result))] string caption = "") => caption;
        }

        internal readonly record struct Counter(int Value) {
            public static int operator %(Counter left, int divisor) => left.Value - divisor;
            internal bool Reduced() => this % 2 == 0;
        }
        """);
}
