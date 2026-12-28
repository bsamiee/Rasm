using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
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
    public async Task AMoveTakesAListedRecordWithEveryNewerOneAndStopsAtTheEndOfTheHistory() {
        Atom<int> value = Atom(0);
        (Seq<(int Distance, int Value)> moves, int redoable) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            IO<(int Distance, int Value)> Moved(UndoTarget target) => UndoRecords.Move(doc, target).Map(distance => (distance, value.Value));
            return from written in Seq(1, 2, 3, 4).IterM(next => Revised(doc, value, next))
                   from listed in UndoRecords.Read(doc)
                   from through in Moved(listed.Undoable[1])
                   from forward in Moved(9)
                   from restored in UndoRecords.Read(doc)
                   from back in Moved(-9)
                   select (Seq(through, forward, back), restored.Redoable.Count);
        }));

        Assert.Equal([(-2, 2), (2, 4), (-4, 0)], moves);
        Assert.Equal(0, redoable);
    }

    [Fact]
    public async Task ARecordReplayedSinceItWasListedIsMissingAndConsumesNoHistory() {
        Atom<int> value = Atom(0);
        (Fin<int> stale, int kept, int back) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from written in Revised(doc, value, 3)
            from listed in UndoRecords.Read(doc)
            from undone in UndoRecords.Move(doc, -1)
            from redone in UndoRecords.Move(doc, 1)
            from attempt in UndoRecords.Move(doc, listed.Undoable[0]).Try().Run().As()
            let kept = value.Value
            from back in UndoRecords.Move(doc, -1)
            select (attempt, kept, back)));

        Expect.FailedReason(stale, RhinoReason.Missing);
        Assert.Equal((3, -1), (kept, back));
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

    // --- [PURGES]

    [Fact]
    public async Task APayloadOutlivesItsUndoUntilItsRedoIsPurgedAndTheEarlierEditCanStillBeUndone() {
        Atom<int> value = Atom(0);
        Atom<int> released = Atom(0);
        (int held, int removed, int dropped, UndoState left) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from kept in Revised(doc, value, 3)
            from registered in UndoRecords.Register(doc, "Cast", unitIO, unitIO, payload: Some<IDisposable>(new Payload(() => ignore(released.Swap(static count => count + 1)))))
            from reverted in UndoRecords.Move(doc, -1)
            let held = released.Value
            from removed in UndoRecords.Purge(doc, new UndoPurge.Redo())
            from left in UndoRecords.Read(doc)
            let dropped = released.Value
            from undone in UndoRecords.Move(doc, -1)
            select (held, removed, dropped, left)));

        Assert.Equal((0, 1, 1), (held, removed, dropped));
        Assert.Equal((1, 0, 0), (left.Undoable.Count, left.Redoable.Count, value.Value));
    }
}
