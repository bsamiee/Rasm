using System.Globalization;
using CsCheck;
using Rasm.Testing;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Styling;
using Xunit;

namespace Rasm.Presentation.Tests.Editing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StoreTests {

    // --- [LEVELS]

    internal sealed record Level(double Gain, int Channel);

    private static readonly Property<Level, double> s_gain = Property.Of(static (Level level) => level.Gain) with {
        Domain = static _ => new Domain<double>.Measured(Scale.Free.Within(-8d, 8d)),
    };

    private static readonly QuantityFormat s_invariant = new(CultureInfo.InvariantCulture);

    // --- [PREVIEWS]

    [Theory]
    [InlineData(-9d, -8d)]
    [InlineData(9d, 8d)]
    public void CancellingAnOverflowClearsTheRefusalWithoutWritingTheDisplayedLimit(double attempted, double limit) {
        StateSource<Level> source = StateSource.Held(new Level(1.5d, 4));
        using Store<Level> store = Store.Open(source, s_invariant).Run();
        Bound<double> gain = s_gain.In(store.Now.Run());

        _ = (gain.Write(EditPhase.Begin, 1.5d) >> gain.Write(EditPhase.Preview, attempted)).Run();
        Snapshot<Level> blocked = store.Now.Run();

        Assert.Equal(new Level(limit, 4), Assert.Single(blocked.Targets));
        Assert.Contains(StyleState.Refused, s_gain.In(blocked).Marks);
        Assert.Equal(Some(PresentationReason.Range), blocked.Refused[s_gain.Key].Single<Fault<PresentationReason>>().Reason);
        Assert.Equal(new Level(1.5d, 4), Assert.Single(source.Read.Run()));

        _ = gain.Write(EditPhase.Cancel, attempted).Run();
        Snapshot<Level> cancelled = store.Now.Run();
        Assert.Empty(cancelled.Refused);
        Assert.Equal(new Level(1.5d, 4), Assert.Single(cancelled.Targets));
        Assert.Equal(new Level(1.5d, 4), Assert.Single(source.Read.Run()));
    }

    [Fact]
    public void AValidPreviewClearsItsOwnErrorWithoutCommittingUntilRelease() {
        StateSource<Level> source = StateSource.Held(new Level(1d, 3));
        using Store<Level> store = Store.Open(source, s_invariant).Run();
        Bound<double> gain = s_gain.In(store.Now.Run());
        _ = (gain.Write(EditPhase.Begin, 1d) >> gain.Write(EditPhase.Preview, -9d)).Run();
        Assert.True(store.Now.Run().Refused.ContainsKey(s_gain.Key));
        _ = gain.Write(EditPhase.Preview, -2d).Run();
        Snapshot<Level> shown = store.Now.Run();

        Assert.Empty(shown.Refused);
        Assert.Equal(new Level(-2d, 3), Assert.Single(shown.Targets));
        Assert.Equal(new Level(1d, 3), Assert.Single(source.Read.Run()));
        _ = gain.Write(EditPhase.Commit, -2d).Run();
        Assert.Equal(new Level(-2d, 3), Assert.Single(source.Read.Run()));
    }

    // --- [SETTLEMENT]

    [Fact]
    public void DisposingAnEditorWritesAccumulatedStepsButDropsTheLastPreview()
        => Gen.Int[-3, 3].Array[1, 8].Where(static steps => steps.Sum() is not 0).Sample(static steps => {
            StateSource<Level> source = StateSource.Held(new Level(0d, 10));
            StateSource<Level> deferred = StateSource.Deferred(source);
            Property<Level, int> number = Property.Of(static (Level state) => state.Channel);
            using (Store<Level> store = Store.Open(deferred, s_invariant).Run()) {
                Snapshot<Level> snapshot = store.Now.Run();
                _ = toSeq(steps).MapM(step => snapshot.Edited(number, new Edit<Level>(EditPhase.Step, value => value with { Channel = value.Channel + step }))).Run();
                _ = snapshot.Edited(number, Edit.To(EditPhase.Preview, new Level(0d, 100))).Run();
            }

            Assert.Equal(10, Assert.Single(source.Read.Run()).Channel);
            _ = deferred.Settlement.Accept.Run();
            Assert.Equal(10 + steps.Sum(), Assert.Single(source.Read.Run()).Channel);
        }, iter: 32);

