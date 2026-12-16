using CsCheck;
using Rasm.UI.Editing;
using Xunit;

namespace Rasm.UI.Tests.Editing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class KeyTests {

    // --- [FIXTURES]

    private static Gen<Key> KeyGen
        => Gen.OneOf(
            Gen.OneOf("", "a", "#0", "##0", "#handle", "##handle", "#42", "row-1").Select(static name => (Key)new Key.Named(name)),
            Gen.UInt[0, 20].Select(static index => (Key)new Key.Ordinal(index)),
            Gen.Const((Key)new Key.Handle()));

    // --- [IDENTIFIERS]

    [Fact]
    public void KeyIdentifierIsInjectiveAcrossNamedOrdinalAndHandle()
        => KeyGen.Select(KeyGen).Sample(static (left, right) =>
            Assert.Equal(left == right, string.Equals(left.Identifier, right.Identifier, StringComparison.Ordinal)));
}
