using CsCheck;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

public sealed class ReadModelTests(Fixtures fixtures) {
    [Fact]
    public Task DistinctDeliversTheFirstEventOfEachRunWithinItsOwnKeyUntilRelease()
        => Gen.Int[0, 3].Select(Gen.Int[0, 2]).Array[1, 48].SampleAsync(static async rows => {
            var events = rows.Select(static (row, index) => (Key: row.Item1, Mark: row.Item2, Index: index)).ToArray();
            Atom<(int Key, int Mark, int Index)> input = Atom((-1, -1, -1));
            Atom<Seq<int>> delivered = Atom(Seq<int>());
            await RhinoHost.RunAsync(HostEvent.Of(input)
                .Distinct(static row => row.Key, static row => row.Mark)
                .Subscribe(row => delivered.Swap(prior => prior.Add(row.Index)))
                .Bind(_ => IO.lift(() => toSeq(events).Iter(row => input.Swap(_ => row)))).Bracket());

            input.Swap(static _ => (-1, -1, -1));
            var runs = events.GroupBy(static row => row.Key).SelectMany(static group =>
                group.Take(1).Concat(group.Zip(group.Skip(1)).Where(static pair => pair.First.Mark != pair.Second.Mark).Select(static pair => pair.Second)));
            Assert.Equal(runs.Select(static row => row.Index).Order(), delivered.Value.AsEnumerable());
        });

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
            from first in Products.Owned(model.In(doc))
            from second in Products.Owned(model.In(doc))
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
            select value.ThrowIfFail())));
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

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AUserTextChangeReportsTheEditedDocumentAndKey() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        string key = nameof(AUserTextChangeReportsTheEditedDocumentAndKey);
        uint serial = doc.RuntimeSerialNumber;
        (uint document, string changed) = await RhinoHost.RunAsync(RhinoHost.Observed(
            DocumentEvents.UserTextChanged.In(doc).Choose(static args => Some((args.Document.RuntimeSerialNumber, args.Key))),
            IO.lift(() => doc.Strings.SetString(key, "1")).Map(unit), TimeSpan.FromSeconds(10)));
        Assert.Equal((serial, key), (document, changed));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AReleasedSubscriptionCannotDeliverAnAlreadyPostedReaction() {
        Atom<int> input = Atom(0);
        Atom<Seq<int>> received = Atom(Seq<int>());
        await RhinoHost.RunAsync(RhinoHost.Bound(
            from held in Products.Owned(HostEvent.Of(input).Within(value => received.SwapIO(rows => rows.Add(value)).Map(unit), Delivery.Posted))
            from first in input.SwapIO(static _ => 1)
            from delivered in MainLoop.Turn
            from queued in (input.SwapIO(static _ => 2).Map(unit) >> held.Release).OnMainThread
            from drained in MainLoop.Turn
            select unit));
        Assert.Equal(1, Assert.Single(received.Value));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task OneMailboxTurnKeepsTheLatestValueForEachKey() {
        TaskCompletionSource<HashMap<int, int>> drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
        HashMap<int, int> batch = await RhinoHost.RunAsync(RhinoHost.Bound(
            from post in MainLoop.Mailbox<int, int>(rows => IO.lift(() => drained.SetResult(rows)))
            from messages in post(1, 2) >> post(2, 3) >> post(1, 5)
            from result in Session.Waited(token => RhinoProcess.WaitForAsync(drained.Task, nameof(drained), TimeSpan.FromSeconds(10), token))
            select result));
        Assert.Equal(HashMap((1, 5), (2, 3)), batch);
    }

    [Fact]
    public async Task ACallbackThatFailsToFinishCannotReportItselfHandled() {
        NamedCallback name = new(Guid.NewGuid().ToString());
        Error refusal = Error.New(nameof(ACallbackThatFailsToFinishCannotReportItselfHandled));
        Fin<Unit> result = await RhinoHost.RunAsync(RhinoHost.Bound(
            from registered in name.Register(_ => IO.fail<Unit>(refusal))
            from called in name.Call(static _ => { }, NamedCallback.Handled).Try().Run().As()
            select called));
        Assert.Equal(name.Name, Assert.IsType<string>(Expect.FailedReason(result, RhinoReason.Missing).Subject));
    }

    [Fact]
    public async Task ReleasingASupersededCallbackLeavesItsSuccessorCallable() {
        NamedCallback name = new(Guid.NewGuid().ToString());
        bool live = await RhinoHost.RunAsync(RhinoHost.Bound(
            from cleanup in Products.Released(() => HostUtils.RemoveNamedCallback(name.Name))
            from first in Products.Owned(name.Register(static _ => unitIO))
            from removed in IO.lift(() => HostUtils.RemoveNamedCallback(name.Name))
            from replaced in IO.lift(() => HostUtils.RegisterNamedCallback(name.Name, static (_, args) => args.Set("successor", true)))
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
            from cleanup in Products.Released(() => HostUtils.RemoveNamedCallback(name.Name))
            from claimed in IO.lift(() => HostUtils.RegisterNamedCallback(name.Name, static (_, args) => args.Set("owner", true)))
            from result in name.Register(static _ => unitIO).Bracket().Try().Run().As()
            from args in use(static () => new NamedParametersEventArgs())
            from called in IO.lift(() => HostUtils.ExecuteNamedCallback(name.Name, args))
            select (result, called && args.TryGetBool("owner", out bool owner) && owner)));
        Expect.FailedReason(attempt, RhinoReason.Taken);
        Assert.True(original);
    }
}
