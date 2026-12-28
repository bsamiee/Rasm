using Rhino.DocObjects;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Events;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentEventsTests {
    [Fact]
    public async Task ReportedObjectsKeepTheirIdentityAfterTheyArePurged()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            (from added in atomIO(Seq<ObjectTableChange>())
             from replaced in atomIO(Seq<ObjectReplacement>())
             from additions in DocumentEvents.ObjectAdded.WithHeadless().Subscribe(change => added.Swap(held => held.Add(change)))
             from replacements in DocumentEvents.ObjectReplacing.WithHeadless().Subscribe(change => replaced.Swap(held => held.Add(change)))
             from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
             let first = Assert.IsType<RhinoObject>(doc.Objects.FindId(point), exactMatch: false).RuntimeSerialNumber
             from moved in Calls.Accepted(() => doc.Objects.Replace(point, new Point3d(1, 0, 0)))
             let second = Assert.IsType<RhinoObject>(doc.Objects.FindId(point), exactMatch: false).RuntimeSerialNumber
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
        Atom<(int Key, uint Value)> opened = Atom((0, 0u));
        Atom<int> closed = Atom(0);
        Atom<Seq<uint>> finished = Atom(Seq<uint>());
        HostEvent<uint> pairs = DocumentEvents.Paired(HostEvent.Of(opened), HostEvent.Of(closed), static document => Some(document), nameof(pairs));
        uint open = await RhinoHost.RunAsync(RhinoHost.Headless(first =>
            (from subscribed in pairs.Subscribe(document => finished.Swap(held => held.Add(document)))
             let kept = first.RuntimeSerialNumber
             from raised in IO.liftAsync(() => Task.Run(() => opened.Swap(_ => (1, kept)), TestContext.Current.CancellationToken))
             from edited in Commits.Commit(first, "Point", IO.lift(() => first.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
             from gone in RhinoHost.Headless(second => opened.SwapIO(_ => (2, second.RuntimeSerialNumber)))
             from settled in Seq(1, 2, 1).MapM(key => closed.SwapIO(_ => key))
             select kept).Bracket()));
        Assert.Equal(Seq(open), finished.Value);
    }

    [Fact]
    public async Task AnUndoIsReportedForTheDocumentItStepsAndForNoOther() {
        Atom<Seq<uint>> stepped = Atom(Seq<uint>());
        uint edited = await RhinoHost.RunAsync(RhinoHost.Headless(first => RhinoHost.Headless(_ =>
            (from subscribed in DocumentEvents.UndoRedone.Subscribe(change => Conversions.Present(change.Stepped, change.DocumentSerialNumber)
                 .Iter(serial => stepped.Swap(held => held.Add(serial))))
             from placed in Commits.Commit(first, "Point", IO.lift(() => first.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
             from undone in UndoRecords.Move(first, -1)
             select first.RuntimeSerialNumber).Bracket())));
        Assert.Equal(Seq(edited), stepped.Value);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ClosingADocumentEndsWhatFollowsItAndNothingThatFollowsAnother() {
        Atom<Seq<uint>> ended = Atom(Seq<uint>());
        (uint open, uint closed, Seq<uint> atClose) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(kept =>
            from scope in IO.env
            from held in Following(kept)
            from closing in RhinoHost.Headless(doc => Following(doc).Scoped(Some(scope)).Map(_ => doc.RuntimeSerialNumber))
            let first = ended.Value
            from released in held.Release
            select (kept.RuntimeSerialNumber, closing, first))));

        Assert.Equal(Seq(closed), atClose);
        Assert.Equal(Seq(closed, open), ended.Value);

        IO<Owned<Unit>> Following(RhinoDoc doc) {
            uint serial = doc.RuntimeSerialNumber;
            return doc.Follow(Scopes.Released(() => ended.Swap(rows => rows.Add(serial))));
        }
    }

    [Fact(Timeout = 30000)]
    public async Task ACallerWhoCancelsWorkOnAnOpenDocumentIsNotToldThatItClosed() {
        Fin<Unit> outcome = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from work in Scopes.Owned(unitIO)
            from cancelled in IO.lift(() => work.Scope.Source.Cancel())
            from result in doc.WhileOpen(IO.liftAsync(static environment => Task.Delay(Timeout.InfiniteTimeSpan, TimeProvider.System, environment.Token).ToUnit()))
                .Scoped(Some(work.Scope)).Try().Run().As()
            select result)).WaitAsync(TestContext.Current.CancellationToken);
        Assert.True(outcome.RequireFailure().Is(Errors.Cancelled));
    }
}
