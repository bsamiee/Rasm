using System.Diagnostics;
using Rhino;
using Rhino.Runtime;
using Xunit;

namespace Rasm.Rhino.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SessionEventsAndReadModelTests {

    // --- [SESSION]

    private sealed class ProbeSkin : Skin;

    [Fact]
    public async Task SecondBindingIsRefusedWithoutReplacingTheExistingSession() {
        (Fin<Unit> refused, ActivitySource before, ActivitySource after) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from held in IO.lift(static () => Session.Activities)
            from second in IO.liftVAsync<Fin<Unit>>(static environment => Session.Bind(new ProbeSkin(), typeof(SessionEventsAndReadModelTests)).RunSafeAsync(environment))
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

        public HostEvent<ProbeEventArgs> Source => Subscriptions.Inline<ProbeEventArgs>(handler => Raised += handler, handler => Raised -= handler);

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
        await RhinoHost.RunAsync(RhinoHost.Bound((
            from attached in source.Attach(row => atomicIO(() => delivered.Swap(held => held.Add(row.Value))).Map(unit))
            from sent in events.TraverseM(input.Emit).As()
            select sent).Bracket()));
        Assert.Equal<Seq<(string Key, int Mark)>>([("a", 1), ("b", 1), ("a", 2), ("a", 1), ("b", 2)], delivered.Value);
        await RhinoHost.RunAsync(input.Emit(("a", 77)));
        Assert.Equal(5, delivered.Value.Count);
    }

    // --- [READ_MODELS]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task SharedReadModelCoalescesMarksRefreshesWhileAnyWatcherRemainsAndDefersWhileHidden() {
        Atom<Option<Func<Option<uint>, IO<Unit>>>> emit = Atom(Option<Func<Option<uint>, IO<Unit>>>.None);
        Atom<int> value = Atom(3);
        Atom<int> reads = Atom(0);
        HostEvent<Option<uint>> marks = new("Test marks", deliver => IO.lift(() => emit.Swap(_ => Some(deliver))).Map(unit));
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
                from coalesced in Marked(emit.Value.IfNone(static () => throw new InvalidOperationException("mark source not attached")), doc.RuntimeSerialNumber, 3)
                let refreshed = second.Value.Value
                from hidden in second.Release
                from newer in IO.lift(() => value.Swap(static _ => 29))
                from deferred in Marked(emit.Value.IfNone(static () => throw new InvalidOperationException("mark source not attached")), doc.RuntimeSerialNumber, 2)
                let hiddenRead = second.Value.Value
                from reopened in model.Watch(doc)
                select (initial, shared, refreshed, hiddenRead, reopened.Value, reads.Value, ReferenceEquals(second.Value, reopened)))));

        Assert.Equal((3, 1, 17, 17, 29, 3, true), result);
    }

    private static IO<Unit> Marked(Func<Option<uint>, IO<Unit>> post, uint serial, int count) =>
        (from sent in Products.Each(toSeq(Enumerable.Repeat(Some(serial), count)).Map(post))
         from passed in IdleTurn()
         select passed).OnUiThread();

    private static IO<Unit> IdleTurn() =>
        (from idle in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
         from owned in use(() => {
             EventHandler handler = (_, _) => idle.TrySetResult();
             RhinoApp.Idle += handler;
             return handler;
         }, static handler => RhinoApp.Idle -= handler)
         from passed in IO.liftVAsync(async env => {
             await idle.Task.WaitAsync(TimeSpan.FromSeconds(10d), TimeProvider.System, env.Token).ConfigureAwait(false);
             return unit;
         })
         select passed).Bracket();
}
