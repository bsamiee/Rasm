using Rasm.Editing;
using Xunit;

namespace Rasm.Editing.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class KeyTests {
    public static TheoryData<Key, Key> Neighbors
        => new() {
            { new Key.Named("#1"), new Key.Ordinal(1) },
            { new Key.Named("#@1"), new Key.Position(1) },
            { new Key.Named("#handle"), new Key.Slot("handle") },
            { new Key.Named("handle"), new Key.Slot("handle") },
            { new Key.Ordinal(1), new Key.Position(1) },
            { new Key.Path([new Key.Named("a/b")]), new Key.Path([new Key.Named("a"), new Key.Named("b")]) },
            { new Key.Path([new Key.Named(@"a\"), new Key.Named("b")]), new Key.Path([new Key.Named("a/b")]) },
            { new Key.Path([new Key.Named("")]), new Key.Path([]) },
        };

    public static TheoryData<Key, Key> Synonyms
        => new() {
            { new Key.Path([new Key.Path([new Key.Named("a"), new Key.Ordinal(2)]), new Key.Slot("handle")]), new Key.Path([new Key.Named("a"), new Key.Ordinal(2), new Key.Slot("handle")]) },
            { new Key.Named("b").Under(new Key.Named("a")), new Key.Path([new Key.Named("a"), new Key.Named("b")]) },
        };

    [Theory]
    [MemberData(nameof(Neighbors), DisableDiscoveryEnumeration = true)]
    public void DistinctKeysNeverShareAnIdentifier(Key left, Key right) {
        Assert.NotEqual(left, right);
        Assert.NotEqual(left.Identifier, right.Identifier, StringComparer.Ordinal);
    }

    [Theory]
    [MemberData(nameof(Synonyms), DisableDiscoveryEnumeration = true)]
    public void EquivalentConstructionsMakeOneKeyWithOneIdentifier(Key left, Key right) {
        Assert.Equal(left, right);
        Assert.Equal(left.Identifier, right.Identifier);
    }

    [Fact]
    public void APrintedPathKeepsOneEscapedIdentifierAcrossReads() {
        Key path = new Key.Named("a/b").Under(new Key.Ordinal(3).Under(new Key.Slot("handle")));
        string first = path.Identifier;

        Assert.Equal(@"#/#handle/#3/a\/b", first, StringComparer.Ordinal);
        Assert.Contains(first, path.ToString(), StringComparison.Ordinal);
        Assert.Same(first, path.Identifier);
    }

    [Fact]
    public void AnOrdinalMatchRequiresEveryAncestorSegment() {
        Key parent = new Key.Ordinal(1);
        Key neighbor = new Key.Ordinal(12);
        Key leaf = new Key.Named("leaf");

        Assert.False(leaf.Under(neighbor).Within(parent));
        Assert.True(leaf.Under(parent).Within(parent));
    }
}
