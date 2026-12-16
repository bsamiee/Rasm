using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using CsCheck;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

[JsonPolymorphic(TypeDiscriminatorPropertyName = "$kind")]
[JsonDerivedType(typeof(Manual), "manual")]
[JsonDerivedType(typeof(Automatic), "auto")]
internal abstract record Exposure {
    internal sealed record Manual(int Gain, int Bias) : Exposure;

    internal sealed record Automatic(int Bias = 0) : Exposure;
}

public sealed class ValueSetsAndHistoryTests {
    [Fact]
    public void APartialRecallKeepsSiblingFieldsOnlyWhileTheExposureKindStaysTheSame() {
        Exposure current = new Exposure.Manual(3, 11);
        ValueSet correction = new(HashMap((EntryKey.Named("camera", nameof(Exposure.Manual.Gain)), "7")));
        ValueSet automatic = new(HashMap((EntryKey.Named("camera", "$kind"), "\"auto\"")));
        Assert.Equal(new Exposure.Manual(7, 11), correction.Recalled("camera", current).ThrowIfFail());
        Assert.Equal(new Exposure.Automatic(), automatic.Recalled("camera", current).ThrowIfFail());
    }

    [Fact]
    public async Task AnUnreadableFieldStopsTheWholeEditBeforeAnyPreferenceChanges() {
        Atom<int> gain = Atom(3);
        Atom<int> iso = Atom(100);
        BindingGroup group = new([
            ValueBinding.Of("gain", 0, Preference.Of(gain.ValueIO, value => writeIO(gain, value).Map(unit)).State),
            ValueBinding.Of("iso", 0, Preference.Of(iso.ValueIO, value => writeIO(iso, value).Map(unit)).State),
        ]);
        ValueSet preset = new(HashMap((new EntryKey("gain", []), "7"), (new EntryKey("iso", []), "\"invalid\"")));
        await Expect.FailReasonAsync(group.Apply(preset, []), RhinoReason.Unreadable);
        Assert.Equal((3, 100), (gain.Value, iso.Value));
        await group.Apply(preset, HashSet(new EntryKey("iso", []))).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal((7, 100), (gain.Value, iso.Value));
    }

    [Fact]
    public void ComposedEditsKeepOnlyNetChangesAndCanBeUndoneAfterSerialization()
        => s_values.Select(s_values, s_values).Sample(static (start, middle, end) => {
            ValueDiff composed = start.Diff(middle).Then(middle.Diff(end));
            ValueDiff undo = Assert.IsType<ValueDiff>(JsonSerializer.Deserialize<ValueDiff>(JsonSerializer.Serialize(composed.Inverse())));
            EntryKey[] changed = [.. start.Entries.Keys.Concat(end.Entries.Keys).Distinct().Where(key => start.Entries.Find(key) != end.Entries.Find(key))];
            Assert.Equal(toHashSet(changed), toHashSet(composed.Changes.Keys));
            Assert.Equal(toHashSet(changed), toHashSet(undo.Changes.Keys));
            Assert.Equal(end.Entries.Intersect(changed), composed.After().Entries);
            Assert.Equal(start.Entries.Intersect(changed), undo.After().Entries);
        });

    [Fact]
    public void TheUndoWindowSlidesWithTheLastEditButExcludesItsUpperEndpoint() {
        HistoryLimits limits = HistoryLimits.Default;
        Instant start = Instant.FromUnixTimeSeconds(0);
        Instant last = start + limits.Window - NodaTime.Duration.Epsilon;
        ValueSet zero = ValueSet.Fields("gain", 0);
        ValueSet one = ValueSet.Fields("gain", 1);
        ValueSet two = ValueSet.Fields("gain", 2);
        ValueHistory merged = ValueHistory.Initial.Committed(zero.Diff(one), start, limits).Committed(one.Diff(two), last, limits);
        Assert.Equal(ValueHistory.Initial, merged.Committed(two.Diff(zero), start + limits.Window, limits));
        ValueHistory split = merged.Committed(two.Diff(zero), last + limits.Window, limits);
        Assert.Equal(Seq(two.Diff(zero), zero.Diff(two)), split.Done.Map(static entry => entry.Diff));
    }

    [Fact]
    public void EveryRetainedUndoPointRestoresTheValueBeforeThatEditEvenAfterEviction()
        => Gen.Int[1, 12].Select(Gen.Int[1, 20].Array[1, 40]).Sample(static (capacity, increments) => {
            HistoryLimits limits = new(capacity, NodaTime.Duration.Zero);
            int[] levels = [.. Enumerable.Range(0, increments.Length + 1).Select(count => increments.Take(count).Sum())];
            ValueHistory history = levels.Zip(levels.Skip(1)).Aggregate(ValueHistory.Initial, (held, pair) =>
                held.Committed(ValueSet.Fields("gain", pair.First).Diff(ValueSet.Fields("gain", pair.Second)), Instant.FromUnixTimeSeconds(0), limits));
            Assert.Equal(levels.SkipLast(1).TakeLast(capacity).Reverse(), history.Done.Select(entry =>
                Assert.Single(history.Toward(entry.Serial).ToSeq()).Recalled("gain", -1).ThrowIfFail()));
        });

    [Fact]
    public async Task ANewEditAfterUndoCannotMergeAcrossTheBranchOrResurrectTheDiscardedFuture() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FakeTimeProvider clock = new();
        Atom<int> current = Atom(1);
        Preference<int> gain = Preference.Of(current.ValueIO, value => writeIO(current, value).Map(unit));
        BindingGroup group = new([ValueBinding.Of("gain", 1, gain.State)]);
        HistoryBinding history = new(Guid.NewGuid(), "Exposure", group, new HistoryScope.ApplicationScope(Atom(HashMap<Guid, ValueHistory>())),
            HistoryLimits.Default, IO.lift(clock.GetCurrentInstant));
        await history.Commit(ValueSet.Fields("gain", 5), []).RunAsync(token);
        clock.Advance(history.Limits.Window.ToTimeSpan());
        await history.Commit(ValueSet.Fields("gain", 9), []).RunAsync(token);
        await history.Undo.RunAsync(token);
        Assert.Equal(5, current.Value);
        await history.Commit(ValueSet.Fields("gain", 13), []).RunAsync(token);
        Assert.Equal(ValueDiff.Unchanged, await history.Redo.RunAsync(token));
        Assert.Equal(13, current.Value);
        await history.Undo.RunAsync(token);
        Assert.Equal(5, current.Value);
        await history.Undo.RunAsync(token);
        Assert.Equal(1, current.Value);
    }

    private static readonly Gen<ValueSet> s_values =
        Gen.Int[0, 4].Select(Gen.Int[0, 4]).Array[0, 6].Select(static pairs => new ValueSet(HashMap<EntryKey, string>().AddOrUpdateRange(
            pairs.Select(static pair => (EntryKey.Named("owner", pair.Item1.ToString(CultureInfo.InvariantCulture)), pair.Item2.ToString(CultureInfo.InvariantCulture))))));
}
