using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ReadModelsTests {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AChangeDuringTheInitialReadCannotFallBetweenReadingAndSubscribing() {
        Atom<uint> marks = Atom(0u);
        ReadModel<int> model = new(HostEvent.Of(marks), doc =>
            from count in IO.lift(() => doc.Objects.Count)
            from added in when(count is 0, IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                .Bind(_ => marks.SwapIO(_ => doc.RuntimeSerialNumber)).Map(unit)).As()
            select count);

        (int expected, int visible) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            model.In(doc).Map(live => (doc.Objects.Count, live.Value)))));
        Assert.Equal(1, expected);
        Assert.Equal(expected, visible);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task OnlyVisibleReadersShareOneRefreshPerTurnForTheirDocument() {
        Atom<uint> marks = Atom(0u);
        Atom<int> reads = Atom(0);
        ReadModel<int> model = new(HostEvent.Of(marks), doc => reads.SwapIO(static n => n + 1).Map(_ => doc.Objects.Count));
        (int foreign, int refreshed, int hidden, int reopened, int total) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from first in Scopes.Owned(model.In(doc))
            from second in Scopes.Owned(model.In(doc))
            from dropped in first.Release
            from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from other in marks.SwapIO(_ => doc.RuntimeSerialNumber + 1)
            from ignored in MainLoop.Turn
            let prior = second.Value.Value
            from burst in IO.lift(() => Seq(doc.RuntimeSerialNumber, other, doc.RuntimeSerialNumber).Iter(id => marks.Swap(_ => id))).OnMainThread
            from coalesced in MainLoop.Turn
            let changed = second.Value.Value
            from closed in second.Release
            from another in IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 2, 3))).OnMainThread
            from posted in marks.SwapIO(_ => doc.RuntimeSerialNumber)
            from deferred in MainLoop.Turn
            let retained = second.Value.Value
            from next in model.In(doc)
            select (prior, changed, retained, next.Value, reads.Value))));
        Assert.Equal((0, 1, 1, 2, 3), (foreign, refreshed, hidden, reopened, total));
    }

    [Fact(Timeout = 30000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ASlowReadOnReopeningCannotOverwriteANewerChange() {
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource release = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Atom<uint> marks = Atom(0u);
        ReadModel<int> model = new(HostEvent.Of(marks), doc =>
            from count in IO.lift(() => doc.Objects.Count)
            from waited in when(count is 1, IO.liftVAsync(async scope => {
                entered.TrySetResult();
                await release.Task.WaitAsync(scope.Token).ConfigureAwait(false);
                return unit;
            })).As()
            select count);

        int visible = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from initial in model.In(doc).Bracket()
            from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from pending in Session.Detached(model.In(doc).Map(static live => live.Value).Bracket())
            from started in IO.liftVAsync(async scope => {
                await entered.Task.WaitAsync(scope.Token).ConfigureAwait(false);
                return unit;
            })
            from next in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5))).OnMainThread
            from posted in marks.SwapIO(_ => doc.RuntimeSerialNumber).OnMainThread
            from delivered in MainLoop.Turn
            from finished in IO.lift(release.SetResult)
            from value in IO.liftVAsync(scope => new ValueTask<Fin<int>>(RhinoProcess.WaitForAsync(pending, nameof(pending), TimeSpan.FromSeconds(10), scope.Token)))
            select value.ThrowIfFail()))).WaitAsync(TestContext.Current.CancellationToken);
        Assert.Equal(2, visible);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AFailedRefreshKeepsTheLastPublishedValueUntilTheNextReadableChange() {
        Atom<uint> marks = Atom(0u);
        Atom<Seq<Transition<int>>> changes = Atom(Seq<Transition<int>>());
        ReadModel<int> model = new(HostEvent.Of(marks), doc =>
            IO.lift(() => parseInt(doc.Strings.GetValue("Depth")).ToFin(Fault.Of(RhinoReason.Unreadable, "Depth"))));

        await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from seeded in IO.lift(() => doc.Strings.SetString("Depth", "3"))
            from subscribed in model.Changed(doc).Subscribe(change => changes.Swap(rows => rows.Add(change)))
            from broken in IO.lift(() => doc.Strings.SetString("Depth", "?"))
            from posted in marks.SwapIO(_ => doc.RuntimeSerialNumber)
            from failed in MainLoop.Turn
            from reset in marks.SwapIO(static _ => 0u)
            from corrected in IO.lift(() => doc.Strings.SetString("Depth", "17")).OnMainThread
            from next in marks.SwapIO(_ => doc.RuntimeSerialNumber).OnMainThread
            from delivered in MainLoop.Turn
            select unit)));

        Assert.Equal(new Transition<int>(3, 17), Assert.Single(changes.Value));
    }
}