    [Fact]
    public void RetryingAPartlyAcceptedEditDoesNotReplayTheSuccessfulPrefix() {
        StateSource<int> source = StateSource.Held(1);
        StateSource<int> pending = StateSource.Deferred(source);
        Commit<int> increment = new("Add", static value => value + 1);
        Commit<int> doubleSmall = new("Double", static value => value <= 2 ? value * 2 : Fault.Of(PresentationReason.Range, value));
        _ = (pending.Write(increment) >> pending.Write(doubleSmall) >> source.Write(increment)).Run();

        Expect.FailedReason(pending.Settlement.Accept.RunSafe(), PresentationReason.Range);
        Assert.Equal(3, Assert.Single(source.Read.Run()));
        _ = (source.Write(new Commit<int>("Subtract", static value => value - 1)) >> pending.Settlement.Accept).Run();
        Assert.Equal(4, Assert.Single(source.Read.Run()));
    }

    [Fact]
    public async Task ADeferredRefusalCannotReappearAsAnAcceptedCommitAfterTheSourceChanges() {
        StateSource<int> source = StateSource.Held(3);
        StateSource<int> deferred = StateSource.Deferred(source);
        Commit<int> refusedAtThree = new(nameof(ADeferredRefusalCannotReappearAsAnAcceptedCommitAfterTheSourceChanges),
            static value => value < 3 ? value * 2 : Fault.Of(PresentationReason.Range, value));

        _ = await Expect.FailReasonAsync(deferred.Write(refusedAtThree), PresentationReason.Range);
        CancellationToken token = TestContext.Current.CancellationToken;
        await (source.Write(new Commit<int>(nameof(StateSource.Held), static _ => 2)) >> deferred.Settlement.Accept).RunAsync(token);

        Assert.Equal(2, Assert.Single(await source.Read.RunAsync(token)));
    }

    [Fact]
    public void RetryingAfterOneTargetRefusesCannotApplyTheEditTwiceToAnotherTarget() {
        StateSource<int> first = StateSource.Held(1);
        StateSource<int> last = StateSource.Held(2);
        StateSource<int> draft = StateSource.Deferred(StateSource.Merged([first, last]));
        Commit<int> raise = new("Raise", static value => value < 3 ? value + 1 : Fault.Of(PresentationReason.Range, value));
        _ = (draft.Write(raise) >> last.Write(raise)).Run();

        Expect.FailedReason(draft.Settlement.Accept.RunSafe(), PresentationReason.Range);
        _ = (last.Write(new Commit<int>("Lower", static value => value - 1)) >> draft.Settlement.Accept).Run();

        Assert.Equal(2, Assert.Single(first.Read.Run()));
        Assert.Equal(3, Assert.Single(last.Read.Run()));
    }

    [Fact]
    public void DiscardRestoresEachTargetEvenWhenTheirEditedValuesCoincide() {
        StateSource<Level> first = StateSource.Held(new Level(1d, 2));
        StateSource<Level> other = StateSource.Held(new Level(3d, 2));
        StateSource<Level> source = StateSource.Revertible(StateSource.Merged([first, other]));
        _ = source.Write(new Commit<Level>("Mute", static level => level with { Gain = 0d })).Run();
        Assert.Equal<double>([0d, 0d], source.Read.Run().Map(static level => level.Gain));
        _ = source.Settlement.Discard.Run();

        Assert.Equal(1d, Assert.Single(first.Read.Run()).Gain);
        Assert.Equal(3d, Assert.Single(other.Read.Run()).Gain);
    }

    // --- [CONCURRENCY]

    [Theory(Timeout = 15000)]
    [InlineData(true)]
    [InlineData(false)]
    public async Task CancellingAQueuedEditLeavesTheNextWriterFreeToCommit(bool deferred) {
        CancellationToken token = TestContext.Current.CancellationToken;
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<Unit> resume = new(TaskCreationOptions.RunContinuationsAsynchronously);
        StateSource<int> held = StateSource.Held(0);
        StateSource<int> slow = held with {
            Read = IO.liftAsync(env => {
                entered.TrySetResult();
                return resume.Task.WaitAsync(env.Token);
            }).Bind(_ => held.Read),
        };
        StateSource<int> source = deferred ? StateSource.Deferred(slow) : StateSource.Revertible(slow);
        Task<Unit> first = source.Write(new Commit<int>("Add", static value => value + 1)).RunAsync(token).AsTask();
        using CancellationTokenSource cancel = CancellationTokenSource.CreateLinkedTokenSource(token);
        using EnvIO scope = EnvIO.New(token: cancel.Token);
        try {
            await entered.Task.WaitAsync(token);
            Task<Unit> queued = source.Write(new Commit<int>("Clear", static _ => 0)).RunAsync(scope).AsTask();
            await cancel.CancelAsync();
            _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => queued.WaitAsync(token));
        } finally {
            resume.TrySetResult(unit);
            await first;
        }

