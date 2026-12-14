using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Expressions;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class WidenedProductTests : CSharpCodeFixVerifier<WidenedProductRule> {
    [Fact]
    public Task WidensAnOperand() => VerifyCodeFixAsync(
        """
        using System;

        internal static class Sizes {
            internal static long Area(int width, int height) => {|TRZ3039:width * height|};
            internal static long Cast(int width, int height) => (long)({|TRZ3039:width * height|});
            internal static nuint Native(int width, int height) => (nuint)({|TRZ3039:(width + 1) * height|});
            internal static ulong Mask(int bit) => (ulong)({|TRZ3039:1 << bit|});
            internal static long Word(byte[] bytes) => {|TRZ3039:bytes[0] << 24|};
            internal static Int128 Wide(long left, long right) => {|TRZ3039:left * right|};
        }
        """,
        """
        using System;

        internal static class Sizes {
            internal static long Area(int width, int height) => (long)width * height;
            internal static long Cast(int width, int height) => (long)width * height;
            internal static nuint Native(int width, int height) => (nuint)(width + 1) * (nuint)height;
            internal static ulong Mask(int bit) => (ulong)1 << bit;
            internal static long Word(byte[] bytes) => (long)bytes[0] << 24;
            internal static Int128 Wide(long left, long right) => (Int128)left * right;
        }
        """);

    [Fact]
    public Task KeepsProductsThatFit() => VerifyAnalyzerAsync(
        """
        internal static class Sizes {
            internal static long Bytes(int count) => count * sizeof(double);
            internal static long Seconds(int hours) => hours * 3_600;
            internal static long Widened(int width, int height) => (long)width * height;
            internal static long Narrow(byte row, byte column) => row * column;
            internal static long Signed(short row, short column) => row * column;
            internal static double Mean(int sum, int weight) => sum * weight;
            internal static int Area(int width, int height) => width * height;
            internal static long Low(byte[] bytes) => bytes[0] << 8;
        }
        """);
}
