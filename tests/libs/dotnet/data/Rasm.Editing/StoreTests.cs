using System.Globalization;
using CsCheck;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Testing;
using Rasm.Traversals;
using Xunit;

namespace Rasm.Editing.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StoreTests {
    internal sealed record Level(double Gain, int Channel);

    private static readonly Property<Level, double> s_gain = Property.Of(static (Level level) => level.Gain) with {
        Domain = static _ => new Domain<double>.Measured(Scale.Free.Within(-8d, 8d)),
    };

    private static readonly QuantityFormat s_invariant = new(CultureInfo.InvariantCulture);

    // --- [PREVIEWS]

    [Theory]
    [InlineData(-9d, -8d)]
    [InlineData(9d, 8d)]
    public async Task CancellingAnOverflowClearsTheRefusalWithoutWritingTheDisplayedLimit(double attempted, double limit) {
        StateSource<Level> source = StateSource.Held(new Level(1.5d, 4));
        await using Store<Level> store = await source.Open(s_invariant).RunTestAsync();
        Bound<double> gain = s_gain.In(await store.Now.RunTestAsync());
        Snapshot<Level> blocked = await (gain.Write(EditPhase.Begin, 1.5d) >> gain.Write(EditPhase.Preview, attempted))
            .Bind(_ => store.Now).RunTestAsync();

        Assert.Equal(new Level(limit, 4), Assert.Single(blocked.Targets));
        Assert.True(s_gain.In(blocked).Refused.IsSome);
        Assert.Equal(Some(EditingReason.Range), blocked.Refused[s_gain.Key].Single<Fault<EditingReason>>().Reason);
        Assert.Equal(new Level(1.5d, 4), Assert.Single(await source.Read.RunTestAsync()));

        Snapshot<Level> cancelled = await gain.Write(EditPhase.Cancel, attempted).Bind(_ => store.Now).RunTestAsync();
        Assert.Empty(cancelled.Refused);
        Assert.Equal(new Level(1.5d, 4), Assert.Single(cancelled.Targets));
        Assert.Equal(new Level(1.5d, 4), Assert.Single(await source.Read.RunTestAsync()));
    }

    [Fact]
    public async Task AValidPreviewClearsItsOwnErrorWithoutCommittingUntilRelease() {
        StateSource<Level> source = StateSource.Held(new Level(1d, 3));
        await using Store<Level> store = await source.Open(s_invariant).RunTestAsync();
        Bound<double> gain = s_gain.In(await store.Now.RunTestAsync());
        Snapshot<Level> refused = await (gain.Write(EditPhase.Begin, 1d) >> gain.Write(EditPhase.Preview, -9d))
            .Bind(_ => store.Now).RunTestAsync();
        Assert.True(refused.Refused.ContainsKey(s_gain.Key));
        Snapshot<Level> shown = await gain.Write(EditPhase.Preview, -2d).Bind(_ => store.Now).RunTestAsync();

        Assert.Empty(shown.Refused);
        Assert.Equal(new Level(-2d, 3), Assert.Single(shown.Targets));
        Assert.Equal(new Level(1d, 3), Assert.Single(await source.Read.RunTestAsync()));
        Seq<Level> committed = await gain.Write(EditPhase.Commit, -2d).Bind(_ => source.Read).RunTestAsync();
        Assert.Equal(new Level(-2d, 3), Assert.Single(committed));
    }

    // --- [SETTLEMENT]

    [Fact(Timeout = 15000)]
    public async Task DisposalWaitsForTheLastSuspendedWrite() {
        CancellationToken token = TestContext.Current.CancellationToken;
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<Unit> resume = new(TaskCreationOptions.RunContinuationsAsynchronously);
        StateSource<Level> held = StateSource.Held(new Level(1d, 2));
        StateSource<Level> delayed = held with {
            Write = change => IO.liftAsync(() => {
                entered.TrySetResult();
                return resume.Task.WaitAsync(token);
            }) >> held.Write(change),
        };
        Store<Level> store = await delayed.Open(s_invariant).RunTestAsync();
        _ = await store.Now.Bind(static snapshot => s_gain.In(snapshot).Write(EditPhase.Step, 3d)).RunTestAsync();
        Task closing = store.DisposeAsync().AsTask();
        try {
            await entered.Task.WaitAsync(token);
            Assert.False(closing.IsCompleted);
        } finally {
            resume.TrySetResult(unit);
            await closing;
        }

        Assert.Equal(3d, Assert.Single(await held.Read.RunTestAsync()).Gain);
    }

