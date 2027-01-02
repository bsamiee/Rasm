using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Xunit;
#if !WINDOWS
using System.Runtime.Versioning;
using AppKit;
using CoreFoundation;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents;
#endif

namespace Rasm.RhinoCommon.Tests.Documents.Events;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentEventsTests(Fixtures fixtures) {
    [Fact(Timeout = 30000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public Task AWindowReportsBothSettingAndClearingItsModifiedFlag()
        => RhinoHost.InDocumentAsync(fixtures, Modified).WaitAsync(TestContext.Current.CancellationToken);

#if !WINDOWS
    [Fact(Timeout = 30000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public unsafe Task PostedNativeChangesKeepBothEdgesOfOneTurnAndIgnoreTheHeadlessDocument()
        => RhinoHost.InDocumentAsync(fixtures, static viewed => RhinoHost.Headless(other => {
            static IO<Unit> Drain() => Session.Waited(static token => {
                TaskCompletionSource drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
                DispatchQueue.MainQueue.DispatchAsync(drained.SetResult);
                return drained.Task.WaitAsync(token).ToUnit();
            });

            static IO<Atom<Seq<(uint Serial, bool Modified)>>> Watch(uint serial)
                => from events in atomIO(Seq<(uint Serial, bool Modified)>())
                   from registered in NativeEvents.Watched(nameof(PostedNativeChangesKeepBothEdgesOfOneTurnAndIgnoreTheHeadlessDocument),
                       rhino_event_flags.modified_changed, HeadlessSources.None, Some(serial), rhino_event_delivery.posted, raised => {
                           Assert.Equal(rhino_event_flags.modified_changed, raised->kind);
                           Assert.Equal(rhino_event_data_kind.document, raised->data_kind);
                           _ = events.Swap(prior => prior.Add((raised->document, raised->data.document.modified)));
                           return rhino_status.done;
                       })
                   select events;

            static void Add(RhinoDoc doc, Point3d at) {
                doc.UndoRecordingEnabled = true;
                uint record = doc.BeginUndoRecord(nameof(Add));
                try {
                    Assert.NotEqual(0U, record);
                    Assert.NotEqual(Guid.Empty, doc.Objects.AddPoint(at));
                } finally {
                    Assert.True(doc.EndUndoRecord(record));
                }
            }

            return from ready in Drain()
                   let serial = viewed.RuntimeSerialNumber
                   from posted in Watch(serial)
                   from isolated in Watch(other.RuntimeSerialNumber)
                   from edited in IO.lift(() => {
                       Assert.False(viewed.IsHeadless);
                       Assert.True(other.IsHeadless);
                       Assert.NotEqual(serial, other.RuntimeSerialNumber);
                       NSDocument window = Assert.Single(DocumentSource.AppKitDocument(viewed).ToSeq());
                       Assert.False(window.IsDocumentEdited);
                       Assert.False(viewed.Modified);
                       Add(other, Point3d.Origin);
                       Assert.False(other.Modified);
                       Seq(Point3d.Origin, new Point3d(3, 5, 7)).Iter(at => {
                           Add(viewed, at);
                           window.UpdateChangeCount(NSDocumentChangeType.Done);
                           Assert.True(window.IsDocumentEdited);
                           Assert.True(viewed.Modified);
                       });
                       window.UpdateChangeCount(NSDocumentChangeType.Cleared);
                       Assert.False(window.IsDocumentEdited);
                       Assert.False(viewed.Modified);
                       Assert.Empty(posted.Value);
                   }).OnMainThread
                   from drained in Drain()
                   from verified in IO.lift(() => {
                       Assert.Empty(isolated.Value);
                       Assert.Equal(Seq((serial, true), (serial, false)), posted.Value);
                   })
                   select unit;
        }), RhinoProcess.Native).WaitAsync(TestContext.Current.CancellationToken);

    [Fact(Timeout = 30000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public Task NativeModifiedChangesBelongToTheViewedDocumentAndExcludeHeadlessEdits()
        => RhinoHost.InDocumentAsync(fixtures, static viewed => RhinoHost.Headless(other =>
            from raised in atomIO(Seq<(uint DocumentSerialNumber, bool Modified)>())
            from listening in DocumentEvents.ModifiedChanged.In(other).Subscribe(change => raised.Swap(held => held.Add(change)))
            from added in Commits.Write(other, IO.lift(() => other.Objects.AddPoint(Point3d.Origin)))
            from changes in Modified(viewed)
            from drained in MainLoop.Turn
            from isolated in IO.lift(() => {
                Assert.True(other.IsHeadless);
                Assert.NotEqual(viewed.RuntimeSerialNumber, other.RuntimeSerialNumber);
                Assert.IsType<PointObject>(other.Objects.FindId(added));
                Assert.False(other.Modified);
                Assert.Empty(raised.Value);
            }).OnMainThread
            select unit), RhinoProcess.Native).WaitAsync(TestContext.Current.CancellationToken);
#endif

    private static IO<Unit> Modified(RhinoDoc doc)
        => from ready in IO.lift(() => {
            doc.UndoRecordingEnabled = true;
            doc.Modified = false;
        })
           let serial = doc.RuntimeSerialNumber
           let changes = DocumentEvents.ModifiedChanged.In(doc)
           from dirty in RhinoHost.Observed(changes, Commits.Write(doc, Calls.Accepted(() => doc.Objects.AddPoint(Point3d.Origin) != Guid.Empty)))
           from changed in IO.lift(() => Assert.True(doc.Modified)).OnMainThread
           from clean in RhinoHost.Observed(changes, IO.lift(() => { doc.Modified = false; }))
           from reported in IO.lift(() => {
               Assert.False(doc.Modified);
               Assert.Equal(((serial, true), (serial, false)), (dirty, clean));
           }).OnMainThread
           select unit;

    [Fact]
    public async Task AnObjectWatcherHearsOnlyItsDocumentAndReleasingItLeavesTheOtherWatcherLive() {
        Atom<Seq<Guid>> first = Atom(Seq<Guid>());
        Atom<Seq<Guid>> second = Atom(Seq<Guid>());
        IO<(Guid Left, Guid Right)> Both(RhinoDoc one, RhinoDoc two)
            => from subscribed in DocumentEvents.ObjectAdded.In(one).Subscribe(change => first.Swap(ids => ids.Add(change.ObjectId)))
               from left in IO.lift(() => one.Objects.AddPoint(Point3d.Origin))
               from right in IO.lift(() => two.Objects.AddPoint(Point3d.Origin))
               select (left, right);

        (Guid left, Guid right, Guid later) = await RhinoHost.RunAsync(RhinoHost.Headless(one => RhinoHost.Headless(two =>
            from listening in DocumentEvents.ObjectAdded.In(two).Subscribe(change => second.Swap(ids => ids.Add(change.ObjectId)))
            from pair in Both(one, two).Bracket()
            from ignored in Calls.Accepted(() => one.Objects.AddPoint(new Point3d(1, 2, 3)) != Guid.Empty)
            from later in IO.lift(() => two.Objects.AddPoint(new Point3d(3, 5, 7)))
            select (pair.Left, pair.Right, later))));

        Assert.Equal(Seq(left), first.Value);
        Assert.Equal(Seq(right, later), second.Value);
    }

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
