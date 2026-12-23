using Taraz.CSharp.Numerics;
using Xunit;

namespace Taraz.Tests.CSharp.IntegerArithmetic;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class IntegralParityTests : CSharpRuleTest<IntegralParityRule> {
    [Fact]
    public Task SimplifiesCompoundPatternsOnlyWhenBothOddRemaindersMatch()
        => VerifyCodeFixAsync(
            """
        internal sealed record Ledger(int Count);

        internal static class Grid {
            internal static bool Odd(int row) => {|TNET0601:row % 2 is 1 or -1|};
            internal static bool Even(long row) => {|TNET0601:row % 2 is not (1 or -1)|};
            private const int Divisor = -2;
            internal static bool Matched(short row) => {|TNET0601:(row % Divisor) is < 0 or > 0|};
            internal static bool Reversed(int row) => 1 == row % 2;
            internal static bool Counted(Ledger ledger) => ledger.Count % 2 == 1;
        }
        """,
            """
        internal sealed record Ledger(int Count);

        internal static class Grid {
            internal static bool Odd(int row) => row % 2 != 0;
            internal static bool Even(long row) => row % 2 == 0;
            private const int Divisor = -2;
            internal static bool Matched(short row) => row % Divisor != 0;
            internal static bool Reversed(int row) => 1 == row % 2;
            internal static bool Counted(Ledger ledger) => ledger.Count % 2 == 1;
        }
        """);

    [Fact]
    public Task KeepsTestsRightForEverySign()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Linq.Expressions;

        internal static class Grid {
            internal const bool Always = 7 % 2 == 1;

            internal static bool Pairs(int count) => count % 2 is 0;
            internal static bool PositiveOdd(long row) => row % 2L is > 0L;
            internal static bool Unsigned(uint row) => row % 2u == 1u;
            internal static bool Narrow(byte row) => row % 2 == 1;
            internal static bool Counted(System.Collections.Generic.IReadOnlyCollection<int> rows) => rows.Count % 2 == 1;
            internal static bool Measured(int[] rows) => rows.Length % 2 == 1;
            internal static bool Clamped(int row) => Math.Max(row, 0) % 2 == 1;
            internal static bool Listed(Rows rows) => rows.Count % 2 == 1;
            internal static bool Unpaired(int? value) => value % 2 == 1;
            internal static bool Tiled(int value) => value % 4 == 1;
            internal static Expression<Func<int, bool>> Filter() => value => value % 2 == 1;
        }

        internal sealed class Rows(int[] values) {
            internal int Count => values.Length;

            internal int this[int index] => values[index];
        }
        """);
}
