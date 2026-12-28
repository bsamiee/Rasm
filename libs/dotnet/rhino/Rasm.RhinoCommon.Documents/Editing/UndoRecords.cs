using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public enum UndoReplayMode {
    Immediate,
    Deferred,
}

public enum UndoActivity {
    Idle,
    Undoing,
    Redoing,
}

public sealed record UndoContext(bool CreatedByRedo, uint SerialNumber, object? Tag);

public sealed record UndoStepResult(int Completed, int Requested);

public sealed record UndoStats(ulong MemoryBytes, uint RecordCount);

public closed record UndoPurge {
    public sealed record Records(Option<uint> Before = default) : UndoPurge {
        public bool PurgeDeletedObjects { get; init; }
    }

    public sealed record Redo : UndoPurge;

    public sealed record Memory(uint Kept, nuint Budget) : UndoPurge;
}

file sealed class UndoPayloadRegistry {
    internal static readonly UndoPayloadRegistry s_shared = new();

    private readonly Lock _gate = new();
    private (HashMap<uint, HashMap<uint, Seq<IDisposable>>> Entries, EnvIO? Watcher) _state = (HashMap<uint, HashMap<uint, Seq<IDisposable>>>(), null);

    internal void Hold(uint docSerial, Option<uint> priorSerial, uint recordSerial, IDisposable payload) {
        EnvIO? created;
        lock (_gate) {
            HashMap<uint, Seq<IDisposable>> forDoc = _state.Entries.Find(docSerial).IfNone(HashMap<uint, Seq<IDisposable>>());
            HashMap<uint, Seq<IDisposable>> records = priorSerial.Filter(prior => prior != recordSerial)
                .Bind(prior => forDoc.Find(prior).Map(held => held.Filter(item => !ReferenceEquals(item, payload)).Strict() is { IsEmpty: false } remaining
                    ? forDoc.AddOrUpdate(prior, remaining)
                    : forDoc.Remove(prior))).IfNone(forDoc);
            Seq<IDisposable> current = records.Find(recordSerial).IfNone(Seq<IDisposable>());
            created = _state.Watcher is null ? EnvIO.New(token: CancellationToken.None) : null;
            _state = (_state.Entries.AddOrUpdate(docSerial, records.AddOrUpdate(recordSerial,
                current.Exists(item => ReferenceEquals(item, payload)) ? current : current.Add(payload))), _state.Watcher ?? created);
        }

        if (created is not null) StartWatcher(created);
    }

    private EnvIO? Retire(EnvIO? expected) {
        lock (_gate) {
            bool retire = expected is null ? _state.Entries.IsEmpty && _state.Watcher is not null : ReferenceEquals(_state.Watcher, expected);
            EnvIO? retired = retire ? _state.Watcher : null;
            _state = retire ? (_state.Entries, null) : _state;
            return retired;
        }
    }

    private void StartWatcher(EnvIO created) {
        Fin<Unit> subscribed = Session.Run(
            (DocumentEvents.UndoRedone.Subscribe(args => {
                if (args.IsPurgeRecord) PurgeRecord(args.DocumentSerialNumber, args.UndoSerialNumber);
            })
                >> DocumentEvents.Closing.WithHeadless(HeadlessSources.All).Subscribe(args => PurgeDocument(args.DocumentSerialNumber)))
            .Scoped(Some(created)),
            nameof(UndoRecords.Register));
        if (subscribed.IsFail) Retire(created)?.Dispose();

        void PurgeRecord(uint targetDoc, uint targetRecord) {
            Seq<IDisposable> removed;
            bool empty;
            lock (_gate) {
                Option<HashMap<uint, Seq<IDisposable>>> forDoc = _state.Entries.Find(targetDoc);
                removed = forDoc.Bind(records => records.Find(targetRecord)).IfNone(Seq<IDisposable>());
                HashMap<uint, HashMap<uint, Seq<IDisposable>>> entries = forDoc.Match(
                    Some: records => records.Remove(targetRecord) is { IsEmpty: false } updated
                        ? _state.Entries.AddOrUpdate(targetDoc, updated)
                        : _state.Entries.Remove(targetDoc),
                    None: () => _state.Entries);
                _state = (entries, _state.Watcher);
                empty = entries.IsEmpty && _state.Watcher is not null;
            }

            DisposeBatch(removed, empty);
        }

        void PurgeDocument(uint targetDoc) {
            Seq<IDisposable> removed;
            bool empty;
            lock (_gate) {
                removed = _state.Entries.Find(targetDoc).Map(static records => toSeq(records.Values).Bind(identity).Strict()).IfNone(Seq<IDisposable>());
                HashMap<uint, HashMap<uint, Seq<IDisposable>>> entries = _state.Entries.Remove(targetDoc);
                _state = (entries, _state.Watcher);
                empty = entries.IsEmpty && _state.Watcher is not null;
            }

            DisposeBatch(removed, empty);
        }

        void DisposeBatch(Seq<IDisposable> items, bool empty) {
            items.Iter(static item => ignore(Try.lift(item.Dispose).Run().IfFail(static error => Session.Failed(error, nameof(UndoRecords.Register)))));
            if (empty) ignore(Session.Run(MainLoop.Post(IO.lift(() => Retire(expected: null)?.Dispose())), nameof(UndoRecords.Register)));
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class UndoRecords {

    // --- [READS]

    public static IO<(Seq<UndoRecordEntry> Undoable, Seq<UndoRecordEntry> Redoable, Option<string> Current)> Read(RhinoDoc doc)
        => IO.lift(() => (toSeq(doc.GetUndoRecords()), toSeq(doc.GetRedoRecords()), Conversions.Present(doc.CurrentUndoRecordDescription))).OnMainThread;

    public static unsafe IO<UndoStats> Stats(RhinoDoc doc)
        => IO.lift(() => Native.Available
                ? Native.Value<rhino_undo_stats>(doc.RuntimeSerialNumber, stats => DocumentNative.rhino_undo_stats_read(doc.RuntimeSerialNumber, stats))
                    .Map(static stats => new UndoStats(stats.memory_bytes, stats.record_count))
                : new UndoStats(0UL, checked((uint)doc.GetUndoRecords().Length)))
            .OnMainThread;

    public static IO<bool> HasUndo(RhinoDoc doc) => IO.lift(() => doc.GetUndoRecords().Length > 0).OnMainThread;

    public static IO<bool> HasRedo(RhinoDoc doc) => IO.lift(() => doc.GetRedoRecords().Length > 0).OnMainThread;

    public static IO<UndoActivity> Activity(RhinoDoc doc)
        => IO.lift(() => (doc.UndoActive, doc.RedoActive) switch {
            (true, _) => UndoActivity.Undoing,
            (_, true) => UndoActivity.Redoing,
            _ => UndoActivity.Idle,
        }).OnMainThread;

    // --- [RECORDING]

    public static IO<bool> RecordingEnabled(RhinoDoc doc) => IO.lift(() => doc.UndoRecordingEnabled).OnMainThread;

    public static IO<bool> RecordingActive(RhinoDoc doc) => IO.lift(() => doc.UndoRecordingIsActive).OnMainThread;

    public static IO<Option<string>> CurrentDescription(RhinoDoc doc) => IO.lift(() => Conversions.Present(doc.CurrentUndoRecordDescription)).OnMainThread;

    public static IO<Unit> SetCurrentDescription(RhinoDoc doc, string description) => Calls.Accepted(() => doc.SetCurrentUndoRecordDescription(description)).OnMainThread;

    public static IO<Unit> Describe(RhinoDoc doc, string description) => SetCurrentDescription(doc, description);

    // --- [STEPS]

    public static IO<Unit> Undo(RhinoDoc doc, Option<uint> through = default) => Stepped(doc, doc.Undo, doc.GetUndoRecords, through).Map(unit);

    public static IO<Unit> Redo(RhinoDoc doc, Option<uint> through = default) => Stepped(doc, doc.Redo, doc.GetRedoRecords, through).Map(unit);

    public static IO<UndoStepResult> UndoTo(RhinoDoc doc, uint serial) => Stepped(doc, doc.Undo, doc.GetUndoRecords, Some(serial));

    public static IO<UndoStepResult> RedoTo(RhinoDoc doc, uint serial) => Stepped(doc, doc.Redo, doc.GetRedoRecords, Some(serial));

    private static IO<UndoStepResult> Stepped(
        RhinoDoc doc, Func<bool> step, Func<UndoRecordEntry[]> pending, Option<uint> through, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => (IO.lift(() => Fault.Unless(doc.CurrentUndoRecordSerialNumber is 0, RhinoReason.Taken, doc.CurrentUndoRecordSerialNumber))
            >> IO.lift(() => through.Match(
                Some: serial => Conversions.Present(System.Array.FindIndex(pending(), entry => entry.SerialNumber == serial))
                    .ToFin(Fault.Of(RhinoReason.Missing, serial)),
                None: static () => 0)))
            .Bind(IO<UndoStepResult> (int last) => {
                int requested = last + 1;
                return toSeq(Enumerable.Range(0, requested)).FoldM(0, IO<int> (int completed, int index) =>
                    IO.lift(() => Step(doc, step, (member, line), index)).Map(_ => completed + 1)).Map(completed => new UndoStepResult(completed, requested));
            })
            .Uninterrupted.OnMainThread;

    internal static Fin<Unit> Step<TSubject>(RhinoDoc doc, Func<bool> step, TSubject subject, Option<int> index = default)
        => Fault.Unless(step(), RhinoReason.Declined, subject, index)
            .Bind(_ => Conversions.Present(doc.CurrentUndoRecordSerialNumber)
                .Traverse(open => Fault.Unless(doc.EndUndoRecord(open), RhinoReason.Declined, open)).As())
            .Map(static _ => unit);

    // --- [PURGES]

    public static unsafe IO<(int Removed, Option<nuint> Remaining)> Purge(RhinoDoc doc, UndoPurge purge)
        => (purge switch {
            UndoPurge.Records records => Cleared(() => doc.GetUndoRecords().Length, () => records.Before.Match(
                Some: serial => { doc.ClearUndoRecords(serial, records.PurgeDeletedObjects); },
                None: () => { doc.ClearUndoRecords(records.PurgeDeletedObjects); })),
            UndoPurge.Redo => Cleared(() => doc.GetRedoRecords().Length, doc.ClearRedoRecords),
            UndoPurge.Memory memory => IO.lift(() => Native.Value<rhino_undo_result>(doc.RuntimeSerialNumber, result =>
                    DocumentNative.rhino_undo_cull(doc.RuntimeSerialNumber, memory.Kept, memory.Budget, result)))
                .Map(static result => (result.records_removed, Some(result.remaining_bytes))),
        }).OnMainThread;

    private static IO<(int Removed, Option<nuint> Remaining)> Cleared(Func<int> count, Action clear)
        => IO.lift(() => {
            int prior = count();
            clear();
            return (prior - count(), Option<nuint>.None);
        });

    // --- [REGISTRATION]

    public static IO<Unit> Register(RhinoDoc doc, string description, IO<Unit> undo, IO<Unit> redo)
        => RegisterCore(doc, description, _ => undo, _ => redo, UndoReplayMode.Immediate, None, None);

    public static IO<Unit> Register(
        RhinoDoc doc, string description, Func<UndoContext, IO<Unit>> undo, Func<UndoContext, IO<Unit>> redo,
        UndoReplayMode mode = UndoReplayMode.Immediate, Option<IDisposable> payload = default)
        => RegisterCore(doc, description, undo, redo, mode, payload, None);

    private static IO<Unit> RegisterCore(
        RhinoDoc doc, string description, Func<UndoContext, IO<Unit>> undo, Func<UndoContext, IO<Unit>> redo,
        UndoReplayMode mode, Option<IDisposable> payload, Option<uint> previousSerial)
        => Calls.Accepted(() => {
            bool added = doc.AddCustomUndoEvent(description, (_, args) => {
                UndoContext context = new(args.CreatedByRedo, args.UndoSerialNumber, args.Tag);
                Optional(args.Document).Iter(target => {
                    uint docSerial = target.RuntimeSerialNumber;
                    IO<Unit> reRegister = RegisterCore(target, description, redo, undo, mode, payload, Some(args.UndoSerialNumber));
                    _ = mode switch {
                        UndoReplayMode.Immediate => ignore(Session.Run(undo(context), nameof(Register))).Return(ignore(Session.Run(reRegister, nameof(Register)))),
                        UndoReplayMode.Deferred => ignore(Session.Run(reRegister, nameof(Register))).Return(ignore(Session.Run(
                            MainLoop.Post(when(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(docSerial) is not null), undo(context)).As().OnMainThread),
                            nameof(Register)))),
                    };
                });
            });
            if (added) {
                uint docSerial = doc.RuntimeSerialNumber;
                uint recordSerial = doc.CurrentUndoRecordSerialNumber is not 0u
                    ? doc.CurrentUndoRecordSerialNumber
                    : previousSerial.IfNone(() => doc.GetUndoRecords() is [var top, ..] ? top.SerialNumber : 0u);
                payload.Iter(held => UndoPayloadRegistry.s_shared.Hold(docSerial, previousSerial, recordSerial, held));
            }

            return added;
        }).OnMainThread;

    public static IO<Unit> Write<T>(RhinoDoc doc, string description, IO<T> read, Func<T, IO<Unit>> write, T next)
        => Commits.Commit(doc, description,
            from prior in read
            let forward = write(next)
            from registered in when(IO.lift(() => doc.UndoRecordingEnabled), Register(doc, description, write(prior), forward)).As()
            from written in EditTransaction.Recorded(forward, _ => write(prior))
            select written, new Redraw.Silent()).Map(static committed => committed.Value);
}
