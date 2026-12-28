using Rhino;
using Rhino.Runtime;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HostEventTests {

    // --- [SUBSCRIPTIONS]

    [Fact]
    public async Task ARefusedSubscriptionReleasesEarlierListenersBeforeRecovery() {
        Atom<int> listeners = Atom(0);
        HostEvent<int> first = HostEvent.Of<int>(handler => handler(sender: null, listeners.Swap(static n => n + 1)), _ => listeners.Swap(static n => n - 1));
        Error refusal = Fault.Of(RhinoReason.Taken, first.Label);
        HostEvent<int> both = first + new HostEvent<int>(nameof(refusal), _ =>
            IO.lift(() => Assert.Equal(1, listeners.Value)) >> IO.fail<Unit>(refusal));
        Seq<IO<Unit>> listening = [both.Subscribe(static _ => { }), both.Feed.ReduceIO(unit, static (_, _) => IO.pure(Reduced.Done(unit)))];
        (Seq<Fin<Unit>> results, int remaining) = await RhinoHost.RunAsync(
            from attempts in listening.MapM(static listen => listen.Try().Run().As())
            select (attempts, listeners.Value));
        Assert.All(results, result => Assert.Same(refusal, result.RequireFailure()));
        Assert.Equal(0, remaining);
    }

    [Theory]
    [InlineData(HeadlessSources.None, false, false)]
    [InlineData(HeadlessSources.Documents, true, false)]
    [InlineData(HeadlessSources.Application, false, false)]
    [InlineData(HeadlessSources.All, true, true)]
    public async Task FollowingAnAlreadyOpenHeadlessDocumentHonorsBothFiltersAndRestoresItsSetting(HeadlessSources sources, bool inWindow, bool windowless) {
        (bool headless, double before, double during, double after) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from prior in IO.lift(() => doc.ModelAbsoluteTolerance)
            from held in Scopes.Owned(DocumentEvents.Each(open => open.RuntimeSerialNumber == doc.RuntimeSerialNumber
                ? Scopes.Changed(() => open.ModelAbsoluteTolerance, next => open.ModelAbsoluteTolerance = next, prior * 2)
                : unitIO, sources))
            let watching = doc.ModelAbsoluteTolerance
            from released in held.Release
            select (RhinoApp.IsRunningHeadless, prior, watching, doc.ModelAbsoluteTolerance))));

        Assert.Equal((headless ? windowless : inWindow) ? before * 2 : before, during);
        Assert.Equal(before, after);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AReactionQueuedByAReleasedOrRefusedSubscriptionNeverRuns() {
        Atom<int> input = Atom(0);
        Atom<Seq<int>> received = Atom(Seq<int>());
        Error refusal = Error.New(nameof(AReactionQueuedByAReleasedOrRefusedSubscriptionNeverRuns));
        HostEvent<int> refused = new(nameof(refusal), send => IO.lift(() => send(3)) >> IO.fail<Unit>(refusal));
        IO<Unit> Kept(int value) => received.SwapIO(rows => rows.Add(value)).Map(unit);
        Seq<IO<Unit>> refusing = [refused.Within(Kept, Delivery.Posted), refused.PerTurn().Subscribe(values => received.Swap(rows => rows + values))];
        Seq<Fin<Unit>> results = await RhinoHost.RunAsync(RhinoHost.Bound(
            from held in Scopes.Owned(HostEvent.Of(input).Within(Kept, Delivery.Posted))
            from first in input.SwapIO(static _ => 1)
            from delivered in MainLoop.Turn
            from queued in (input.SwapIO(static _ => 2).Map(unit) >> held.Release).OnMainThread
            from attempts in refusing.MapM(static listen => listen.Try().Run().As()).OnMainThread
            from drained in MainLoop.Turn
            select attempts));
        Assert.All(results, result => Assert.Same(refusal, result.RequireFailure()));
        Assert.Equal(1, Assert.Single(received.Value));
    }

    // --- [NAMED_CALLBACKS]

    private static IO<bool> Answered(NamedCallback name, string entry)
        => name.Call(static _ => { }, args => Conversions.Present(args.TryGetBool(entry, out bool held), held));

    [Fact]
    public async Task ACallbackThatFailsToFinishCannotReportItselfHandled() {
        NamedCallback name = new(Guid.NewGuid().ToString());
        Fin<Unit> result = await RhinoHost.RunSafeAsync(RhinoHost.Bound(
            name.Register(static _ => IO.fail<Unit>(Errors.Closed)).Bind(_ => name.Call(static _ => { }, NamedCallback.Handled))));
        Assert.Equal(name.Name, Assert.IsType<string>(Expect.FailedReason(result, RhinoReason.Missing).Subject));
    }

    [Fact]
    public async Task ReleasingASupersededCallbackLeavesItsSuccessorCallable() {
        NamedCallback name = new(Guid.NewGuid().ToString());
        Assert.True(await RhinoHost.RunAsync(RhinoHost.Bound(
            from cleanup in Scopes.Released(() => HostUtils.RemoveNamedCallback(name.Name))
            from first in Scopes.Owned(name.Register(static _ => unitIO))
            from handled in name.Call(static _ => { }, NamedCallback.Handled)
            from replaced in IO.lift(() => {
                HostUtils.RemoveNamedCallback(name.Name);
                HostUtils.RegisterNamedCallback(name.Name, static (_, args) => args.Set("successor", value: true));
            })
            from released in first.Release
            from answered in Answered(name, "successor")
            select answered)));
    }

    [Fact]
    public async Task ANameAlreadyRegisteredWithRhinoBelongsToTheOriginalCallback() {
        NamedCallback name = new(Guid.NewGuid().ToString());
        (Fin<Unit> attempt, bool original) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from cleanup in Scopes.Released(() => HostUtils.RemoveNamedCallback(name.Name))
            from claimed in IO.lift(() => HostUtils.RegisterNamedCallback(name.Name, static (_, args) => args.Set("owner", value: true)))
            from result in name.Register(static _ => unitIO).Bracket().Try().Run().As()
            from answered in Answered(name, "owner")
            select (result, answered)));
        Expect.FailedReason(attempt, RhinoReason.Taken);
        Assert.True(original);
    }
}
