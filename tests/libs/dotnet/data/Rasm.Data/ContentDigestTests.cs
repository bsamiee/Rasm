using Xunit;

namespace Rasm.Data.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ContentDigestTests {

    [Fact]
    public void ContentKeysNormalizeNegativeZeroAndNanAndSeparateLengthPrefixedFields() {
        Assert.Equal(
            ContentKeys.Of("fields", static hash => hash.Number(0d)),
            ContentKeys.Of("fields", static hash => hash.Number(-0d)));
        Assert.Equal(
            ContentKeys.Of("fields", static hash => hash.Number(double.NaN)),
            ContentKeys.Of("fields", static hash => hash.Number(BitConverter.Int64BitsToDouble(0x7ff8_0000_0000_0001L))));
        Assert.NotEqual(
            ContentKeys.Of("fields", static hash => hash.Text("ab").Text("c")),
            ContentKeys.Of("fields", static hash => hash.Text("a").Text("bc")));
    }
}