    [Fact]
    public Task DisposingAnEditorWritesAccumulatedStepsButDropsTheLastPreview()
        => Gen.Int[-3, 3].Array[1, 8].Where(static steps => steps.Sum() is not 0).SampleAsync(static async steps => {
            StateSource<Level> source = StateSource.Held(new Level(0d, 10));
            StateSource<Level> deferred = source.Deferred();
            Property<Level, int> number = Property.Of(static (Level state) => state.Channel);
            await using (Store<Level> store = await deferred.Open(s_invariant).RunTestAsync()) {
                _ = await store.Now.Bind(snapshot =>
                    toSeq(steps).IterM(step => snapshot.Edited(number, new Edit<Level>(EditPhase.Step, value => value with { Channel = value.Channel + step })))
                    >> snapshot.Edited(number, new Edit<Level>(EditPhase.Preview, new Level(0d, 100)))).RunTestAsync();
            }

            Assert.Equal(10, Assert.Single(await source.Read.RunTestAsync()).Channel);
            Seq<Level> accepted = await deferred.Accept.Bind(_ => source.Read).RunTestAsync();
            Assert.Equal(10 + steps.Sum(), Assert.Single(accepted).Channel);
        }, iter: 32);

    [Fact]
    public void RetryingAPartlyAcceptedEditDoesNotReplayTheSuccessfulPrefix() {
        StateSource<int> source = StateSource.Held(1);
        StateSource<int> pending = source.Deferred();
        Commit<int> increment = new("Add", static value => value + 1);
        Commit<int> doubleSmall = new("Double", static value => value <= 2 ? value * 2 : Fault.Of(EditingReason.Range, value));
        _ = (pending.Write(increment) >> pending.Write(doubleSmall) >> source.Write(increment)).Run();

        Expect.FailedReason(pending.Accept.RunSafe(), EditingReason.Range);
        Assert.Equal(3, Assert.Single(source.Read.Run()));
        _ = (source.Write(new Commit<int>("Subtract", static value => value - 1)) >> pending.Accept).Run();
        Assert.Equal(4, Assert.Single(source.Read.Run()));
    }

    [Fact]
    public async Task ADeferredRefusalCannotReappearAsAnAcceptedCommitAfterTheSourceChanges() {
        StateSource<int> source = StateSource.Held(3);
        StateSource<int> deferred = source.Deferred();
        Commit<int> refusedAtThree = new(nameof(ADeferredRefusalCannotReappearAsAnAcceptedCommitAfterTheSourceChanges),
            static value => value < 3 ? value * 2 : Fault.Of(EditingReason.Range, value));

        _ = await Expect.FailReasonAsync(deferred.Write(refusedAtThree), EditingReason.Range);
        await (source.Write(new Commit<int>(nameof(StateSource.Held), static _ => 2)) >> deferred.Accept).RunTestAsync();

        Assert.Equal(2, Assert.Single(await source.Read.RunTestAsync()));
    }

    [Fact]
    public void RetryingAfterOneTargetRefusesCannotApplyTheEditTwiceToAnotherTarget() {
        StateSource<int> first = StateSource.Held(1);
        StateSource<int> last = StateSource.Held(2);
        StateSource<int> draft = StateSource.Merged([first, last]).Deferred();
        Commit<int> raise = new("Raise", static value => value < 3 ? value + 1 : Fault.Of(EditingReason.Range, value));
        _ = (draft.Write(raise) >> last.Write(raise)).Run();

        Expect.FailedReason(draft.Accept.RunSafe(), EditingReason.Range);
        _ = (last.Write(new Commit<int>("Lower", static value => value - 1)) >> draft.Accept).Run();

        Assert.Equal(2, Assert.Single(first.Read.Run()));
        Assert.Equal(3, Assert.Single(last.Read.Run()));
    }

    [Fact]
    public void DiscardRestoresEachTargetEvenWhenTheirEditedValuesCoincide() {
        StateSource<Level> first = StateSource.Held(new Level(1d, 2));
        StateSource<Level> other = StateSource.Held(new Level(3d, 2));
        StateSource<Level> source = StateSource.Merged([first, other]).Revertible();
        _ = source.Write(new Commit<Level>("Mute", static level => level with { Gain = 0d })).Run();
        Assert.Equal<double>([0d, 0d], source.Read.Run().Map(static level => level.Gain));
        _ = source.Discard.Run();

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
            Targets = IO.liftAsync(env => {
                entered.TrySetResult();
                return resume.Task.WaitAsync(env.Token);
            }).Bind(_ => held.Targets),
        };
        StateSource<int> source = deferred ? slow.Deferred() : slow.Revertible();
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

