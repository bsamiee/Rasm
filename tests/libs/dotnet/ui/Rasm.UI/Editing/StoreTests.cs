using System.Globalization;
using CsCheck;
using Rasm.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Styling;
using Xunit;

namespace Rasm.UI.Tests.Editing;

public sealed class StoreTests {
    internal sealed record Level(double Gain, int Channel);

    private static readonly Property<Level, double> s_gain = Property.Of(static (Level level) => level.Gain) with {
        Domain = static _ => new Domain<double>.Measured(Scale.Free.Within(-8d, 8d)),
    };

    private static readonly QuantityFormat s_invariant = new(CultureInfo.InvariantCulture);

    [Fact]
    public void CancellingABoundedPreviewClearsItsRefusalWithoutWritingTheClamp() {
        StateSource<Level> source = StateSource.Held(new Level(1.5d, 4));
        using Store<Level> store = Store.Open(source, s_invariant).Run();
        Bound<double> gain = s_gain.In(store.Now.Run());
        _ = (gain.Write(EditPhase.Begin, 1.5d) >> gain.Write(EditPhase.Preview, 9d)).Run();
        Assert.Contains(StyleState.Refused, s_gain.In(store.Now.Run()).Marks);

        _ = gain.Write(EditPhase.Cancel, 9d).Run();

        Assert.Empty(store.Now.Run().Refused);
        Assert.Equal(new Level(1.5d, 4), Assert.Single(source.Read.Run()));
    }

    [Fact]
    public void ABoundedPreviewShowsItsClampAndReportsWhyItRefusedThePointerValue() {
        StateSource<Level> source = StateSource.Held(new Level(1.5d, 4));
        using Store<Level> store = Store.Open(source, s_invariant).Run();
        Bound<double> gain = s_gain.In(store.Now.Run());

        _ = (gain.Write(EditPhase.Begin, 1.5d) >> gain.Write(EditPhase.Preview, 9d)).Run();
        Snapshot<Level> blocked = store.Now.Run();

        Assert.Equal(new Level(8d, 4), Assert.Single(blocked.Targets));
        Assert.Equal(Some(UIReason.Range), blocked.Refused[s_gain.Key].Single<Fault<UIReason>>().Reason);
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

    [Fact]
    public void DisposingAnEditorWritesAccumulatedStepsButDropsTheLastPreview()
        => Gen.Int[-3, 3].Array[1, 8].Where(static steps => steps.Sum() != 0).Sample(static steps => {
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
        Commit<int> doubleSmall = new("Double", static value => value <= 2 ? value * 2 : Fault.Of(UIReason.Range, value));
        _ = (pending.Write(increment) >> pending.Write(doubleSmall) >> source.Write(increment)).Run();

        Expect.FailedReason(pending.Settlement.Accept.RunSafe(), UIReason.Range);
        Assert.Equal(3, Assert.Single(source.Read.Run()));
        _ = (source.Write(new Commit<int>("Subtract", static value => value - 1)) >> pending.Settlement.Accept).Run();
        Assert.Equal(4, Assert.Single(source.Read.Run()));
    }

    [Fact]
    public async Task ADeferredRefusalCannotReappearAsAnAcceptedCommitAfterTheSourceChanges() {
        StateSource<int> source = StateSource.Held(3);
        StateSource<int> deferred = StateSource.Deferred(source);
        Commit<int> refusedAtThree = new(nameof(ADeferredRefusalCannotReappearAsAnAcceptedCommitAfterTheSourceChanges),
            static value => value < 3 ? value * 2 : Fault.Of(UIReason.Range, value));

        _ = await Expect.FailReasonAsync(deferred.Write(refusedAtThree), UIReason.Range);
        CancellationToken token = TestContext.Current.CancellationToken;
        await (source.Write(new Commit<int>(nameof(StateSource.Held), static _ => 2)) >> deferred.Settlement.Accept).RunAsync(token);

        Assert.Equal(2, Assert.Single(await source.Read.RunAsync(token)));
    }

    [Fact]
    public void DiscardRestoresEachTargetEvenWhenTheirEditedValuesCoincide() {
        StateSource<Level> first = StateSource.Held(new Level(1d, 2));
        StateSource<Level> other = StateSource.Held(new Level(3d, 2));
        StateSource<Level> source = StateSource.Revertible(StateSource.Merged<Level>([first, other]));
        _ = source.Write(new Commit<Level>("Mute", static level => level with { Gain = 0d })).Run();
        Assert.Equal<double>([0d, 0d], source.Read.Run().Map(static level => level.Gain));
        _ = source.Settlement.Discard.Run();

        Assert.Equal(1d, Assert.Single(first.Read.Run()).Gain);
        Assert.Equal(3d, Assert.Single(other.Read.Run()).Gain);
    }

    [Fact]
    public async Task ConcurrentRelativeEditsAgreeWithTheirSerialSum() {
        StateSource<int> source = StateSource.Held(0);
        int[] deltas = [.. Enumerable.Range(1, 32)];

        Fin<Unit>[] completed = await Fixtures.TogetherAsync<Fin<Unit>>([.. deltas.Select<int, Func<Task<Fin<Unit>>>>(delta => () =>
            Expect.RunSafeAsync(source.Write(new Commit<int>(nameof(ConcurrentRelativeEditsAgreeWithTheirSerialSum), value => value + delta))))]);

        Assert.All(completed, static result => Assert.True(result.IsSucc));
        Assert.Equal(deltas.Sum(), Assert.Single(await source.Read.RunAsync(TestContext.Current.CancellationToken)));
    }

    [Fact]
    public void ARejectedMappedIdentifierNamesTheInputAndKeepsEveryTargetIntact() {
        Property<Level, Key> mapped = Property.Of(static (Level state) => state.Channel).Mapped<Key>(
            static index => new Key.Ordinal((uint)index),
            static key => key is Key.Ordinal { Index: < 8 and var index } ? (int)index : Fault.Of(UIReason.Missing, key));
        Level[] original = [new(2d, 5), new(6d, 1)];
        StateSource<Level> source = StateSource.Merged(toSeq(original.Select(static target => StateSource.Held(target))));
        using Store<Level> store = Store.Open(source, s_invariant).Run();
        Key absent = new Key.Named("missing");

        _ = mapped.In(store.Now.Run()).Write(EditPhase.Commit, absent).Run();

        Fault<UIReason> refused = store.Now.Run().Refused[mapped.Key].Single<Fault<UIReason>>();
        Assert.Equal(Some(UIReason.Missing), refused.Reason);
        Assert.Equal<object>(absent, refused.Subject);
        Assert.Equal<Level>(original, source.Read.Run());
    }

    [Fact]
    public void AJoinedCommitOnlyWritesTheChangedSource() {
        StateSource<int> number = StateSource.Held(7);
        StateSource<int> other = StateSource.Held(23) with {
            Write = static _ => IO.fail<Unit>(Fault.Of(UIReason.Derived, typeof(int))),
        };
        StateSource<(int Number, int Other)> joined = StateSource.Join(number, other, static (left, right) => (left, right), static pair => pair);

        _ = joined.Write(new Commit<(int Number, int Other)>(nameof(AJoinedCommitOnlyWritesTheChangedSource),
            static pair => (pair.Number + 3, pair.Other))).Run();

        Assert.Equal((10, 23), Assert.Single(joined.Read.Run()));
    }
}
