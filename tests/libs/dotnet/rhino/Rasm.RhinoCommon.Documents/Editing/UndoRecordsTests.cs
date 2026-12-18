using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Editing;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UndoRecordsTests {

    // --- [HISTORY_BOUNDARIES]

    [Fact]
    public Task AnUndoBoundaryRewindsExactlyTheRequestedSuffixOfCustomWrites()
        => (from count in Gen.Int[3, 9]
            from cut in Gen.Int[1, count - 2]
            select (count, cut)).SampleAsync(static async sample => {
                Atom<int> value = Atom(0);
                (int afterUndo, int afterRedo, uint[] kept, uint[] serials) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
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
            let kept = Assert.IsType<RhinoObject>(doc.Objects.FindId(placed.Value), exactMatch: false).Id
            select (attempt, placed.Value, kept, doc.Undo())));

        Expect.FailedReason(result, RhinoReason.Missing);
        Assert.Equal(placed, kept);
        Assert.True(canUndo);
    }

    // --- [PRUNING]

    [Fact]
    public async Task PurgingRedoDropsOnlyRevertedEditsAndPreservesTheLastUndo()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from retained in Commits.Commit(doc, "Keep", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
                from dropped in Commits.Commit(doc, "Discard", IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 0, 0))), new Redraw.Silent())
                from reverted in Calls.Accepted(doc.Undo)
                from cleared in UndoRecords.Purge(doc, new UndoPurge.Redo())
                from observed in IO.lift(() => {
                    Assert.Equal(1, cleared.Removed);
                    Assert.True(cleared.Remaining.IsNone);
                    Assert.Empty(doc.GetRedoRecords());
                    Assert.Equal(retained.Value, Assert.Single(doc.Objects).Id);
                })
                from undone in Calls.Accepted(doc.Undo)
                from absent in IO.lift(() => Assert.Empty(doc.Objects))
                select unit));
}
