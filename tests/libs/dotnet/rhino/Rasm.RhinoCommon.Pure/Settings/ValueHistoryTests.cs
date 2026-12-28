using CsCheck;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Settings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ValueHistoryTests {
    private readonly FakeTimeProvider _clock = new();

    // --- [UNDO_POINTS]

    [Fact]
    public void TheUndoWindowSlidesWithTheLastEditButExcludesItsUpperEndpoint() {
        NodaTime.Duration window = NodaTime.Duration.FromSeconds(5);
        Instant start = Instant.FromUnixTimeSeconds(0);
        Instant last = start + window - NodaTime.Duration.Epsilon;
        ValueSet zero = ValueSet.Fields("gain", 0);
        ValueSet one = ValueSet.Fields("gain", 1);
        ValueSet two = ValueSet.Fields("gain", 2);
        ValueHistory merged = ValueHistory.Initial.Committed(zero.Diff(one), start, capacity: 10, window).Committed(one.Diff(two), last, capacity: 10, window);
        Assert.Equal(ValueHistory.Initial, merged.Committed(two.Diff(zero), start + window, capacity: 10, window));
        ValueHistory split = merged.Committed(two.Diff(zero), last + window, capacity: 10, window);
        Assert.Equal(Seq((2, 0), (0, 2)), split.Done.Map(static entry => (
            entry.Diff.Before().Recalled("gain", -1).ThrowIfFail().State,
            entry.Diff.After().Recalled("gain", -1).ThrowIfFail().State)));
    }

    [Fact]
    public void EveryRetainedUndoPointRestoresTheValueBeforeThatEditEvenAfterEviction()
        => Gen.Int[1, 12].Select(Gen.Int[1, 20].Array[1, 40]).Sample(static (capacity, increments) => {
            int[] levels = [.. toSeq(increments).Scan(0, static (level, gain) => level + gain)];
            ValueHistory history = levels.Zip(levels.Skip(1)).Aggregate(ValueHistory.Initial, (held, pair) =>
                held.Committed(ValueSet.Fields("gain", pair.First).Diff(ValueSet.Fields("gain", pair.Second)), Instant.FromUnixTimeSeconds(0), capacity, NodaTime.Duration.Zero));
            Assert.Equal(levels[..^1].TakeLast(capacity).Reverse(), history.Done.Select(entry =>
                Assert.Single(history.Toward(entry.Serial).ToSeq()).Recalled("gain", -1).ThrowIfFail().State));
        });

    // --- [HISTORY_EDITS]

    private HistoryBinding History(params Seq<ValueBinding> bindings)
        => new(Guid.NewGuid(), nameof(Exposure), Monoid.combine(bindings), IO.lift(_clock.GetCurrentInstant));

    [Fact]
    public Task APartialPresetKeepsEachCamerasBiasAndUndoRestoresEachOriginalGain()
        => Gen.Int.Select(Gen.Int, static (gain, bias) => new Exposure.Manual(gain, bias)).Array[2, 12]
            .Select(Gen.Int).SampleAsync(async (cameras, gain) => {
                CancellationToken token = TestContext.Current.CancellationToken;
                Seq<StateSource<Exposure.Manual>> states = toSeq(cameras).Map(static camera => StateSource.Held(camera)).Strict();
                IO<Seq<Exposure.Manual>> selection = StateSource.Merged(states).Read;
                HistoryBinding history = History(states.Map((state, index) => ValueBinding.Of("camera", Guid.NewGuid(), cameras[index], state)).Strict());
                ValueDiff changed = await history.Commit(ValueSet.Fields("camera", new { Gain = gain }), []).RunAsync(token);
                Assert.Equal(cameras.Count(camera => camera.Gain != gain), changed.Changes.Count);
                Assert.Equal(cameras.Select(camera => camera with { Gain = gain }), await selection.RunAsync(token));
                await history.Undo.RunAsync(token);
                Assert.Equal(cameras, await selection.RunAsync(token));
            });

    [Fact]
    public async Task RevertingOneFieldIsItselfUndoableWithoutLosingALaterChangeToItsSibling() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Exposure.Manual initial = new(2, 3);
        StateSource<Exposure.Manual> state = StateSource.Held(initial);
        HistoryBinding history = History(ValueBinding.Of("camera", Guid.NewGuid(), initial, state));
        await history.Commit(ValueSet.Fields("camera", new Exposure.Manual(7, 5)), []).RunAsync(token);
        await history.Commit(ValueSet.Fields("camera", new Exposure.Manual(7, 11)), []).RunAsync(token);

        await history.Revert(EntryKey.Named("camera", nameof(Exposure.Manual.Gain))).RunAsync(token);
        Assert.Equal(new Exposure.Manual(2, 11), Assert.Single(await state.Read.RunAsync(token)));
        await history.Undo.RunAsync(token);
        Assert.Equal(new Exposure.Manual(7, 11), Assert.Single(await state.Read.RunAsync(token)));
    }

    [Fact]
    public async Task ANewEditAfterUndoCannotMergeIntoTheEditBeforeTheBranchOrResurrectTheDiscardedFuture() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Exposure.Manual initial = new(1, 100);
        StateSource<Exposure.Manual> state = StateSource.Held(initial);
        HistoryBinding history = History(ValueBinding.Of("camera", Guid.NewGuid(), initial, state));
        Exposure.Manual branch = initial with { Gain = 5 };
        await history.Commit(ValueSet.Fields("camera", branch), []).RunAsync(token);
        await history.Commit(ValueSet.Fields("camera", branch with { Bias = 400 }), []).RunAsync(token);
        await history.Undo.RunAsync(token);
        await history.Commit(ValueSet.Fields("camera", branch with { Gain = 13 }), []).RunAsync(token);
        Assert.Equal(ValueDiff.Unchanged, await history.Redo.RunAsync(token));
        Assert.Equal(branch with { Gain = 13 }, Assert.Single(await state.Read.RunAsync(token)));
        await history.Undo.RunAsync(token);
        Assert.Equal(branch, Assert.Single(await state.Read.RunAsync(token)));
        await history.Undo.RunAsync(token);
        Assert.Equal(initial, Assert.Single(await state.Read.RunAsync(token)));
    }

    [Fact]
    public async Task RecordingAnExternalEditRequiresOneTargetAndUndoLeavesItsTwinAlone() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Guid edited = Guid.NewGuid();
        StateSource<int> first = StateSource.Held(7);
        StateSource<int> second = StateSource.Held(7);
        HistoryBinding history = History(ValueBinding.Of("gain", Guid.NewGuid(), 1, first), ValueBinding.Of("gain", edited, 1, second));

        await Expect.FailReasonAsync(history.Commit(Change(None)), RhinoReason.Mismatched);
        await Expect.FailReasonAsync(history.Commit(Change(Guid.NewGuid())), RhinoReason.Missing);
        Assert.Equal(ValueHistory.Initial, await history.History.RunAsync(token));
        await history.Commit(Change(edited)).RunAsync(token);
        await history.Undo.RunAsync(token);
        Assert.Equal(Seq(7, 2), await StateSource.Merged(Seq(first, second)).Read.RunAsync(token));

        static ValueDiff Change(Option<Guid> target) => ValueSet.Fields("gain", 2, target: target).Diff(ValueSet.Fields("gain", 7, target: target));
    }

    [Fact(Timeout = 30_000)]
    public async Task ConcurrentEditsUndoInReversePublicationOrder() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Atom<int> current = Atom(1);
        TaskCompletionSource published = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource resume = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Preference<int> gain = Preference.Of(current.ValueIO, value => writeIO(current, value).Map(unit)
            >> when(value is 5, IO.liftAsync(async () => {
                published.TrySetResult();
                await resume.Task.WaitAsync(token).ConfigureAwait(false);
                return unit;
            })).As());
        HistoryBinding history = History(ValueBinding.Of("gain", Guid.NewGuid(), 1, gain.State));

        Task<Fin<ValueDiff>> first = Expect.RunSafeAsync(history.Commit(ValueSet.Fields("gain", 5), []));
        await published.Task.WaitAsync(token);
        _clock.Advance(history.Window.ToTimeSpan());
        Task<Fin<ValueDiff>> second = Expect.RunSafeAsync(history.Commit(ValueSet.Fields("gain", 9), []));
        resume.SetResult();

        Assert.All(await Task.WhenAll(first, second).WaitAsync(token), static edit => Assert.NotEqual(ValueDiff.Unchanged, edit.ThrowIfFail()));
        Assert.Equal(9, current.Value);
        await history.Undo.RunAsync(token);
        Assert.Equal(5, current.Value);
        await history.Undo.RunAsync(token);
        Assert.Equal(1, current.Value);
    }
}
