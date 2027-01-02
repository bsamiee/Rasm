using Taraz.CSharp.Numerics;
using Xunit;

namespace Taraz.Tests.CSharp.Numerics;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CheckedRangeFoldTests : CSharpRuleTest<CheckedRangeFoldRule> {
    [Fact]
    public Task ArrayLimitsProveOnlyTheirOwnLowerBound()
        => VerifyAnalyzerAsync(
            """
            internal static class Array {
                internal static int MaxLength { get; set; }

                internal static bool TooLong(ulong length) => checked(length > (ulong)System.Array.MaxLength);
                internal static bool Fits(nuint count) => checked(count <= (nuint)System.Array.MaxLength);
                internal static bool Fits(nuint count, int[] rows) => checked(count <= (nuint)rows.Length);
                internal static bool Custom(ulong length) => checked({|TNET0609:length > (ulong)Array.MaxLength|});
                internal static bool Signed(int length) => checked({|TNET0609:(ulong)length <= (ulong)System.Array.MaxLength|});
                internal static bool Below(int capacity, nuint count) => checked({|TNET0609:count <= (nuint)capacity|});
            }
            """);
}
