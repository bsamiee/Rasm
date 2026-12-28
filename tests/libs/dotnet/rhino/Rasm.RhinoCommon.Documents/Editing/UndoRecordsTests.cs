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
    public Task AMoveThroughARecordTakesItAndEveryNewerOneBackAndTheOppositeDistanceRestoresThem()
        => (from count in Gen.Int[3, 9]
            from cut in Gen.Int[0, count - 1]
            select (count, cut)).SampleAsync(static async sample => {
                Atom<int> value = Atom(0);
                (int back, int undone, int forward, int redone, int left) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                    from written in toSeq(Enumerable.Range(1, sample.count)).IterM(next => Revised(doc, value, next))
                    from before in UndoRecords.Read(doc)
                    from back in UndoRecords.Move(doc, before.Undoable[sample.count - 1 - sample.cut])
                    let undone = value.Value
                    from forward in UndoRecords.Move(doc, -back)
                    from after in UndoRecords.Read(doc)
                    select (back, undone, forward, value.Value, after.Redoable.Count)));

                Assert.Equal((sample.cut - sample.count, sample.cut), (back, undone));
                Assert.Equal((sample.count - sample.cut, sample.count, 0), (forward, redone, left));
            });

    [Fact]
    public async Task AMovePastTheEndOfTheHistoryStopsThereAndSaysHowFarItWent() {
        Atom<int> value = Atom(0);
        (int back, int undone, int forward, int redone) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from first in Revised(doc, value, 3)
            from second in Revised(doc, value, 7)
            from back in UndoRecords.Move(doc, -5)
            let undone = value.Value
            from forward in UndoRecords.Move(doc, 5)
            select (back, undone, forward, value.Value)));

        Assert.Equal((-2, 0, 2, 7), (back, undone, forward, redone));
    }

    [Fact]
    public async Task ARecordReplayedSinceItWasListedIsMissingAndConsumesNoHistory() {
        (Fin<int> result, Guid placed, Guid kept, int back) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from placed in Commits.Commit(doc, "Point", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
            from listed in UndoRecords.Read(doc)
            from undone in UndoRecords.Move(doc, -1)
            from redone in UndoRecords.Move(doc, 1)
            from attempt in UndoRecords.Move(doc, listed.Undoable[0]).Try().Run().As()
            let kept = Assert.IsType<PointObject>(doc.Objects.FindId(placed)).Id
            from back in UndoRecords.Move(doc, -1)
            select (attempt, placed, kept, back)));

        Expect.FailedReason(result, RhinoReason.Missing);
        Assert.Equal(placed, kept);
        Assert.Equal(-1, back);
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
    public async Task FiveStepsBackAndThreeForwardReplayTheirDifferenceWhileTheFirstReplayStillRuns() {
        Atom<int> value = Atom(0);
        Atom<Seq<int>> replayed = Atom(Seq<int>());
        Atom<Task> gate = Atom(Task.CompletedTask);
        TaskCompletionSource opened = new(TaskCreationOptions.RunContinuationsAsynchronously);
        (Seq<string> waiting, int undoable, int redoable) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from written in toSeq(Enumerable.Range(1, 6)).IterM(next => UndoRecords.Write(doc, $"Revise {next}", value.ValueIO, Put, next, Delivery.Started))
            from closed in gate.SwapIO(_ => opened.Task)
            from cleared in replayed.SwapIO(static _ => [])
            from back in UndoRecords.Move(doc, -5)
            from started in MainLoop.Turn
            from forward in UndoRecords.Move(doc, 3)
            from running in UndoRecords.Read(doc)
            from released in IO.lift(opened.SetResult)
            from settled in (MainLoop.Turn >> UndoRecords.Read(doc)).RepeatUntil(Schedule.spaced(TimeSpan.FromMilliseconds(10)), static state => state.Replaying.IsEmpty)
            select (running.Replaying, settled.Undoable.Count, settled.Redoable.Count))));

        Assert.Equal(Seq("Revise 6", "Revise 5"), waiting);
        Assert.Equal((4, 2), (undoable, redoable));
        Assert.Equal(Seq(5, 4), replayed.Value);
        Assert.Equal(4, value.Value);

        IO<Unit> Put(int next)
            => IO.liftAsync(environment => gate.Value.WaitAsync(environment.Token).ToUnit())
                >> value.SwapIO(_ => next).Map(unit)
                >> replayed.SwapIO(rows => rows.Add(next)).Map(unit);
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

    [Fact]
    public async Task APayloadOutlivesItsUndoAndGoesWhenANewEditDropsTheRedo() {
        Atom<int> released = Atom(0);
        (int held, int dropped) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from registered in UndoRecords.Register(doc, "Cast", unitIO, unitIO,
                payload: Some<IDisposable>(new Payload(() => ignore(released.Swap(static count => count + 1)))))
            from back in UndoRecords.Move(doc, -1)
            let held = released.Value
            from placed in Commits.Commit(doc, "Point", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
            from next in UndoRecords.Move(doc, -1)
            select (held, released.Value)));

        Assert.Equal((0, 1), (held, dropped));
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
            from removed in UndoRecords.Purge(doc, new UndoPurge.Redo())
            from observed in IO.lift(() => {
                Assert.Equal((1, 0, 1), (removed, before, released.Value));
                Assert.Empty(doc.GetRedoRecords());
                Assert.Null(doc.Objects.FindId(dropped));
                Assert.Equal(retained, Assert.IsType<PointObject>(doc.Objects.FindId(retained)).Id);
            })
            from undone in UndoRecords.Move(doc, -1)
            from absent in IO.lift(() => Assert.Null(doc.Objects.FindId(retained)))
            select unit));
    }
}
