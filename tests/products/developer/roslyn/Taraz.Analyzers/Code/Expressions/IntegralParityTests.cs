using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Expressions;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class IntegralParityTests : CSharpCodeFixVerifier<IntegralParityRule> {

    [Fact]
    public Task RewritesTestsWrongForNegativeNumbers() => VerifyCodeFixAsync(
        """
        internal static class Grid {
            internal static bool Odd(int row) => {|TRZ3027:row % 2 == 1|};
            internal static bool Even(long row) => {|TRZ3027:row % 2 != 1|};
            internal static bool Matched(short row) => {|TRZ3027:(row % 2) is 1|};
            internal static bool Positive(int row) => {|TRZ3027:row % 2 > 0|};
        }
        """,
        """
        internal static class Grid {
            internal static bool Odd(int row) => int.IsOddInteger(row);
            internal static bool Even(long row) => long.IsEvenInteger(row);
            internal static bool Matched(short row) => int.IsOddInteger(row);
            internal static bool Positive(int row) => int.IsOddInteger(row);
        }
        """);

    [Fact]
    public Task KeepsTestsRightForEverySign() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Linq.Expressions;

        internal static class Grid {
            internal const bool Always = 7 % 2 == 1;

            internal static bool Pairs(int count) => count % 2 is 0;
            internal static bool Signed(long row) => row % 2L is 1L or -1L;
            internal static bool Unsigned(uint row) => row % 2u == 1u;
            internal static bool Narrow(byte row) => row % 2 == 1;
            internal static bool Measured(int[] rows) => rows.Length % 2 == 1;
            internal static bool Unpaired(int? value) => value % 2 == 1;
            internal static bool Tiled(int value) => value % 4 == 1;
            internal static Expression<Func<int, bool>> Filter() => value => value % 2 == 1;
        }
        """);
}
