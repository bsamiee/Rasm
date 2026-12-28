using CsCheck;
using Rhino;
using Rhino.Runtime;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Xunit;
using System.Collections.Generic;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HostEventTests {

    // --- [SUBSCRIPTIONS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ARefusedSubscriptionReleasesEarlierListenersBeforeRecovery(bool feed) {
        Atom<int> listeners = Atom(0);
        HostEvent<int> first = HostEvent.Of<int>(handler => handler(sender: null, listeners.Swap(static n => n + 1)), _ => listeners.Swap(static n => n - 1));
        Error refusal = Fault.Of(RhinoReason.Taken, first.Label);
        HostEvent<int> second = new(nameof(refusal), _ =>
            IO.lift(() => Assert.Equal(1, listeners.Value)) >> IO.fail<Unit>(refusal));
        HostEvent<int> both = first + second;
        IO<Unit> listen = feed ? both.Feed.ReduceIO(unit, static (_, _) => IO.pure(Reduced.Done(unit))) : both.Subscribe(static _ => { });
        (Fin<Unit> result, int remaining) = await RhinoHost.RunAsync(
            from read in listen.Try().Run().As()
            select (read, listeners.Value));
        Assert.Same(refusal, result.RequireFailure());
        Assert.Equal(0, remaining);
    }

    [Theory]
    [InlineData(HeadlessSources.None)]
    [InlineData(HeadlessSources.Documents)]
    [InlineData(HeadlessSources.Application)]
    [InlineData(HeadlessSources.All)]
    public async Task FollowingAnAlreadyOpenHeadlessDocumentHonorsBothFiltersAndRestoresItsSetting(HeadlessSources sources) {
        (bool headless, double before, double during, double after) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from prior in IO.lift(() => doc.ModelAbsoluteTolerance)
            from held in Scopes.Owned(DocumentEvents.Each(open => open.RuntimeSerialNumber == doc.RuntimeSerialNumber
                ? Scopes.Changed(() => open.ModelAbsoluteTolerance, next => open.ModelAbsoluteTolerance = next, prior * 2)
                : unitIO, sources))
            let watching = doc.ModelAbsoluteTolerance
            from released in held.Release
            select (RhinoApp.IsRunningHeadless, prior, watching, doc.ModelAbsoluteTolerance))));

        bool followed = sources.HasFlag(HeadlessSources.Documents) && (!headless || sources.HasFlag(HeadlessSources.Application));
        Assert.Equal(followed ? before * 2 : before, during);
        Assert.Equal(before, after);
    }

    [Fact]
    public async Task ATransferLeavesTheValueWithItsRecipientAndTheSubscriptionWithTheCaller() {
        Atom<int> input = Atom(0);
        Atom<Seq<int>> received = Atom(Seq<int>());
        await using MemoryStream stream = await RhinoHost.RunAsync(
            from value in Scopes.Transfer(static () => new MemoryStream(), held =>
                HostEvent.Of(input).Subscribe(item => received.Swap(rows => rows.Add(item))).Map(_ => held))
            from sent in input.SwapIO(static _ => 1)
            select value);
        input.Swap(static _ => 2);
        Assert.True(stream.CanWrite);
        Assert.Equal(1, Assert.Single(received.Value));
    }

    [Fact]
    public async Task ATransferDisposesTheValueWhenConstructingTheContinuationThrows() {
        await using MemoryStream stream = new();
        InvalidOperationException cause = new();
        Error failure = await Scopes.Transfer<MemoryStream, Unit>(() => stream, _ => throw cause).RequireFailureAsync();
        Assert.Same(cause, failure.ToException());
        Assert.False(stream.CanWrite);
    }

    [Fact]
    public Task InterleavedKeysDeliverOnlyTheFirstChangeOfEachRunInArrivalOrder()
        => Gen.Int[0, 3].Select(Gen.Int[0, 2]).Array[1, 48].SampleAsync(static async rows => {
            (int Key, int Mark, int Index)[] events = [.. rows.Select(static (row, index) => (Key: row.Item1, Mark: row.Item2, Index: index))];
            Atom<(int Key, int Mark, int Index)> input = Atom((-1, -1, -1));
            Atom<Seq<int>> delivered = Atom(Seq<int>());
            await RhinoHost.RunAsync(HostEvent.Of(input)
                .Distinct(static row => row.Key, static row => row.Mark)
                .Subscribe(row => delivered.Swap(prior => prior.Add(row.Index)))
                .Bind(_ => toSeq(events).MapM(row => input.SwapIO(_ => row))).Bracket());
            input.Swap(static _ => (-1, -1, -1));
            IEnumerable<(int Key, int Mark, int Index)> runs = events.GroupBy(static row => row.Key).SelectMany(static group =>
                group.Take(1).Concat(group.Zip(group.Skip(1)).Where(static pair => pair.First.Mark != pair.Second.Mark).Select(static pair => pair.Second)));
            Assert.Equal(runs.Select(static row => row.Index).Order(), delivered.Value.AsEnumerable());
        });

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AReleasedSubscriptionCannotDeliverAnAlreadyPostedReaction() {
        Atom<int> input = Atom(0);
        Atom<Seq<int>> received = Atom(Seq<int>());
        await RhinoHost.RunAsync(RhinoHost.Bound(
            from held in Scopes.Owned(HostEvent.Of(input).Within(value => received.SwapIO(rows => rows.Add(value)).Map(unit), Delivery.Posted))
            from first in input.SwapIO(static _ => 1)
            from delivered in MainLoop.Turn
            from queued in (input.SwapIO(static _ => 2).Map(unit) >> held.Release).OnMainThread
            from drained in MainLoop.Turn
            select unit));
        Assert.Equal(1, Assert.Single(received.Value));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AnEventQueuedDuringARefusedSubscriptionCannotEscapeIntoTheNextTurn(bool batched) {
        Atom<bool> delivered = Atom(value: false);
        Error refusal = Error.New(nameof(AnEventQueuedDuringARefusedSubscriptionCannotEscapeIntoTheNextTurn));
        HostEvent<Unit> source = new(nameof(refusal), send => IO.lift(() => send(unit)) >> IO.fail<Unit>(refusal));
        IO<Unit> listen = batched
            ? source.PerTurn().Subscribe(_ => delivered.Swap(static _ => true))
            : source.Within(_ => delivered.SwapIO(static _ => true).Map(unit), Delivery.Posted);
        Fin<Unit> result = await RhinoHost.RunAsync(RhinoHost.Bound(
            from attempted in listen.Try().Run().As()
            from drained in MainLoop.Turn
            select attempted));
        Assert.Same(refusal, result.RequireFailure());
        Assert.False(delivered.Value);
    }

    [Fact]
    public async Task ReleasingAnOwnedScopeCancelsItsWorkAndLeavesItsParentRunning() {
        (bool own, bool parent) = await RhinoHost.RunAsync(
            from outer in IO.env
            from held in Scopes.Owned(IO.env.Map(static scope => scope.Token))
            from released in held.Release
            select (held.Value.IsCancellationRequested, outer.Token.IsCancellationRequested));
        Assert.Equal((true, false), (own, parent));
    }

    // --- [NAMED_CALLBACKS]

    [Fact]
    public async Task ACallbackThatFailsToFinishCannotReportItselfHandled() {
        NamedCallback name = new(Guid.NewGuid().ToString());
        Error refusal = Error.New(nameof(ACallbackThatFailsToFinishCannotReportItselfHandled));
        Fin<Unit> result = await RhinoHost.RunAsync(RhinoHost.Bound(
            name.Register(_ => IO.fail<Unit>(refusal)).Bind(registered => name.Call(static _ => { }, NamedCallback.Handled).Try().Run().As())));
        Assert.Equal(name.Name, Assert.IsType<string>(Expect.FailedReason(result, RhinoReason.Missing).Subject));
    }

    [Fact]
    public async Task ReleasingASupersededCallbackLeavesItsSuccessorCallable() {
        NamedCallback name = new(Guid.NewGuid().ToString());
        bool live = await RhinoHost.RunAsync(RhinoHost.Bound(
            from cleanup in Scopes.Released(() => HostUtils.RemoveNamedCallback(name.Name))
            from first in Scopes.Owned(name.Register(static _ => unitIO))
            from handled in name.Call(static _ => { }, NamedCallback.Handled)
            from removed in IO.lift(() => HostUtils.RemoveNamedCallback(name.Name))
            from replaced in IO.lift(() => HostUtils.RegisterNamedCallback(name.Name, static (_, args) => args.Set("successor", value: true)))
            from released in first.Release
            from args in use(static () => new NamedParametersEventArgs())
            from called in IO.lift(() => HostUtils.ExecuteNamedCallback(name.Name, args))
            select called && args.TryGetBool("successor", out bool successor) && successor));
        Assert.True(live);
    }

    [Fact]
    public async Task ANameAlreadyRegisteredWithRhinoBelongsToTheOriginalCallback() {
        NamedCallback name = new(Guid.NewGuid().ToString());
        (Fin<Unit> attempt, bool original) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from cleanup in Scopes.Released(() => HostUtils.RemoveNamedCallback(name.Name))
            from claimed in IO.lift(() => HostUtils.RegisterNamedCallback(name.Name, static (_, args) => args.Set("owner", value: true)))
            from result in name.Register(static _ => unitIO).Bracket().Try().Run().As()
            from args in use(static () => new NamedParametersEventArgs())
            from called in IO.lift(() => HostUtils.ExecuteNamedCallback(name.Name, args))
            select (result, called && args.TryGetBool("owner", out bool owner) && owner)));
        Expect.FailedReason(attempt, RhinoReason.Taken);
        Assert.True(original);
    }
}
