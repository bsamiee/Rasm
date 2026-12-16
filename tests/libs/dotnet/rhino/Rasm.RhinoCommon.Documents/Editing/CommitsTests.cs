using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Editing;

public sealed class CommitsTests {
    [Fact]
    public async Task AJoinedCommitLeavesTheCallersRecordOpenAndAllThreeWritesUndoTogether() {
        (uint serial, Option<uint> joined, string name, uint open, Guid[] present, Guid[] restored) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from begun in IO.lift(() => doc.BeginUndoRecord("Outer"))
                from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                from middle in Commits.Commit(doc, "Inner", IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 0, 0))))
                let open = doc.CurrentUndoRecordSerialNumber
                from last in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 0, 0)))
                from ended in Products.Accepted(() => doc.EndUndoRecord(begun))
                let name = Assert.Single(doc.GetUndoRecords()).Description
                let ids = new[] { first, middle.Value, last }
                let present = ids.Select(id => doc.Objects.FindId(id).Id).ToArray()
                from undone in Products.Accepted(doc.Undo)
                select (begun, middle.Record, name, open, present, ids.Where(id => doc.Objects.FindId(id) is not null).ToArray())));

        Assert.Equal((serial, "Outer", Option<uint>.None), (open, name, joined));
        Assert.Distinct(present);
        Assert.Empty(restored);
    }

    [Fact]
    public async Task AFailedJoinedEditLeavesRollbackToTheOuterOwner() {
        Error failure = Error.New(nameof(AFailedJoinedEditLeavesRollbackToTheOuterOwner));
        (uint record, uint current, Fin<Committed<Unit>> result, int pending, int remaining) =
            await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from record in IO.lift(() => doc.BeginUndoRecord("Survey"))
                from attempt in Commits.Commit(doc, "Add mark", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                    .Bind(_ => IO.fail<Unit>(failure))).Try().Run().As()
                let current = doc.CurrentUndoRecordSerialNumber
                let pending = doc.Objects.Count
                from ended in Products.Accepted(() => doc.EndUndoRecord(record))
                from undone in Products.Accepted(doc.Undo)
                select (record, current, attempt, pending, doc.Objects.Count)));

        Assert.Same(failure, result.RequireFailure());
        Assert.Equal((record, 1, 0), (current, pending, remaining));
    }

    [Fact]
    public async Task PurgingRedoDropsOnlyRevertedEditsAndPreservesTheLastUndo() {
        await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from retained in Commits.Commit(doc, "Keep", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
            from dropped in Commits.Commit(doc, "Discard", IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 0, 0))), new Redraw.Silent())
            from reverted in Products.Accepted(doc.Undo)
            from cleared in UndoRecords.Purge(doc, new UndoPurge.Redo())
            from observed in IO.lift(() => {
                Assert.Equal(1, cleared.Removed);
                Assert.True(cleared.Remaining.IsNone);
                Assert.Empty(doc.GetRedoRecords());
                Assert.Equal(retained.Value, Assert.Single(doc.Objects).Id);
            })
            from undone in Products.Accepted(doc.Undo)
            from absent in IO.lift(() => Assert.Empty(doc.Objects))
            select unit));
    }

    [Fact]
    public async Task AnEmptyCommitCannotClaimThePreviousUndoRecord() {
        (Option<uint> empty, uint previous, uint remaining) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from first in Commits.Commit(doc, "Point", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
            from empty in Commits.Commit(doc, "Nothing", unitIO, new Redraw.Silent())
            select (empty.Record, Assert.Single(first.Record.ToSeq()), Assert.Single(doc.GetUndoRecords()).SerialNumber)));

        Assert.Equal(Option<uint>.None, empty);
        Assert.Equal(previous, remaining);
    }

    [Fact]
    public Task CancellationRollsBackTheOwnedUndoRecordAndRestoresRedraw()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            (from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
             from enabled in IO.lift(() => doc.Views.EnableRedraw(enable: true, redrawDocument: false, redrawLayers: false))
             from scope in use(() => EnvIO.New(token: source.Token))
             from failure in IO.liftAsync(() => Session.StartAsync(Commits.Commit(doc, "Canceled",
                 Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("A")), []) >> RhinoHost.CancelBeforeResume(source),
                 new Redraw.Suppressed(Deferred: false, RepaintLayers: false)).Scoped(Some(scope))))
             from checkedState in IO.lift(() => {
                 Assert.True(failure.RequireFailure().Single<Error>().Is(Errors.Cancelled));
                 Assert.Null(doc.Layers.FindName("A"));
                 Assert.Equal(0u, doc.CurrentUndoRecordSerialNumber);
                 Assert.Empty(doc.GetUndoRecords());
                 Assert.Empty(doc.GetRedoRecords());
                 Assert.True(doc.Views.RedrawEnabled);
             })
             select unit).Bracket()));

    [Fact]
    public Task CommitInADocumentWithUndoRecordingOffFailsAsUnavailableBeforeWriting()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from disabled in IO.lift(() => { doc.UndoRecordingEnabled = false; })
            from result in Commits.Commit(doc, "Add layer", Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("A")), []), new Redraw.Silent()).Try().Run().As()
            from verified in IO.lift(() => {
                Expect.FailedReason(result, RhinoReason.Unavailable);
                Assert.Null(doc.Layers.FindName("A"));
            })
            select unit));

    [Fact]
    public Task UndoThroughASerialRewindsExactlyTheRequestedSuffixIncludingCustomWrites()
        => (from count in Gen.Int[3, 9]
            from cut in Gen.Int[1, count - 2]
            select (count, cut)).SampleAsync(static async sample => {
                (int afterUndo, int afterRedo, uint[] kept, uint[] serials) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                    from value in atomIO(0)
                    from records in toSeq(Enumerable.Range(1, sample.count)).MapM(next =>
                        Commits.Commit(doc, "Revise", UndoRecords.Write(doc, "Revision", value.ValueIO, changed => writeIO(value, changed).Map(unit), next), new Redraw.Silent()))
                    let serials = doc.GetUndoRecords().Select(static record => record.SerialNumber).Reverse().ToArray()
                    from undone in UndoRecords.Undo(doc, serials[sample.cut])
                    let prior = value.Value
                    let kept = doc.GetUndoRecords().Select(static row => row.SerialNumber).ToArray()
                    from redone in UndoRecords.Redo(doc, doc.GetRedoRecords()[^1].SerialNumber)
                    select (prior, value.Value, kept, serials)));

                Assert.Equal(sample.count, serials.Length);
            Assert.Equal((sample.cut, sample.count), (afterUndo, afterRedo));
                Assert.Equal(serials.Take(sample.cut).Reverse(), kept);
            });

    [Fact]
    public async Task AnUnknownUndoBoundaryDoesNotConsumeAnyHistory() {
        (Fin<Unit> result, Guid placed, Guid kept, bool canUndo) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from placed in Commits.Commit(doc, "Point", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
            from attempt in UndoRecords.Undo(doc, uint.MaxValue).Try().Run().As()
            let kept = doc.Objects.FindId(placed.Value).Id
            select (attempt, placed.Value, kept, doc.Undo())));

        Expect.FailedReason(result, RhinoReason.Missing);
        Assert.Equal(placed, kept);
        Assert.True(canUndo);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AFailedDrawRestoresTheCallersRedrawPolicy(bool enabled) {
        Error refusal = Error.New("No contour");
        (Fin<Unit> result, bool after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from setup in IO.lift(() => doc.Views.EnableRedraw(enabled, redrawDocument: false, redrawLayers: false))
            from result in Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false),
                IO.lift(() => Assert.False(doc.Views.RedrawEnabled)) >> IO.fail<Unit>(refusal)).Try().Run().As()
            select (result, doc.Views.RedrawEnabled)));

        Assert.Same(refusal, result.RequireFailure());
        Assert.Equal(enabled, after);
    }
}
