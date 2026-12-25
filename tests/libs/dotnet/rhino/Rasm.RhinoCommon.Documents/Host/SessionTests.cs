using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Microsoft.Extensions.Logging.Abstractions;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Host;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SessionTests {
    private sealed class SecondSkin : Skin;

    // --- [DISPATCH]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task BackgroundWorkStartedFromRhinosWindowLeavesTheUiThread() {
        Fin<bool> worker = await RhinoHost.RunAsync(RhinoHost.Bound(IO.liftAsync(static () => {
            Assert.True(RhinoApp.IsOnMainThread);
            return Session.StartAsync(IO.lift(static () => Thread.CurrentThread.IsThreadPoolThread && !RhinoApp.IsOnMainThread));
        })));
        Assert.True(worker.ThrowIfFail());
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ConcurrentCallersEachRunOnTheMainThread()
        => Gen.Int[2, 16].SampleAsync(static async callers => {
            int[] tickets = [.. Enumerable.Range(0, callers)];
            int[] completed = await Fixtures.TogetherAsync([.. tickets.Select(static ticket =>
                new Func<Task<int>>(() => RhinoHost.RunAsync(IO.lift(() => RhinoApp.IsOnMainThread && !RhinoApp.InvokeRequired ? ticket : -1).OnMainThread)))]);
            Assert.Equal(tickets, completed);
        });

    [Fact]
    public async Task ExceptionOnTheMainThreadReturnsAsTheRunFailure() {
        InvalidOperationException thrown = new(nameof(ExceptionOnTheMainThreadReturnsAsTheRunFailure));
        Assert.Same(thrown, (await IO.lift(Unit () => throw thrown).OnMainThread.RequireFailureAsync()).Single<Error>().ToException());
    }

    // --- [LIFETIME]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task SecondBindingIsRefusedWithoutReplacingTheExistingSession() {
        (Fin<Unit> refused, ActivitySource before, ActivitySource after) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from held in IO.lift(static () => Session.Activities)
            from second in IO.liftVAsync(static environment => Session.Bind(new SecondSkin(), typeof(SessionTests).Assembly, NullLogger.Instance).RunSafeAsync(environment))
            from current in IO.lift(static () => Session.Activities)
            select (second, held, current)));

        Expect.FailedReason(refused, RhinoReason.Taken);
        Assert.Same(before, after);
        Expect.FailedReason(Session.Activities, RhinoReason.Unavailable);
    }

    [Fact(Timeout = 30000)]
    public async Task ConcurrentClosersRejectNewWorkAndWaitForCancellationCleanup() {
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource canceled = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        await RhinoHost.RunAsync(RhinoHost.Bound(IO.liftVAsync(async environment => {
            Task<Fin<Unit>> running = Session.StartAsync(IO.liftVAsync(async scope => {
                await using CancellationTokenRegistration registration = scope.Token.Register(() => canceled.TrySetResult());
                entered.SetResult();
                await released.Task.WaitAsync(environment.Token).ConfigureAwait(false);
                return unit;
            }));
            await entered.Task.WaitAsync(environment.Token).ConfigureAwait(false);
            Task<Unit> closing = RhinoHost.RunAsync(Session.Close);
            Task<Unit> joining = RhinoHost.RunAsync(Session.Close);
            try {
                await canceled.Task.WaitAsync(environment.Token).ConfigureAwait(false);
                Expect.FailedReason(await Session.StartAsync(IO.pure(1)), RhinoReason.Unavailable);
                Assert.False(closing.IsCompleted);
                Assert.False(joining.IsCompleted);
                Assert.False(running.IsCompleted);
            } finally {
                released.TrySetResult();
                await Task.WhenAll(closing, joining).WaitAsync(environment.Token).ConfigureAwait(false);
            }

            Assert.True(running.IsCompletedSuccessfully);
            return unit;
        }))).WaitAsync(TestContext.Current.CancellationToken);
    }
}
