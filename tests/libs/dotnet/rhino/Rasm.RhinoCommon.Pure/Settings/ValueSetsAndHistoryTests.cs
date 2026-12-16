using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using CsCheck;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Rasm.UI.Editing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

[JsonPolymorphic(TypeDiscriminatorPropertyName = "$kind")]
[JsonDerivedType(typeof(Exposure.Manual), "manual")]
[JsonDerivedType(typeof(Exposure.Automatic), "auto")]
internal abstract record Exposure {
    internal sealed record Manual(int Gain, int Bias) : Exposure;

    internal sealed record Automatic(int Bias = 0) : Exposure;
}

public sealed class ValueSetsAndHistoryTests {
    [Fact]
    public void SwitchingExposureKindsDiscardsFieldsThatShareANameWithTheOldKind() {
        Exposure current = new Exposure.Manual(3, 11);
        ValueSet automatic = new(HashMap((EntryKey.Named("camera", "$kind"), "\"auto\"")));
        Assert.Equal(new Exposure.Automatic(), automatic.Recalled("camera", current).ThrowIfFail());
    }

    [Fact]
    public Task APartialPresetPreservesEachSelectedCamerasOwnBias()
        => Gen.Int.Select(Gen.Int, static (gain, bias) => new Exposure.Manual(gain, bias)).Array[2, 12]
            .Select(Gen.Int).SampleAsync(static async (cameras, gain) => {
                CancellationToken token = TestContext.Current.CancellationToken;
                StateSource<Exposure.Manual> selection = StateSource.Merged(toSeq(cameras).Map(static camera => StateSource.Held(camera)).Strict());
                BindingGroup group = new([ValueBinding.Of("camera", cameras[0], selection)]);
                ValueSet correction = new(HashMap((EntryKey.Named("camera", nameof(Exposure.Manual.Gain)), gain.ToString(CultureInfo.InvariantCulture))));

                await group.Apply(correction, []).RunAsync(token);

                Assert.Equal(cameras.Select(camera => camera with { Gain = gain }), await selection.Read.RunAsync(token));
            });

    [Fact]
    public async Task AnUnreadableFieldStopsTheWholeEditBeforeAnyPreferenceChanges() {
        Atom<Seq<int>> writes = Atom(Seq<int>());
        BindingGroup group = new([
            ValueBinding.Of("gain", 0, Preference.Of(IO.pure(3), value => writes.SwapIO(log => log.Add(value)).Map(unit)).State),
            ValueBinding.Of("iso", 0, Preference.Of(IO.pure(100), static _ => IO.fail<Unit>(Errors.Cancelled)).State),
        ]);
        ValueSet preset = new(HashMap((new EntryKey("gain", []), "7"), (new EntryKey("iso", []), "\"invalid\"")));
        await Expect.FailReasonAsync(group.Apply(preset, []), RhinoReason.Unreadable);
        Assert.Empty(writes.Value);
        await group.Apply(preset, HashSet(new EntryKey("iso", []))).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(7, Assert.Single(writes.Value));
    }

    [Fact]
    public async Task ARejectedSecondBindingRestoresBothCamerasEvenWhenTheFirstEditMadeThemIndistinguishable() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Exposure.Manual dim = new(1, 0);
        Exposure.Manual bright = new(9, 0);
        StateSource<Exposure.Manual> cameras = StateSource.Merged([StateSource.Held(dim), StateSource.Held(bright)]);
        Preference<int> locked = Preference.Of(IO.pure(5), static _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unwritable, "iso")));
        BindingGroup group = new([ValueBinding.Of("camera", dim, cameras), ValueBinding.Of("iso", 5, locked.State)]);
        ValueSet edit = ValueSet.Read("""{"camera":{"Gain":4},"iso":9}""").ThrowIfFail();

        await Expect.FailReasonAsync(group.Apply(edit, []), RhinoReason.Unwritable);

        Assert.Equal(Seq(dim, bright), await cameras.Read.RunAsync(token));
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
        Assert.Equal(Seq((2, 0), (0, 2)), split.Done.Map(static entry => (
            entry.Diff.Before().Recalled("gain", -1).ThrowIfFail(),
            entry.Diff.After().Recalled("gain", -1).ThrowIfFail())));
    }

    [Fact]
    public void EveryRetainedUndoPointRestoresTheValueBeforeThatEditEvenAfterEviction()
        => Gen.Int[1, 12].Select(Gen.Int[1, 20].Array[1, 40]).Sample(static (capacity, increments) => {
            HistoryLimits limits = new(capacity, NodaTime.Duration.Zero);
            int[] levels = [.. toSeq(increments).Scan(0, static (level, gain) => level + gain)];
            ValueHistory history = levels.Zip(levels.Skip(1)).Aggregate(ValueHistory.Initial, (held, pair) =>
                held.Committed(ValueSet.Fields("gain", pair.First).Diff(ValueSet.Fields("gain", pair.Second)), Instant.FromUnixTimeSeconds(0), limits));
            Assert.Equal(levels.SkipLast(1).TakeLast(capacity).Reverse(), history.Done.Select(entry =>
                Assert.Single(history.Toward(entry.Serial).ToSeq()).Recalled("gain", -1).ThrowIfFail()));
        });

    [Fact]
    public async Task RevertingOneFieldIsItselfUndoableWithoutLosingALaterChangeToItsSibling() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Exposure.Manual initial = new(2, 3);
        StateSource<Exposure.Manual> state = StateSource.Held(initial);
        BindingGroup group = new([ValueBinding.Of("camera", initial, state)]);
        HistoryBinding history = new(Guid.NewGuid(), nameof(Exposure), group, new HistoryScope.ApplicationScope(Atom(HashMap<Guid, ValueHistory>())),
            HistoryLimits.Default, IO.pure(Instant.FromUnixTimeSeconds(0)));
        await history.Commit(ValueSet.Fields("camera", new Exposure.Manual(7, 5)), []).RunAsync(token);
        await history.Commit(ValueSet.Fields("camera", new Exposure.Manual(7, 11)), []).RunAsync(token);

        await history.Revert(EntryKey.Named("camera", nameof(Exposure.Manual.Gain))).RunAsync(token);
        Assert.Equal(new Exposure.Manual(2, 11), Assert.Single(await state.Read.RunAsync(token)));
        await history.Undo.RunAsync(token);
        Assert.Equal(new Exposure.Manual(7, 11), Assert.Single(await state.Read.RunAsync(token)));
        await history.Redo.RunAsync(token);
        Assert.Equal(new Exposure.Manual(2, 11), Assert.Single(await state.Read.RunAsync(token)));
    }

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
