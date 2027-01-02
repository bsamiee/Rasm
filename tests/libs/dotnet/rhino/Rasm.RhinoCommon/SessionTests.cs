using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Microsoft.Extensions.Logging.Abstractions;
using Rhino;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Tests;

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
    public async Task AThrowDuringConfigurationReleasesTheRegistrationBeforeRetry() {
        InvalidOperationException thrown = new(nameof(AThrowDuringConfigurationReleasesTheRegistrationBeforeRetry));
        Guid product = Guid.NewGuid();
        IO<HostSession> open = Session.Open(product, typeof(Enumerable).Assembly, NullLogger.Instance);
        await RhinoHost.RunAsync(RhinoHost.Bound(IO.lift(() => {
            HostSession outer = Session.Current.ThrowIfFail();
            Fin<HostSession> refused = Session.Open(open, owner => {
                Assert.Same(owner, Session.Current.ThrowIfFail());
                throw thrown;
            });
            Assert.Same(thrown, refused.RequireFailure().ToException());
            Expect.FailedReason(Session.For(typeof(Enumerable).Assembly), RhinoReason.Unavailable);
            Assert.Same(outer, Session.Current.ThrowIfFail());
        }) >> Session.Use(product, typeof(Enumerable).Assembly, NullLogger.Instance,
            IO.lift(() => Assert.Equal(product, Session.Product.ThrowIfFail())))));
    }

    [Fact(Timeout = 30_000)]
    public async Task ShutdownFromACallbackKeepsItsResourcesUntilItReturnsAndRefusesNewCalls() {
        Atom<int> releases = Atom(0);
        IO<Unit> release = releases.SwapIO(static count => count + 1).Map(unit);
        await RhinoHost.RunAsync(RhinoHost.Bound(Session.Use(Guid.NewGuid(), typeof(Enumerable).Assembly, NullLogger.Instance,
            from owner in IO.lift(static () => Session.Current)
            from resource in Scopes.Released(release).Scoped(Some(owner.Scope))
            from finished in IO.lift(() => owner.Run(IO.lift(() => {
                _ = owner.Shutdown().ThrowIfFail();
                Assert.False(owner.IsLive);
                Assert.Same(owner, Session.Current.ThrowIfFail());
                Expect.FailedReason(Session.For(owner.Assembly), RhinoReason.Unavailable);
                Expect.FailedReason(owner.Run(unitIO), RhinoReason.Unavailable);
                Assert.Equal(0, releases.Value);
            })))
            select unit))).WaitAsync(TestContext.Current.CancellationToken);

        Assert.Equal(1, releases.Value);
    }

    [Fact(Timeout = 30_000)]
    public async Task ShutdownAwaitsRetainedOwnersBeforeReleasingTheirChildren() {
        CancellationToken token = TestContext.Current.CancellationToken;
        TaskCompletionSource closing = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource resume = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Atom<int> released = Atom(0);
        await RhinoHost.RunAsync(RhinoHost.Bound(Session.Use(Guid.NewGuid(), typeof(Enumerable).Assembly, NullLogger.Instance,
            from owner in IO.lift(static () => Session.Current)
            from retained in Scopes.Retained(Scopes.Released(released.SwapIO(static count => count + 1).Map(unit)),
                _ => IO.liftAsync(async () => {
                    closing.SetResult();
                    await resume.Task.WaitAsync(token).ConfigureAwait(false);
                    return unit;
                })).Scoped(Some(owner.Scope))
            from stopped in IO.liftAsync(async () => {
                Task<Unit> shutdown = RhinoHost.RunAsync(owner.Close);
                try {
                    await closing.Task.WaitAsync(token).ConfigureAwait(false);
                    Assert.False(shutdown.IsCompleted);
                    Assert.Equal(0, released.Value);
                } finally {
                    resume.TrySetResult();
                    await shutdown.WaitAsync(token).ConfigureAwait(false);
                }

                return unit;
            })
            select unit))).WaitAsync(token);
        Assert.Equal(1, released.Value);
    }

    [Fact]
    public async Task ReopeningAProductCannotReviveWorkFromItsClosedSession() {
        Guid product = Guid.NewGuid();
        IO<HostSession> current = IO.lift(static () => Session.Current);
        (HostSession original, HostSession after) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from outer in current
            from closed in Session.Use(product, typeof(Enumerable).Assembly, NullLogger.Instance, current)
            from checkedOwner in Session.Use(product, typeof(Enumerable).Assembly, NullLogger.Instance,
                from live in current
                from released in closed.Close
                from stale in IO.liftAsync(() => closed.StartAsync(current))
                from registered in IO.lift(() => Session.For(live.Assembly))
                from worker in IO.liftAsync(() => Session.StartAsync(current))
                from verified in IO.lift(() => {
                    Assert.NotSame(closed, live);
                    Expect.FailedReason(stale, RhinoReason.Unavailable);
                    Assert.Same(live, registered);
                    Assert.Same(live, worker.ThrowIfFail());
                })
                select unit)
            from restored in current
            select (outer, restored)));

        Assert.Same(original, after);
        Expect.FailedReason(Session.For(typeof(Enumerable).Assembly), RhinoReason.Unavailable);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task SecondBindingIsRefusedWithoutReplacingTheExistingSession() {
        (Fin<Unit> refused, ActivitySource before, ActivitySource after) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from held in IO.lift(static () => Session.Activities)
            from second in IO.liftVAsync(static environment => Session.Open(new SecondSkin(), typeof(SessionTests).Assembly, NullLogger.Instance).Map(static _ => unit).RunSafeAsync(environment))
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
                Assert.Equal((false, false, false), (closing.IsCompleted, joining.IsCompleted, running.IsCompleted));
            } finally {
                released.TrySetResult();
                await Task.WhenAll(closing, joining).WaitAsync(environment.Token).ConfigureAwait(false);
            }

            Assert.True(running.IsCompletedSuccessfully);
            return unit;
        }))).WaitAsync(TestContext.Current.CancellationToken);
    }
}
