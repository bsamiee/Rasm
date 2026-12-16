using CsCheck;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Rasm.UI.Editing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ValueHistoryTests {

    // --- [UNDO_POINTS]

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

    // --- [HISTORY_EDITS]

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
        await history.Commit(ValueSet.Fields("gain", 13), []).RunAsync(token);
        Assert.Equal(ValueDiff.Unchanged, await history.Redo.RunAsync(token));
        Assert.Equal(13, current.Value);
        await history.Undo.RunAsync(token);
        Assert.Equal(5, current.Value);
        await history.Undo.RunAsync(token);
        Assert.Equal(1, current.Value);
    }

    [Fact(Timeout = 30_000)]
    public async Task UndoingEverySuccessfulEditCannotRestoreAnUnrecordedConcurrentValue() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FakeTimeProvider clock = new();
        const int initial = 1;
        const int firstValue = 5;
        const int secondValue = 9;
        Atom<int> current = Atom(initial);
        TaskCompletionSource published = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource resume = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Preference<int> gain = Preference.Of(current.ValueIO, value => writeIO(current, value).Map(unit)
            >> when(value == firstValue, IO.liftAsync(async () => {
                published.TrySetResult();
                await resume.Task.WaitAsync(token).ConfigureAwait(false);
                return unit;
            })).As());
        BindingGroup group = new([ValueBinding.Of(nameof(gain), initial, gain.State)]);
        HistoryBinding history = new(Guid.NewGuid(), "Exposure", group, new HistoryScope.ApplicationScope(Atom(HashMap<Guid, ValueHistory>())),
            HistoryLimits.Default, IO.lift(clock.GetCurrentInstant));
        Task<Fin<ValueDiff>> first = Expect.RunSafeAsync(history.Commit(ValueSet.Fields(nameof(gain), firstValue), []));
        Task<Fin<ValueDiff>> second;
        try {
            await published.Task.WaitAsync(token).ConfigureAwait(false);
            clock.Advance(history.Limits.Window.ToTimeSpan());
            second = Expect.RunSafeAsync(history.Commit(ValueSet.Fields(nameof(gain), secondValue), []));
        } finally {
            resume.TrySetResult();
        }

        Fin<ValueDiff>[] edits = await Task.WhenAll(first, second).WaitAsync(token).ConfigureAwait(false);
        int successful = edits.Count(static result => result.IsSucc);
        Assert.True(successful > 0);
        await Enumerable.Repeat(history.Undo, successful)
            .Aggregate(unitIO, static (earlier, undo) => earlier >> undo.Map(unit))
            .RunAsync(token).ConfigureAwait(false);
        Assert.Equal(initial, current.Value);
    }
}
