using CsCheck;
using Rhino.Runtime;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;
using System.Collections.Generic;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class HostEventsTests {

    // --- [SUBSCRIPTIONS]

    [Fact(Timeout = 30000)]
    public async Task ARefusedFeedReleasesEarlierSubscriptionsAndPreservesTheOriginalFault() {
        Atom<int> listeners = Atom(0);
        HostEvent<int> first = HostEvent.Of<int>(_ => listeners.Swap(static n => n + 1), _ => listeners.Swap(static n => n - 1));
        Error refusal = Fault.Of(RhinoReason.Taken, first.Label);
        HostEvent<int> second = new(nameof(refusal), _ =>
            IO.lift(() => Assert.Equal(1, listeners.Value)) >> IO.fail<Unit>(refusal));
        IO<Unit> read = (first + second).Feed.ReduceIO(unit, static (_, _) => IO.pure(Reduced.Done(unit))).Bracket();

        Assert.Same(refusal, await read.RequireFailureAsync().WaitAsync(TestContext.Current.CancellationToken));
        Assert.Equal(0, listeners.Value);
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
                .Bind(_ => IO.lift(() => toSeq(events).Iter(row => input.Swap(_ => row)))).Bracket());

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

    // --- [NAMED_CALLBACKS]

    [Fact]
    public async Task ACallbackThatFailsToFinishCannotReportItselfHandled() {
        NamedCallback name = new(Guid.NewGuid().ToString());
        Error refusal = Error.New(nameof(ACallbackThatFailsToFinishCannotReportItselfHandled));
        Fin<Unit> result = await RhinoHost.RunAsync(RhinoHost.Bound(
            name.Register(_ => IO.fail<Unit>(refusal))
                .Bind(_ => name.Call(static _ => { }, NamedCallback.Handled).Try().Run().As())));
        Assert.Equal(name.Name, Assert.IsType<string>(Expect.FailedReason(result, RhinoReason.Missing).Subject));
    }

    [Fact]
    public async Task ReleasingASupersededCallbackLeavesItsSuccessorCallable() {
        NamedCallback name = new(Guid.NewGuid().ToString());
        bool live = await RhinoHost.RunAsync(RhinoHost.Bound(
            from cleanup in Scopes.Released(() => HostUtils.RemoveNamedCallback(name.Name))
            from first in Scopes.Owned(name.Register(static _ => unitIO))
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
