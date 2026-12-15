using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using CsCheck;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.RhinoCommon.Settings;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [MODELS] --------------------------------------------------------------------------

[JsonPolymorphic(TypeDiscriminatorPropertyName = "$kind")]
[JsonDerivedType(typeof(Alpha), "alpha")]
[JsonDerivedType(typeof(Beta), "beta")]
internal abstract record PolyChoice {
    internal sealed record Alpha(int Count, string Tag) : PolyChoice;
    internal sealed record Beta(double Ratio) : PolyChoice;
}

internal sealed record NestedSample(int Level, PolyChoice Choice, Option<string> Label);

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ValueSetsAndHistoryTests {

    // --- [VALUE_SET]

    [Fact]
    public void ValueSetFieldsRecallRoundTripAndRespectDiscriminatorChanges() {
        NestedSample initial = new(Level: 2, new PolyChoice.Alpha(Count: 5, Tag: "first"), Some("note"));
        ValueSet captured = ValueSet.Fields("owner", initial);

        NestedSample fallback = new(Level: 99, new PolyChoice.Alpha(Count: 0, Tag: "other"), None);
        Assert.Equal(initial, captured.Recalled("owner", fallback).ThrowIfFail());
        Assert.Equal(captured, ValueSet.Read(captured.Text()).ThrowIfFail());

        ValueSet partial = new(HashMap((EntryKey.Named("owner", nameof(NestedSample.Level)), "42")));
        Assert.Equal(initial with { Level = 42 }, partial.Recalled("owner", initial).ThrowIfFail());

        NestedSample switched = initial with { Choice = new PolyChoice.Beta(0.75d) };
        Assert.Equal(switched, ValueSet.Fields("owner", switched).Recalled("owner", initial).ThrowIfFail());
    }

    [Fact]
    public void ValueSetScopedAndOverRespectLocks() {
        EntryKey a = EntryKey.Named("o", "a");
        EntryKey b = EntryKey.Named("o", "b");
        EntryKey c = EntryKey.Named("o", "c");
        ValueSet current = new(HashMap((a, "1"), (b, "2")));
        ValueSet incoming = new(HashMap((a, "10"), (b, "20"), (c, "30")));

        ValueSet applied = incoming.Over(current, HashSet(a));
        Assert.Equal(HashMap((a, "1"), (b, "20"), (c, "30")), applied.Entries);

        ValueSet scoped = incoming.Scoped(Some(IterableNE.create(a, c)));
        Assert.Equal(HashMap((a, "10"), (c, "30")), scoped.Entries);
        Assert.Equal(incoming, incoming.Scoped(None));
    }

    // --- [VALUE_DIFF_GROUPOID]

    [Fact]
    public void ValueDiffSatisfiesGroupoidInverseCompositionAndJsonRoundTripLaws()
        => s_valueSet.Select(s_valueSet, s_valueSet).Sample(static (first, second, third) => {
            ValueDiff ab = first.Diff(second);
            ValueDiff bc = second.Diff(third);
            ValueDiff ac = first.Diff(third);

            Assert.Equal(
                toHashSet(first.Entries.Keys.Concat(second.Entries.Keys).Where(key => first.Entries.Find(key) != second.Entries.Find(key))),
                toHashSet(ab.Changes.Keys));
            Assert.Equal(second.Entries.Filter((key, text) => first.Entries.Find(key) != Some(text)), ab.After().Entries);
            Assert.Equal(ValueDiff.Unchanged, first.Diff(first));
            Assert.Equal(ValueDiff.Unchanged, ab.Then(ab.Inverse()));
            Assert.Equal(ValueDiff.Unchanged, ab.Inverse().Then(ab));
            Assert.Equal(ac, ab.Then(bc));
            Assert.Equal(second.Diff(first), ab.Inverse());

            Assert.Equal(ab, JsonSerializer.Deserialize<ValueDiff>(JsonSerializer.Serialize(ab)));
        });

    // --- [VALUE_HISTORY]

    [Fact]
    public void HistoryCoalescesUntilTheWindowBoundaryAndDropsNetZeroChanges() {
        HistoryLimits limits = HistoryLimits.Default;
        Instant start = Instant.FromUnixTimeSeconds(0);
        Instant boundary = start + limits.Window;
        ValueSet zero = ValueSet.Fields("level", 0);
        ValueSet one = ValueSet.Fields("level", 1);
        ValueSet two = ValueSet.Fields("level", 2);

        ValueHistory first = ValueHistory.Initial.Committed(zero.Diff(one), start, limits);
        HistoryEntry entry = Assert.Single(first.Done);
        ValueHistory merged = first.Committed(one.Diff(two), boundary - NodaTime.Duration.Epsilon, limits);
        Assert.Equal(entry with { Diff = zero.Diff(two), At = boundary - NodaTime.Duration.Epsilon }, Assert.Single(merged.Done));
        Assert.Equal(ValueHistory.Initial, merged.Committed(two.Diff(zero), boundary, limits));

        ValueHistory split = first.Committed(one.Diff(two), boundary, limits);
        Assert.Equal(Seq(one.Diff(two), zero.Diff(one)), split.Done.Map(static step => step.Diff));
        Assert.Equal(Some(zero), split.Toward(entry.Serial));

        ValueHistory undone = split.Undo(split.Done[0].Serial);
        Assert.Equal(first.Done, undone.Done);
        Assert.Equal(split, undone.Redo(Assert.Single(undone.Undone).Serial));

        ValueDiff other = ValueSet.Fields("other", 0).Diff(ValueSet.Fields("other", 1));
        ValueHistory branched = undone.Committed(other, boundary + NodaTime.Duration.FromSeconds(1), limits);
        Assert.Empty(branched.Undone);
        Assert.Equal(Seq(other, entry.Diff), branched.Done.Map(static step => step.Diff));
    }

    [Fact]
    public void HistoryKeepsTheMostRecentChangesAtCapacity() {
        HistoryLimits limits = new(Capacity: 3, Window: NodaTime.Duration.FromSeconds(5));
        ValueHistory capped = Seq(0, 1, 2, 3, 4, 5).Fold(ValueHistory.Initial, (history, index) =>
            history.Committed(ValueSet.Fields("level", index).Diff(ValueSet.Fields("level", index + 1)), Instant.FromUnixTimeSeconds(index * 10), limits));
        Assert.Equal(Seq(50L, 40L, 30L), capped.Done.Map(static entry => entry.At.ToUnixTimeSeconds()));
    }

    // --- [HISTORY_BINDING]

    [Fact]
    public async Task HistoryBindingCommitsUndoesRedoesAndRevertsInApplicationScope() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Atom<int> current = Atom(1);
        Preference<int> pref = Preference.Of(current.ValueIO, value => writeIO(current, value).Map(unit));
        BindingGroup group = new([ValueBinding.Of("box", 1, pref.State)]);
        HistoryScope.ApplicationScope scope = new(Atom(HashMap<Guid, ValueHistory>()));
        FakeTimeProvider clock = new();
        HistoryBinding history = new(Guid.NewGuid(), "Box", group, scope, HistoryLimits.Default, IO.lift(() => Instant.FromDateTimeOffset(clock.GetUtcNow())));
        ValueSet middle = ValueSet.Fields("box", 5);
        ValueSet last = ValueSet.Fields("box", 9);
        ValueDiff change = middle.Diff(last);

        Assert.Equal(ValueSet.Fields("box", 1).Diff(middle), await history.Commit(middle, []).RunAsync(token));
        Assert.Equal(5, current.Value);
        clock.Advance(history.Limits.Window.ToTimeSpan());
        Assert.Equal(change, await history.Commit(last, []).RunAsync(token));
        Assert.Equal(9, current.Value);

        Assert.Equal(change.Inverse(), await history.Undo.RunAsync(token));
        Assert.Equal(5, current.Value);
        Assert.Equal(change, await history.Redo.RunAsync(token));
        Assert.Equal(9, current.Value);
        Assert.Equal(change.Inverse(), await history.Revert(new EntryKey("box", [])).RunAsync(token));
        Assert.Equal(5, current.Value);

        await history.Clear.RunAsync(token);
        Assert.Equal(ValueHistory.Initial, await history.History.RunAsync(token));
        Assert.Equal(ValueDiff.Unchanged, await history.Undo.RunAsync(token));
        Assert.Equal(5, current.Value);
    }

    // --- [GENERATORS]

    private static readonly Gen<EntryKey> s_key = Gen.Int[0, 4].Select(static i => EntryKey.Named("owner", string.Create(CultureInfo.InvariantCulture, $"p{i}")));

    private static readonly Gen<ValueSet> s_valueSet =
        s_key.Select(Gen.Int[0, 4].Select(static v => v.ToString(CultureInfo.InvariantCulture)))
            .Array[0, 6]
            .Select(static pairs => new ValueSet(HashMap<EntryKey, string>().AddOrUpdateRange(pairs)));
}
