using Taraz.CSharp.Numerics;
using Xunit;

namespace Taraz.Tests.CSharp.IntegerArithmetic;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class WidenedProductTests : CSharpRuleTest<WidenedProductRule> {
    [Fact]
    public Task MovesAWrittenCastOntoTheLeftOperand()
        => VerifyCodeFixAsync(
            """
        internal static class Sizes {
            internal static long Cast(int width, int height) => (long)({|TNET0604:width * height|});
            internal static ulong Mask(int bit) => (ulong)({|TNET0604:1 << bit|});
        }
        """,
            """
        internal static class Sizes {
            internal static long Cast(int width, int height) => (long)width * height;
            internal static ulong Mask(int bit) => (ulong)1 << bit;
        }
        """);

    [Fact]
    public Task ReportsAnImplicitWideningAndACastThatWouldChangeTheTypeWithoutAFix()
        => VerifyUnfixedAsync(
            """
        using System;

        internal static class Sizes {
            internal static long Area(int width, int height) => {|TNET0604:width * height|};
            internal static long Bytes(int count) => count * sizeof(double);
            internal static long Seconds(int hours) => {|TNET0604:hours * 3_600|};
            internal static double Mean(int sum, int weight) => {|TNET0604:sum * weight|};
            internal static long Negate(int value) => {|TNET0604:-1 * value|};
            internal static long Twice(int value) => {|TNET0604:value << 1|};
            internal static nuint Native(int width, int height) => (nuint)({|TNET0604:(width + 1) * height|});
            internal static long Width(ushort columns, ushort rows) => {|TNET0604:columns * rows|};
            internal static Int128 Wide(long left, long right) => {|TNET0604:left * right|};
        }
        """);

    [Fact]
    public Task OnlyAProductThatCanLeaveItsTypeIsWidenedTooLate()
        => VerifyAnalyzerAsync(
            """
        internal static class Sizes {
            internal static long Seconds(short hours) => hours * 3_600;
            internal static long Widened(int width, int height) => (long)width * height;
            internal static long Unchanged(int value) => value * 1;
            internal static long Masked(int value) => value << 32;
            internal static long Signed(short row, short column) => row * column;
            internal static double Doubled(int sum) => sum * 2;
            internal static int Area(int width, int height) => width * height;
        }
        """);

    [Fact]
    public Task ByteShiftsUseThePromotedWidthEvenForNegativeAndWrappedCounts()
        => VerifyAnalyzerAsync(
            """
            internal static class Words {
                internal static long Zero(byte value) => value << 0;
                internal static long ZeroWrapped(byte value) => value << 32;
                internal static long ZeroNegative(byte value) => value << -32;
                internal static long Fit(byte value) => value << 23;
                internal static long FitWrapped(byte value) => value << 55;
                internal static long FitNegative(byte value) => value << -9;
                internal static long Overflow(byte value) => {|TNET0604:value << 24|};
                internal static long OverflowWrapped(byte value) => {|TNET0604:value << 56|};
                internal static long OverflowNegative(byte value) => {|TNET0604:value << -8|};
                internal static long Highest(byte value) => {|TNET0604:value << 31|};
                internal static long HighestWrapped(byte value) => {|TNET0604:value << 63|};
                internal static long HighestNegative(byte value) => {|TNET0604:value << -1|};
            }
            """);
}
