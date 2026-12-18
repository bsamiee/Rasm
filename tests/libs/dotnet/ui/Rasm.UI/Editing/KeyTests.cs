using CsCheck;
using Rasm.UI.Editing;
using Xunit;

namespace Rasm.UI.Tests.Editing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class KeyTests {
    private static readonly Gen<Key> s_segment = Gen.OneOf<Key>(
        Gen.String[Gen.Char["#@/\\a1"], 0, 3].Select(static Key (name) => new Key.Named(name)),
        Gen.UInt[0, 2].Select(static Key (index) => new Key.Ordinal(index)),
        Gen.UInt[0, 2].Select(static Key (index) => new Key.Position(index)),
        Gen.Const<Key>(Key.Slot.Handle));

    private static readonly Gen<Key> s_key = Gen.OneOf(
        s_segment,
        Gen.OneOf(s_segment, s_segment.Array[0, 2].Select(static Key (segments) => new Key.Path(toSeq(segments))))
            .Array[0, 3]
            .Select(static Key (segments) => new Key.Path(toSeq(segments))));

    [Fact]
    public void KeysShareAnIdentifierExactlyWhenTheyAreEqual()
        => s_key.Select(s_key).Sample(static (left, right) =>
            Assert.Equal(left == right, string.Equals(left.Identifier, right.Identifier, StringComparison.Ordinal)), iter: 4096);

    [Fact]
    public void PrintingAKeyEndsAndShowsItsIdentifier()
        => s_key.Sample(static key => Assert.Contains(key.Identifier, key.ToString(), StringComparison.Ordinal));

    [Fact]
    public void RereadingADeepIdentifierAllocatesNothing()
        => Gen.Int[1, 96].Sample(static depth => {
            Key deep = toSeq(Enumerable.Range(0, depth)).Fold<Key>(Key.Slot.Handle, static (inner, index) => new Key.Ordinal((uint)index).Under(inner));
            string first = deep.Identifier;
            long before = GC.GetAllocatedBytesForCurrentThread();
            string again = deep.Identifier;

            Assert.Equal(before, GC.GetAllocatedBytesForCurrentThread());
            Assert.Same(first, again);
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
