using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using CsCheck;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.RhinoCommon.Persistence;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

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

        NestedSample recalled = captured.Recalled("owner", new NestedSample(Level: 99, new PolyChoice.Alpha(Count: 0, Tag: "other"), None)).ThrowIfFail();
        Assert.Equal(initial, recalled);

        ValueSet partial = new(HashMap((EntryKey.Named("owner", "Level"), "42")));
        NestedSample merged = partial.Recalled("owner", initial).ThrowIfFail();
        Assert.Equal(initial with { Level = 42 }, merged);

        ValueSet betaStored = ValueSet.Fields("owner", initial with { Choice = new PolyChoice.Beta(0.75d) });
        NestedSample switched = betaStored.Recalled("owner", initial).ThrowIfFail();
        Assert.Equal(new PolyChoice.Beta(0.75d), switched.Choice);

        ValueSet roundTripped = ValueSet.Read(captured.Text()).ThrowIfFail();
        Assert.Equal(captured, roundTripped);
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

            string json = JsonSerializer.Serialize(ab);
            ValueDiff? decoded = JsonSerializer.Deserialize<ValueDiff>(json);
            Assert.Equal(ab, decoded);
        });

    // --- [VALUE_HISTORY]

    [Fact]
    public void ValueHistoryCoalescesWithinWindowDropsNetZeroCapsCapacityAndWipesRedoOnCommit() {
        HistoryLimits limits = new(Capacity: 3, Window: NodaTime.Duration.FromSeconds(5));
        Instant t0 = Instant.FromUtc(2026, 1, 1, 12, 0, 0);
        EntryKey keyA = EntryKey.Named("s", "a");
        EntryKey keyB = EntryKey.Named("s", "b");

        ValueDiff a01 = new ValueSet(HashMap((keyA, "0"))).Diff(new ValueSet(HashMap((keyA, "1"))));
        ValueDiff a12 = new ValueSet(HashMap((keyA, "1"))).Diff(new ValueSet(HashMap((keyA, "2"))));
        ValueDiff a20 = new ValueSet(HashMap((keyA, "2"))).Diff(new ValueSet(HashMap((keyA, "0"))));
        ValueDiff b01 = new ValueSet(HashMap((keyB, "0"))).Diff(new ValueSet(HashMap((keyB, "1"))));

        ValueHistory h1 = ValueHistory.Initial.Committed(a01, t0, limits);
        Assert.Single(h1.Done);

        ValueHistory coalesced = h1.Committed(a12, t0 + NodaTime.Duration.FromSeconds(4), limits);
        HistoryEntry coalescedEntry = Assert.Single(coalesced.Done);
        Assert.Equal(HashMap((keyA, Change<string>.Mapped("0", "2"))), coalescedEntry.Diff.Changes);

        ValueHistory cancelledOut = coalesced.Committed(a20, t0 + NodaTime.Duration.FromSeconds(5), limits);
        Assert.Empty(cancelledOut.Done);

        ValueHistory splitAtBoundary = h1.Committed(a12, t0 + NodaTime.Duration.FromSeconds(5), limits);
        Assert.Equal(2, splitAtBoundary.Done.Count);

        ValueHistory undone = splitAtBoundary.Undo(splitAtBoundary.Done[0].Serial);
        Assert.Single(undone.Done);
        HistoryEntry undoneEntry = Assert.Single(undone.Undone);

        ValueHistory redone = undone.Redo(undoneEntry.Serial);
        Assert.Equal(splitAtBoundary, redone);

        ValueHistory committedOverUndo = undone.Committed(b01, t0 + NodaTime.Duration.FromSeconds(6), limits);
        Assert.Empty(committedOverUndo.Undone);
        Assert.Equal(2, committedOverUndo.Done.Count);

        ValueHistory capped = Enumerable.Range(0, 6).Aggregate(ValueHistory.Initial, (history, i) => {
            string key = string.Create(CultureInfo.InvariantCulture, $"k{i}");
            return history.Committed(
                new ValueSet(HashMap((EntryKey.Named("s", key), "0"))).Diff(new ValueSet(HashMap((EntryKey.Named("s", key), "1")))),
                t0 + NodaTime.Duration.FromSeconds(i * 10),
                limits);
        });
        Assert.Equal([t0 + NodaTime.Duration.FromSeconds(50), t0 + NodaTime.Duration.FromSeconds(40), t0 + NodaTime.Duration.FromSeconds(30)], capped.Done.Map(static entry => entry.At));

        Assert.Equal(Some(new ValueSet(HashMap((keyA, "0")))), splitAtBoundary.Toward(splitAtBoundary.Done[1].Serial));
    }

    // --- [HISTORY_BINDING]

    [Fact]
    public async Task HistoryBindingCommitsUndoesRedoesAndRevertsInApplicationScope() {
        Atom<int> current = Atom(1);
        Preference<int> pref = Preference.Property(() => current.Value, value => ignore(current.Swap(_ => value)));
        ValueBinding binding = ValueBinding.Of("box", 1, pref);
        BindingGroup group = new([binding]);
        Atom<HashMap<Guid, ValueHistory>> registry = Atom(HashMap<Guid, ValueHistory>());
        FakeTimeProvider clock = new(new DateTimeOffset(2026, 6, 1, 0, 0, 0, TimeSpan.Zero));
        HistoryBinding history = new(Guid.NewGuid(), "Box", group, new HistoryScope.ApplicationScope(registry), new HistoryLimits(8, NodaTime.Duration.FromSeconds(2)), clock);

        ValueDiff first = await history.Commit(ValueSet.Fields("box", 5), []).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(5, current.Value);
        Assert.Equal(ValueSet.Fields("box", 1).Diff(ValueSet.Fields("box", 5)), first);

        clock.Advance(TimeSpan.FromSeconds(5));
        _ = await history.Commit(ValueSet.Fields("box", 9), []).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(9, current.Value);

        _ = await history.Undo.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(5, current.Value);

        _ = await history.Redo.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(9, current.Value);

        _ = await history.Revert(new EntryKey("box", [])).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(5, current.Value);

        await history.Clear.RunAsync(TestContext.Current.CancellationToken);
        ValueHistory cleared = await history.History.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(ValueHistory.Initial, cleared);
    }

    // --- [GENERATORS]

    private static readonly Gen<EntryKey> s_key = Gen.Int[0, 4].Select(static i => EntryKey.Named("owner", string.Create(CultureInfo.InvariantCulture, $"p{i}")));

    private static readonly Gen<ValueSet> s_valueSet =
        s_key.Select(Gen.Int[0, 4].Select(static v => v.ToString(CultureInfo.InvariantCulture)))
            .Array[0, 6]
            .Select(static pairs => new ValueSet(HashMap<EntryKey, string>().AddOrUpdateRange(pairs)));
}
