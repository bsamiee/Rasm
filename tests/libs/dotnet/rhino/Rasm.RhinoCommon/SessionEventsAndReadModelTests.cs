using System.Diagnostics;
using Rasm.Traversals;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SessionEventsAndReadModelTests {

    // --- [SESSION]

    private sealed class ProbeSkin : Skin;

    [Fact]
    public async Task SecondBindingIsRefusedWithoutReplacingTheExistingSession() {
        (Fin<Unit> refused, ActivitySource before, ActivitySource after) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from held in IO.lift(static () => Session.Activities)
            from second in IO.liftVAsync(static environment => Session.Bind(new ProbeSkin(), typeof(SessionEventsAndReadModelTests)).RunSafeAsync(environment))
            select (second, held, Session.Activities)));

        Expect.FailedReason(refused, RhinoReason.Taken);
        Assert.Same(before, after);
        Assert.Throws<InvalidOperationException>(static () => Session.Activities);
    }

    [Fact]
    public async Task ClosingCancelsAndDrainsPendingWorkBeforeCompleting() {
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource canceled = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        await RhinoHost.RunAsync(RhinoHost.Bound(IO.liftVAsync(async environment => {
            Task<Fin<int>> running = Session.StartAsync(IO.liftVAsync(async scope => {
                await using CancellationTokenRegistration registration = scope.Token.Register(() => canceled.TrySetResult());
                entered.SetResult();
                await released.Task.WaitAsync(TimeSpan.FromSeconds(10d), TimeProvider.System, environment.Token).ConfigureAwait(false);
                return 52;
            }));
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(10d), TimeProvider.System, environment.Token).ConfigureAwait(false);
            Task<Unit> closing = RhinoHost.RunAsync(Session.Close);
            try {
                await canceled.Task.WaitAsync(TimeSpan.FromSeconds(10d), TimeProvider.System, environment.Token).ConfigureAwait(false);
                Assert.False(closing.IsCompleted);
                Assert.False(running.IsCompleted);
            } finally {
                released.TrySetResult();
                await closing.WaitAsync(TimeSpan.FromSeconds(10d), TimeProvider.System, environment.Token).ConfigureAwait(false);
            }

            Assert.True(running.IsCompleted);
            return unit;
        })));
    }

    // --- [EVENTS]

    private sealed class ProbeEventArgs((string Key, int Mark) value) : EventArgs {
        public (string Key, int Mark) Value { get; } = value;
    }

    private sealed class ProbeEvents {
        private event EventHandler<ProbeEventArgs>? Raised;

        public HostEvent<ProbeEventArgs> Source => Subscriptions.On<ProbeEventArgs>(handler => Raised += handler, handler => Raised -= handler);

        public IO<Unit> Emit((string Key, int Mark) row) => IO.lift(() => Raised?.Invoke(this, new ProbeEventArgs(row)));
    }

    [Fact]
    public async Task DistinctEventsTrackTheLastMarkSeparatelyForEachKeyAndDetachOnScopeEnd() {
        Ref<Seq<(string Key, int Mark)>> delivered = Ref(Seq<(string Key, int Mark)>());
        ProbeEvents input = new();
        HostEvent<ProbeEventArgs> source = input.Source.DistinctUntilChanged(static row => row.Value.Key, static row => row.Value.Mark);
        Seq<(string Key, int Mark)> events = [
            ("a", 1), ("b", 1), ("a", 1), ("a", 2), ("b", 1), ("a", 1), ("b", 2),
        ];
        await RhinoHost.RunAsync(RhinoHost.Bound(source.Observe(row => atomic(() => delivered.Swap(held => held.Add(row.Value))))
            .Bind(_ => events.MapM(input.Emit)).Bracket()));
        Assert.Equal([("a", 1), ("b", 1), ("a", 2), ("a", 1), ("b", 2)], delivered.Value);
        await RhinoHost.RunAsync(input.Emit(("a", 77)));
        Assert.Equal(5, delivered.Value.Count);
    }

    // --- [READ_MODELS]

    [Fact]
    public async Task VisibleReadModelRefreshesOnTheNextMarkAfterAReadFails() {
        using EnvIO environment = EnvIO.New(token: TestContext.Current.CancellationToken);
        LiveModel<int> live = new(3);
        await live.Show(IO.pure(3)).RunAsync(environment);
        Error unreadable = Fault.Of(RhinoReason.Unreadable, typeof(LiveModel<int>));

        Assert.Same(unreadable, (await live.Refresh(IO.fail<int>(unreadable)).RunSafeAsync(environment)).RequireFailure());
        Assert.Equal(3, live.Value);
        await live.Refresh(IO.pure(17)).RunAsync(environment);
        Assert.Equal(17, live.Value);
    }

    [Fact]
    public async Task OlderReadCannotReplaceAValuePublishedForALaterMark() {
        using EnvIO environment = EnvIO.New(token: TestContext.Current.CancellationToken);
        LiveModel<int> live = new(3);
        await live.Show(IO.pure(3)).RunAsync(environment);
        TaskCompletionSource<int> earlier = new(TaskCreationOptions.RunContinuationsAsynchronously);

        Task<Unit> pending = live.Refresh(IO.liftVAsync(scope =>
            new ValueTask<int>(earlier.Task.WaitAsync(TimeSpan.FromSeconds(10), TimeProvider.System, scope.Token)))).RunAsync(environment).AsTask();
        Assert.False(pending.IsCompleted);
        await live.Refresh(IO.pure(29)).RunAsync(environment);
        earlier.SetResult(17);
        _ = await pending;

        Assert.Equal(29, live.Value);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task SharedReadModelCoalescesMarksRefreshesWhileAnyWatcherRemainsAndDefersWhileHidden() {
        Atom<Option<Action<Option<uint>>>> emit = Atom(Option<Action<Option<uint>>>.None);
        Atom<int> value = Atom(3);
        Atom<int> reads = Atom(0);
        HostEvent<Option<uint>> marks = new("Test marks", (_, deliver) => IO.lift(() => emit.Swap(_ => Some(deliver))).Map(unit));
        ReadModel<int> model = new([marks], _ => IO.lift(() => {
            reads.Swap(static count => count + 1);
            return value.Value;
        }));
        (int Initial, int Shared, int Refreshed, int Hidden, int Reopened, int ReadCount, bool Same) result =
            await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
                from first in Products.Owned(model.Watch(doc))
                from second in Products.Owned(model.Watch(doc))
                let initial = first.Value.Value
                let shared = reads.Value
                from dropped in first.Release
                from changed in IO.lift(() => value.Swap(static _ => 17))
                from post in IO.lift(emit.Value.ToFin(Error.New("The marks source has no subscriber.")))
                from coalesced in Marked(post, doc.RuntimeSerialNumber, 3)
                let refreshed = second.Value.Value
                from hidden in second.Release
                from newer in IO.lift(() => value.Swap(static _ => 29))
                from deferred in Marked(post, doc.RuntimeSerialNumber, 2)
                let hiddenRead = second.Value.Value
                from reopened in model.Watch(doc)
                select (initial, shared, refreshed, hiddenRead, reopened.Value, reads.Value, ReferenceEquals(second.Value, reopened)))));

        Assert.Equal((3, 1, 17, 17, 29, 3, true), result);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ChangeDeliveredWhileTheFirstReadRunsIsReadAgain() {
        Atom<int> value = Atom(3);
        Atom<Option<Action<Option<uint>>>> emit = Atom(Option<Action<Option<uint>>>.None);
        ReadModel<int> model = new(
            [new("Test marks", (_, deliver) => IO.lift(() => emit.Swap(_ => Some(deliver))).Map(unit))],
            doc => from held in value.ValueIO
                   from changed in when(held is 3, value.SwapIO(static _ => 17)
                       .Bind(_ => IO.lift(emit.Value.ToFin(Error.New("The marks source has no subscriber."))))
                       .Bind(post => Marked(post, doc.RuntimeSerialNumber, 1))).As()
                   select held);

        Assert.Equal(17, await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc => model.Watch(doc).Map(static live => live.Value)))));
    }

    private static IO<Unit> Marked(Action<Option<uint>> post, uint serial, int count)
        => IO.lift(() => toSeq(Enumerable.Repeat(Some(serial), count)).Iter(post)).OnUiThread().Bind(static _ => RhinoHost.IdleTurn);
}
