using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Editing;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UndoRecordsTests {
    private sealed class Payload(Action released) : IDisposable {
        public void Dispose() => released();
    }

    private static IO<Unit> Revised(RhinoDoc doc, Atom<int> value, int next)
        => UndoRecords.Write(doc, "Revise", value.ValueIO, changed => writeIO(value, changed).Map(unit), next);

    // --- [STEPS]

    [Fact]
    public Task AnUndoBoundaryRewindsExactlyTheRequestedSuffixOfCustomWrites()
        => (from count in Gen.Int[3, 9]
            from cut in Gen.Int[1, count - 2]
            select (count, cut)).SampleAsync(static async sample => {
                Atom<int> value = Atom(0);
                ((int Distance, int Value) undone, (int Distance, int Value) redone, uint[] kept, uint[] serials) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                    from written in toSeq(Enumerable.Range(1, sample.count)).IterM(next => Revised(doc, value, next))
                    let serials = doc.GetUndoRecords().Select(static record => record.SerialNumber).Reverse().ToArray()
                    from back in UndoRecords.Move(doc, new Recording.Own(serials[sample.cut]))
                    let prior = value.Value
                    let kept = doc.GetUndoRecords().Select(static record => record.SerialNumber).ToArray()
                    from forward in UndoRecords.Move(doc, doc.GetRedoRecords()[^1])
                    select ((back, prior), (forward, value.Value), kept, serials)));

                Assert.Equal(sample.count, serials.Length);
                Assert.Equal(((sample.cut - sample.count, sample.cut), (sample.count - sample.cut, sample.count)), (undone, redone));
                Assert.Equal(serials.Take(sample.cut).Reverse(), kept);
            });

    [Fact]
    public async Task AnUnknownUndoBoundaryDoesNotConsumeAnyHistory() {
        (Fin<int> result, Guid placed, Guid kept, bool canUndo) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from placed in Commits.Commit(doc, "Point", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
            from attempt in UndoRecords.Move(doc, new Recording.Own(uint.MaxValue)).Try().Run().As()
            let kept = Assert.IsType<PointObject>(doc.Objects.FindId(placed)).Id
            select (attempt, placed, kept, doc.Undo())));

        Expect.FailedReason(result, RhinoReason.Missing);
        Assert.Equal(placed, kept);
        Assert.True(canUndo);
    }

    // --- [EVENTS]

    [Fact]
    public async Task ARefusedWriteInsideAnotherEditStaysOutOfItsUndoAndItsRedo() {
        Atom<int> value = Atom(2);
        (int kept, int undone, int redone) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from committed in Commits.Commit(doc, "Survey",
                from first in Revised(doc, value, 3)
                from refused in Commits.Commit(doc, "Finish", Revised(doc, value, 7) >> IO.fail<Unit>(Errors.Closed)).Try().Run().As()
                select unit, new Redraw.Silent())
            let kept = value.Value
            from back in UndoRecords.Move(doc, -1)
            let undone = value.Value
            from forward in UndoRecords.Move(doc, 1)
            select (kept, undone, value.Value)));

        Assert.Equal((3, 2, 3), (kept, undone, redone));
    }

    [Fact(Timeout = 30000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ClosingTheDocumentStopsARunningReplayBeforeItsPayloadIsReleased() {
        Atom<Seq<string>> ended = Atom(Seq<string>());
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from registered in UndoRecords.Register(doc, "Cast", Replay(), unitIO, Delivery.Started,
                Some<IDisposable>(new Payload(() => ignore(ended.Swap(static rows => rows.Add(nameof(Payload)))))))
            from back in UndoRecords.Move(doc, -1)
            from running in Session.Waited(token => entered.Task.WaitAsync(token).ToUnit())
            select unit)));

        Assert.Equal(Seq(nameof(Replay), nameof(Payload)), ended.Value);

        IO<Unit> Replay()
            => IO.liftAsync(async environment => {
                entered.SetResult();
                await Task.Delay(Timeout.InfiniteTimeSpan, environment.Token);
                return unit;
            }).Ensuring(ended.SwapIO(static rows => rows.Add(nameof(Replay))));
    }

    // --- [PURGES]

    [Fact]
    public async Task PurgingRedoDropsOnlyRevertedEditsWithTheirPayloadAndPreservesTheLastUndo() {
        Atom<int> released = Atom(0);
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from retained in Commits.Commit(doc, "Keep", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
            from dropped in Commits.Commit(doc, "Discard",
                from registered in UndoRecords.Register(doc, "Cast", unitIO, unitIO,
                    payload: Some<IDisposable>(new Payload(() => ignore(released.Swap(static count => count + 1)))))
                from point in IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 0, 0)))
                select point, new Redraw.Silent())
            from reverted in UndoRecords.Move(doc, -1)
            let before = released.Value
            let redo = doc.GetRedoRecords().Length
            from removed in UndoRecords.Purge(doc, new UndoPurge.Redo())
            from observed in IO.lift(() => {
                Assert.Equal((1, 1, 0, 1), (redo, removed, before, released.Value));
                Assert.Empty(doc.GetRedoRecords());
                Assert.Null(doc.Objects.FindId(dropped));
                Assert.Equal(retained, Assert.IsType<PointObject>(doc.Objects.FindId(retained)).Id);
            })
            from undone in UndoRecords.Move(doc, -1)
            from absent in IO.lift(() => Assert.Null(doc.Objects.FindId(retained)))
            select unit));
    }
}
