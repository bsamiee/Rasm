using CsCheck;
using Rasm.UI.Editing;
using Xunit;

namespace Rasm.UI.Tests.Editing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class KeyTests {
    [Fact]
    public void EscapingSeparatesLiteralNamesFromOrdinalsAndNestedPaths()
        => Gen.UInt.Sample(static index => {
            Key.Ordinal ordinal = new(index);
            Key.Named literal = new(ordinal.Identifier);
            Key.Named first = new("a\\");
            Key.Named second = new("b");
            Key split = ordinal.Under(second.Under(first));
            Key quoted = ordinal.Under(new Key.Named("a\\/b"));

            Assert.NotEqual(ordinal.Identifier, literal.Identifier, StringComparer.Ordinal);
            Assert.NotEqual(split.Identifier, quoted.Identifier, StringComparer.Ordinal);
        });

    [Fact]
    public void AnOrdinalMatchRequiresEveryAncestorSegment() {
        Key parent = new Key.Ordinal(1);
        Key neighbor = new Key.Ordinal(12);
        Key leaf = new Key.Named("leaf");

        Assert.False(leaf.Under(neighbor).Within(parent));
        Assert.True(leaf.Under(parent).Within(parent));
    }
}
