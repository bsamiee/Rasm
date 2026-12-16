using System.Globalization;
using CsCheck;
using Rasm.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Xunit;

namespace Rasm.UI.Tests.Editing;

public sealed class StoreTests {
    internal sealed record Level(double Gain, int Channel);

    private static readonly Property<Level, double> s_gain = Property.Of(static (Level level) => level.Gain) with {
        Domain = static _ => new Domain<double>.Measured(Scale.Free.Within(-8d, 8d)),
    };

    [Fact]
    public void ARefusedPreviewKeepsTheBorderVisibleAndCancelLeavesTheDocumentAlone() {
        StateSource<Level> source = StateSource.Held(new Level(1.5d, 4));
        using Store<Level> store = Store.Open(source, new QuantityFormat(CultureInfo.GetCultureInfo("de-DE"))).Run();
        Bound<double> gain = s_gain.In(store.Now.Run());
        _ = (gain.Write(EditPhase.Begin, 1.5d) >> gain.Write(EditPhase.Preview, 8d) >> gain.Write(EditPhase.Preview, 9d)).Run();
        Snapshot<Level> blocked = store.Now.Run();

        Assert.Equal(new Level(8d, 4), Assert.Single(blocked.Targets));
        Assert.Equal(Some(UIReason.Range), blocked.Refused[s_gain.Key].Single<Fault<UIReason>>().Reason);
        Assert.Equal(new Level(1.5d, 4), Assert.Single(source.Read.Run()));
        _ = gain.Write(EditPhase.Cancel, 9d).Run();
        Snapshot<Level> restored = store.Now.Run();
        Assert.Empty(restored.Refused);
        Assert.True(restored.Held.IsNone);
        Assert.Equal(Some("1,50"), s_gain.In(restored).Text);
        Assert.Equal(new Level(1.5d, 4), Assert.Single(source.Read.Run()));
    }

    [Fact]
    public void AValidPreviewClearsItsOwnErrorWithoutCommittingUntilRelease() {
        StateSource<Level> source = StateSource.Held(new Level(1d, 3));
        using Store<Level> store = Store.Open(source, new QuantityFormat(CultureInfo.InvariantCulture)).Run();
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
            using (Store<Level> store = Store.Open(deferred, new QuantityFormat(CultureInfo.InvariantCulture)).Run()) {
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
    public async Task ConcurrentRelativeEditsCannotOverwriteEachOther() {
        StateSource<int> source = StateSource.Held(0);
        Commit<int> increment = new("Increment", static value => value + 1);
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await Parallel.ForEachAsync(Enumerable.Repeat(increment, 64), cancellation, async (change, token) =>
            _ = await source.Write(change).RunAsync(token));

        Assert.Equal(64, Assert.Single(await source.Read.RunAsync(cancellation)));
    }

    [Fact]
    public void ARejectedMappedIdentifierCannotReplaceAnUnrelatedValue() {
        Property<Level, Key> mapped = Property.Of(static (Level state) => state.Channel).Mapped<Key>(
            static index => new Key.Ordinal((uint)index),
            static key => key is Key.Ordinal { Index: < 8 and var index } ? (int)index : Fault.Of(UIReason.Missing, key));
        Level original = new(2d, 5);
        Key absent = new Key.Named("missing");

        Assert.Equal<object>(absent, Expect.FailedReason(mapped.Written(original, absent), UIReason.Missing).Subject);
        Assert.Equal(new Level(2d, 7), mapped.Written(original, new Key.Ordinal(7)).ThrowIfFail());
    }
}