        await (source.Write(new Commit<int>("Double", static value => value * 2)) >> source.Accept).RunAsync(token);
        Assert.Equal(2, Assert.Single(await held.Read.RunAsync(token)));
    }

    [Fact]
    public async Task ConcurrentRelativeEditsAgreeWithTheirSerialSum() {
        StateSource<int> source = StateSource.Held(0);
        int[] deltas = [.. Enumerable.Range(1, 32)];

        Fin<Unit>[] completed = await Fixtures.TogetherAsync([.. deltas.Select<int, Func<Task<Fin<Unit>>>>(delta => () =>
            Expect.RunSafeAsync(source.Write(new Commit<int>(nameof(ConcurrentRelativeEditsAgreeWithTheirSerialSum), value => value + delta))))]);

        Assert.All(completed, static result => Assert.True(result.IsSucc));
        Assert.Equal(deltas.Sum(), Assert.Single(await source.Read.RunTestAsync()));
    }

    // --- [MAPPING]

    [Fact]
    public async Task ARejectedMappedIdentifierNamesTheInputAndKeepsEveryTargetIntact() {
        Property<Level, Key> mapped = Property.Of(static (Level state) => state.Channel).Mapped<Key>(
            static index => new Key.Ordinal((uint)index),
            static key => key is Key.Ordinal { Index: < 8 and var index } ? (int)index : Fault.Of(EditingReason.Missing, key));
        Level[] original = [new(2d, 5), new(6d, 1)];
        StateSource<Level> source = StateSource.Merged(toSeq(original.Select(static target => StateSource.Held(target))));
        await using Store<Level> store = await source.Open(s_invariant).RunTestAsync();
        Key absent = new Key.Named("missing");

        Snapshot<Level> rejected = await store.Now.Bind(snapshot => mapped.In(snapshot).Write(EditPhase.Commit, absent))
            .Bind(_ => store.Now).RunTestAsync();
        Fault<EditingReason> refused = rejected.Refused[mapped.Key].Single<Fault<EditingReason>>();
        Assert.Equal(Some(EditingReason.Missing), refused.Reason);
        Assert.Equal(absent, refused.Subject);
        Assert.Equal(original, await source.Read.RunTestAsync());
    }

    [Fact]
    public void DiscardingAJoinedEditPreservesAnOutsideChangeToTheUntouchedSide() {
        StateSource<int> number = StateSource.Held(7);
        StateSource<int> other = StateSource.Held(23);
        StateSource<(int Number, int Other)> joined = StateSource.Join(
            number.Revertible(), other.Revertible(), static (left, right) => (left, right), static pair => pair);

        _ = joined.Write(new Commit<(int Number, int Other)>("Raise", static pair => (pair.Number + 3, pair.Other))).Run();
        Assert.Equal(10, Assert.Single(number.Read.Run()));
        _ = (other.Write(new Commit<int>("Lower", static value => value - 1)) >> joined.Discard).Run();

        Assert.Equal((7, 22), Assert.Single(joined.Read.Run()));
    }

    [Fact]
    public void AJoinedWriteRefusedForAnyPairLeavesBothSidesUntouched() {
        StateSource<int> ones = StateSource.Merged([StateSource.Held(1), StateSource.Held(2)]);
        StateSource<int> twos = StateSource.Merged([StateSource.Held(10), StateSource.Held(20)]);
        StateSource<(int One, int Two)> joined = StateSource.Join(ones, twos, static (one, two) => (one, two), static pair => pair);
        Commit<(int One, int Two)> raise = new("Raise", static pair => pair is (2, 20) ? Fault.Of(EditingReason.Range, pair) : pair with { One = pair.One + 1 });

        Expect.FailedReason(joined.Write(raise).RunSafe(), EditingReason.Range);
        Assert.Equal<int>([1, 2], ones.Read.Run());
        Assert.Equal<int>([10, 20], twos.Read.Run());
    }

    [Fact]
    public void AJoinedWriteGivingOneSideTwoValuesLeavesBothSidesUntouched() {
        StateSource<int> one = StateSource.Held(1);
        StateSource<int> twos = StateSource.Merged([StateSource.Held(10), StateSource.Held(20)]);
        StateSource<(int One, int Two)> joined = StateSource.Join(one, twos, static (left, right) => (left, right), static pair => pair);
        Commit<(int One, int Two)> sum = new("Sum", static pair => pair with { One = pair.One + pair.Two });

        Expect.FailedReason(joined.Write(sum).RunSafe(), EditingReason.Unfit);
        Assert.Equal<int>([1], one.Read.Run());
        Assert.Equal<int>([10, 20], twos.Read.Run());
    }
}
