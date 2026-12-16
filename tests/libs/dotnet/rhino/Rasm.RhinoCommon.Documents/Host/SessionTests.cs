using System.Diagnostics;
using CsCheck;
using Microsoft.Extensions.Logging.Abstractions;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SessionTests {

    // --- [THREADS]

    [Fact]
    public Task ConcurrentCallersEachRunOnTheMainThread()
        => Gen.Int[2, 16].SampleAsync(static async callers =>
            Assert.All(
                await Task.WhenAll(Enumerable.Range(0, callers).Select(static _ => Task.Run(static () => RhinoHost.RunAsync(IO.lift(static () => RhinoApp.IsOnMainThread).OnMainThread)))),
                Assert.True));

    // --- [FAILURES]

    [Fact]
    public async Task ExceptionOnTheMainThreadReturnsAsTheRunFailure() {
        InvalidOperationException thrown = new(nameof(ExceptionOnTheMainThreadReturnsAsTheRunFailure));
        Assert.Same(thrown, (await IO.lift(Unit () => throw thrown).OnMainThread.RequireFailureAsync()).Single<Error>().ToException());
    }

    // --- [SESSION]

    private sealed class ProbeSkin : Skin;

    [Fact]
    public async Task SecondBindingIsRefusedWithoutReplacingTheExistingSession() {
        (Fin<Unit> refused, ActivitySource before, ActivitySource after) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from held in IO.lift(static () => Session.Activities)
            from second in IO.liftVAsync(static environment => Session.Bind(new ProbeSkin(), typeof(SessionTests).Assembly, NullLogger.Instance).RunSafeAsync(environment))
            from current in IO.lift(static () => Session.Activities)
            select (second, held, current)));

        Expect.FailedReason(refused, RhinoReason.Taken);
        Assert.Same(before, after);
        Expect.FailedReason(Session.Activities, RhinoReason.Unavailable);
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
}
