using Rasm.Editing.Values;
using Rasm.Testing;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EntryTests {
    private static Seq<Entry<string>> Lots => Entries.Of(Seq("red", "red", "brown"));

    [Fact]
    public void EqualRowsKeepKeysOfTheirOwn() => Assert.Equal(3, Lots.Map(static entry => entry.Key).Distinct().Count);

    [Fact]
    public void ARowKeepsItsKeyWhileItIsMovedAndEdited() {
        Key second = Lots[1].Key;

        Seq<Entry<string>> changed = Lots.Moved(second, 2).Bind(rows => rows.With(second, static _ => "burnt")).ThrowIfFail();

        Assert.Equal(Seq("red", "brown", "burnt"), changed.Values);
        Assert.Equal(second, changed[2].Key);
    }

    [Fact]
    public void RowsReadAgainAfterOneChangedAndOneMovedKeepTheirKeys() {
        Seq<Entry<string>> lots = Entries.Of(Seq("red", "light", "brown"));

        Seq<Entry<string>> read = lots.Renewed(Seq("brown", "pale", "red", "burnt"));

        Assert.Equal(Seq(lots[2].Key, lots[1].Key, lots[0].Key), read.Take(3).Map(static entry => entry.Key));
        Assert.DoesNotContain(read[3].Key, lots.Map(static entry => entry.Key));
    }

    [Fact]
    public void ARowThatLeftIsMissing() => Expect.FailedReason(Lots.Without(new Key.Named("gone")), EditingReason.Missing);
}
