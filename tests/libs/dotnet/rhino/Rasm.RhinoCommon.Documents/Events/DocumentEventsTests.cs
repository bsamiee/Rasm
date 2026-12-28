using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentEventsTests {
    [Fact]
    public async Task AnObjectReportedByAnEventStaysReadableAfterItIsPurged()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            (from reported in IO.lift(static () => Atom(Seq<ObjectTableChange>()))
             from added in DocumentEvents.ObjectAdded.In(doc).Subscribe(change => ignore(reported.Swap(held => held.Add(change))))
             from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
             let serial = doc.Objects.FindId(point).RuntimeSerialNumber
             from purged in Calls.Accepted(() => doc.Objects.Purge(serial))
             from observed in IO.lift(() => {
                 ObjectTableChange change = Assert.Single(reported.Value);
                 Assert.Equal((Some(doc.RuntimeSerialNumber), new ObjectRevision(point, serial)), (change.Document, change.Revision));
                 Assert.Null(change.TheObject?.Geometry);
             })
             select unit).Bracket()));

    [Fact]
    public async Task APairFinishesWhateverElseHappensAndItsDocumentsCloseForgetsIt() {
        Atom<Seq<uint>> finished = Atom(Seq<uint>());
        Atom<Option<Action<(int Key, uint Value)>>> open = Atom(Option<Action<(int Key, uint Value)>>.None);
        Atom<Option<Action<int>>> close = Atom(Option<Action<int>>.None);
        HostEvent<uint> pairs = DocumentEvents.Paired(
            new HostEvent<(int Key, uint Value)>(nameof(open), deliver => IO.lift(() => ignore(open.Swap(_ => Some(deliver))))),
            new HostEvent<int>(nameof(close), deliver => IO.lift(() => ignore(close.Swap(_ => Some(deliver))))),
            static document => Some(document), nameof(pairs));
        (uint kept, uint gone) = await RhinoHost.RunAsync(RhinoHost.Headless(first =>
            (from subscribed in pairs.Subscribe(document => ignore(finished.Swap(held => held.Add(document))))
             let kept = first.RuntimeSerialNumber
             from raised in IO.liftAsync(() => Task.Run(() => open.Value.Iter(raise => raise((1, kept)))))
             from gone in RhinoHost.Headless(second => IO.lift(() => {
                 uint serial = second.RuntimeSerialNumber;
                 open.Value.Iter(raise => raise((2, serial)));
                 return serial;
             }))
             from settled in IO.lift(() => close.Value.Iter(raise => {
                 raise(1);
                 raise(2);
                 raise(1);
             }))
             select (kept, gone)).Bracket()));
        Assert.NotEqual(kept, gone);
        Assert.Equal(Seq(kept), finished.Value);
    }
}