        await (source.Write(new Commit<int>("Double", static value => value * 2)) >> source.Settlement.Accept).RunAsync(token);
        Assert.Equal(2, Assert.Single(await held.Read.RunAsync(token)));
    }

    [Fact]
    public async Task ConcurrentRelativeEditsAgreeWithTheirSerialSum() {
        StateSource<int> source = StateSource.Held(0);
        int[] deltas = [.. Enumerable.Range(1, 32)];

        Fin<Unit>[] completed = await Fixtures.TogetherAsync([.. deltas.Select<int, Func<Task<Fin<Unit>>>>(delta => () =>
            Expect.RunSafeAsync(source.Write(new Commit<int>(nameof(ConcurrentRelativeEditsAgreeWithTheirSerialSum), value => value + delta))))]);

        Assert.All(completed, static result => Assert.True(result.IsSucc));
        Assert.Equal(deltas.Sum(), Assert.Single(await source.Read.RunAsync(TestContext.Current.CancellationToken)));
    }

    // --- [MAPPING]

    [Fact]
    public void ARejectedMappedIdentifierNamesTheInputAndKeepsEveryTargetIntact() {
        Property<Level, Key> mapped = Property.Of(static (Level state) => state.Channel).Mapped<Key>(
            static index => new Key.Ordinal((uint)index),
            static key => key is Key.Ordinal { Index: < 8 and var index } ? (int)index : Fault.Of(PresentationReason.Missing, key));
        Level[] original = [new(2d, 5), new(6d, 1)];
        StateSource<Level> source = StateSource.Merged(toSeq(original.Select(static target => StateSource.Held(target))));
        using Store<Level> store = Store.Open(source, s_invariant).Run();
        Key absent = new Key.Named("missing");

        _ = mapped.In(store.Now.Run()).Write(EditPhase.Commit, absent).Run();

        Fault<PresentationReason> refused = store.Now.Run().Refused[mapped.Key].Single<Fault<PresentationReason>>();
        Assert.Equal(Some(PresentationReason.Missing), refused.Reason);
        Assert.Equal(absent, refused.Subject);
        Assert.Equal(original, source.Read.Run());
    }

    [Fact]
    public void DiscardingAJoinedEditPreservesAnOutsideChangeToTheUntouchedSide() {
        StateSource<int> number = StateSource.Held(7);
        StateSource<int> other = StateSource.Held(23);
        StateSource<(int Number, int Other)> joined = StateSource.Join(
            StateSource.Revertible(number), StateSource.Revertible(other), static (left, right) => (left, right), static pair => pair);

        _ = joined.Write(new Commit<(int Number, int Other)>("Raise", static pair => (pair.Number + 3, pair.Other))).Run();
        Assert.Equal(10, Assert.Single(number.Read.Run()));
        _ = (other.Write(new Commit<int>("Lower", static value => value - 1)) >> joined.Settlement.Discard).Run();

        Assert.Equal((7, 22), Assert.Single(joined.Read.Run()));
    }

    [Fact]
    public void AJoinedWriteRefusedForAnyPairLeavesBothSidesUntouched() {
        StateSource<int> ones = StateSource.Merged([StateSource.Held(1), StateSource.Held(2)]);
        StateSource<int> twos = StateSource.Merged([StateSource.Held(10), StateSource.Held(20)]);
        StateSource<(int One, int Two)> joined = StateSource.Join(ones, twos, static (one, two) => (one, two), static pair => pair);
        Commit<(int One, int Two)> raise = new("Raise", static pair => pair is (2, 20) ? Fault.Of(PresentationReason.Range, pair) : pair with { One = pair.One + 1 });

        Expect.FailedReason(joined.Write(raise).RunSafe(), PresentationReason.Range);
        Assert.Equal<int>([1, 2], ones.Read.Run());
        Assert.Equal<int>([10, 20], twos.Read.Run());
    }

    [Fact]
    public void AJoinedWriteGivingOneSideTwoValuesLeavesBothSidesUntouched() {
        StateSource<int> one = StateSource.Held(1);
        StateSource<int> twos = StateSource.Merged([StateSource.Held(10), StateSource.Held(20)]);
        StateSource<(int One, int Two)> joined = StateSource.Join(one, twos, static (left, right) => (left, right), static pair => pair);
        Commit<(int One, int Two)> sum = new("Sum", static pair => pair with { One = pair.One + pair.Two });

        Expect.FailedReason(joined.Write(sum).RunSafe(), PresentationReason.Unfit);
        Assert.Equal<int>([1], one.Read.Run());
        Assert.Equal<int>([10, 20], twos.Read.Run());
    }
}
