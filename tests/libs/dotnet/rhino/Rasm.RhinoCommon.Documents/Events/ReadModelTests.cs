using Microsoft.Extensions.Logging.Abstractions;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ReadModelTests {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AChangeDuringTheInitialReadCannotFallBetweenReadingAndSubscribing() {
        Atom<uint> marks = Atom(0u);
        ReadModel<int> model = new(HostEvent.Of(marks), doc =>
            from count in IO.lift(() => doc.Objects.Count)
            from added in when(count is 0, IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                .Bind(_ => marks.SwapIO(_ => doc.RuntimeSerialNumber)).Map(unit)).As()
            select count);

        (int expected, Option<int> visible) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            model.In(doc).Map(live => (doc.Objects.Count, live.Value)))));
        Assert.Equal(1, expected);
        Assert.Equal(Some(expected), visible);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task OnlyVisibleReadersShareOneRefreshPerTurnForTheirDocument() {
        Atom<uint> marks = Atom(0u);
        Atom<int> reads = Atom(0);
        ReadModel<int> model = new(HostEvent.Of(marks), doc => reads.SwapIO(static n => n + 1).Map(_ => doc.Objects.Count));
        (Option<int> foreign, Option<int> refreshed, Option<int> hidden, Option<int> reopened, int total) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from first in Scopes.Owned(model.In(doc))
            from second in Scopes.Owned(model.In(doc))
            from dropped in first.Release
            from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from other in marks.SwapIO(_ => doc.RuntimeSerialNumber + 1)
            from ignored in MainLoop.Turn
            let prior = second.Value.Value
            from burst in Seq(doc.RuntimeSerialNumber, other, doc.RuntimeSerialNumber).MapM(id => marks.SwapIO(_ => id)).OnMainThread
            from coalesced in MainLoop.Turn
            let changed = second.Value.Value
            from closed in second.Release
            from another in IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 2, 3))).OnMainThread
            from posted in marks.SwapIO(_ => doc.RuntimeSerialNumber)
            from deferred in MainLoop.Turn
            let retained = second.Value.Value
            from next in model.In(doc)
            select (prior, changed, retained, next.Value, reads.Value))));
        Assert.Equal((Some(0), Some(1), Some(1), Some(2), 3), (foreign, refreshed, hidden, reopened, total));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AReopeningReadCannotOverwriteTheRefreshDeliveredBeforeItReturns() {
        Atom<uint> marks = Atom(0u);
        Atom<int> reads = Atom(0);
        ReadModel<int> model = new(HostEvent.Of(marks), doc =>
            from ordinal in reads.SwapIO(static value => value + 1)
            from nested in when(ordinal is 2, marks.SwapIO(_ => doc.RuntimeSerialNumber).Map(unit) >> MainLoop.Turn).As()
            select ordinal);

        Option<int> visible = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from initial in model.In(doc).Bracket()
            from reopened in model.In(doc)
            select reopened.Value)));
        Assert.Equal((3, Some(3)), (reads.Value, visible));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ACaughtInitialReadFailureLeavesNoWatcherInTheOpenScope() {
        Atom<int> listeners = Atom(0);
        HostEvent<uint> marks = HostEvent.Of<uint>(_ => listeners.Swap(static n => n + 1), _ => listeners.Swap(static n => n - 1));
        Error failure = Error.New(nameof(ACaughtInitialReadFailureLeavesNoWatcherInTheOpenScope));
        ReadModel<int> model = new(marks, _ => IO.fail<int>(failure));
        (Fin<LiveModel<int>> result, int remaining) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from attempted in model.In(doc).Try().Run().As()
            select (attempted, listeners.Value))));
        Assert.Same(failure, result.RequireFailure());
        Assert.Equal(0, remaining);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AReaderKeepsRefreshingAfterTheSessionThatReadFirstCloses() {
        Atom<uint> marks = Atom(0u);
        ReadModel<int> model = new(HostEvent.Of(marks), static doc => IO.lift(() => doc.Objects.Count));
        Option<int> visible = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from scope in IO.env
            from owner in IO.lift(static () => Session.Current)
            from live in Session.Use(Guid.NewGuid(), typeof(Enumerable).Assembly, NullLogger.Instance,
                model.In(doc).Scoped() >> Session.With(Some(owner), model.In(doc)).Scoped(Some(scope)))
            from added in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)).OnMainThread
            from marked in marks.SwapIO(_ => doc.RuntimeSerialNumber).OnMainThread
            from refreshed in MainLoop.Turn
            select live.Value)));
        Assert.Equal(Some(1), visible);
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
