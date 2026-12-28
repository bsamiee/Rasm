using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentEventsTests {
    [Fact]
    public async Task ReportedObjectsKeepTheirIdentityAfterTheyArePurged()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            (from added in IO.lift(static () => Atom(Seq<ObjectTableChange>()))
             from replaced in IO.lift(static () => Atom(Seq<ObjectReplacement>()))
             from additions in DocumentEvents.ObjectAdded.WithHeadless().Subscribe(change => ignore(added.Swap(held => held.Add(change))))
             from replacements in DocumentEvents.ObjectReplacing.WithHeadless().Subscribe(change => ignore(replaced.Swap(held => held.Add(change))))
             from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
             let first = doc.Objects.FindId(point).RuntimeSerialNumber
             from moved in Calls.Accepted(() => doc.Objects.Replace(point, new Point3d(1, 0, 0)))
             let second = doc.Objects.FindId(point).RuntimeSerialNumber
             from purged in Calls.Accepted(() => doc.Objects.Purge(second) && doc.Objects.Purge(first))
             from observed in IO.lift(() => {
                 Assert.Contains(new ObjectRevision(point, first), added.Value.Map(static change => change.Revision));
                 ObjectReplacement change = Assert.Single(replaced.Value);
                 Assert.Equal((doc.RuntimeSerialNumber, first, second), (change.DocumentSerialNumber, change.Deleted.RuntimeSerialNumber, change.Added.RuntimeSerialNumber));
                 Assert.Null(change.OldRhinoObject);
                 Assert.Null(change.NewRhinoObject);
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

    [Fact]
    public async Task AnUndoIsReportedForTheDocumentItStepsAndForNoOther() {
        Atom<Seq<uint>> stepped = Atom(Seq<uint>());
        uint edited = await RhinoHost.RunAsync(RhinoHost.Headless(first => RhinoHost.Headless(_ =>
            (from subscribed in DocumentEvents.UndoRedone.Subscribe(change => Conversions.Present(change.Stepped, change.DocumentSerialNumber)
                 .Iter(serial => ignore(stepped.Swap(held => held.Add(serial)))))
             from placed in Commits.Commit(first, "Point", IO.lift(() => first.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
             from undone in UndoRecords.Move(first, -1)
             select first.RuntimeSerialNumber).Bracket())));
        Assert.Equal(Seq(edited), stepped.Value);
    }
}
