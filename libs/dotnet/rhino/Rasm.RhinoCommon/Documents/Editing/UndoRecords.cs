using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public enum UndoActivity {
    Recording,
    Undoing,
    Redoing,
}

public sealed record UndoState(
    Seq<UndoRecordEntry> Undoable,
    Seq<UndoRecordEntry> Redoable,
    Option<(uint SerialNumber, string Description, UndoActivity Activity)> Open,
    Seq<string> Replaying,
    bool Enabled,
    Option<ulong> MemoryBytes) {
    private (Seq<uint> Undoable, Seq<uint> Redoable) Serials
        => (Undoable.Map(static entry => entry.SerialNumber).Strict(), Redoable.Map(static entry => entry.SerialNumber).Strict());

    public bool Equals([NotNullWhen(true)] UndoState? other)
        => other is not null && Serials == other.Serials && Open == other.Open && Replaying == other.Replaying && Enabled == other.Enabled && MemoryBytes == other.MemoryBytes;

    public override int GetHashCode() => HashCode.Combine(Serials, Open, Replaying, Enabled, MemoryBytes);
}

public readonly union UndoTarget(int, UndoRecordEntry, Recording.Own);

public closed record UndoPurge {
    public sealed record Records(bool PurgeDeletedObjects = false) : UndoPurge;
    public sealed record Through(UndoRecordEntry Newest, bool PurgeDeletedObjects = false) : UndoPurge;
    public sealed record Redo : UndoPurge;
    public sealed record Memory(uint Kept, nuint Budget) : UndoPurge;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class UndoRecords {
    private sealed record CustomEvent(Option<HostSession> Owner, string Description, Delivery Delivery, Option<IDisposable> Payload) {
        internal Atom<Option<uint>> Record { get; } = Atom(Option<uint>.None);

        internal bool Stands(uint record) => Record.Value == Some(record) && Owner.ForAll(static owner => owner.IsLive);
    }

    private sealed class ReplayJournal(RhinoDoc doc, EnvIO scope) {
        private sealed record Standing(Seq<CustomEvent> Held, Option<CustomEvent> Running, Seq<(CustomEvent Event, IO<Unit> Replay)> Waiting) {
            internal Seq<CustomEvent> Active => Running.ToSeq() + Waiting.Map(static row => row.Event);
        }

        private readonly Ref<Standing> _standing = Ref(new Standing([], None, []));
        private IO<Unit> _last = unitIO;

        internal Seq<string> Replaying => _standing.Value.Active.Map(static held => held.Description).Strict();

        private IO<Unit> Next
            => Changed(static state => state with { Running = state.Waiting.Head.Map(static row => row.Event), Waiting = state.Waiting.Tail })
                .Bind(prior => prior.Waiting.Head.Traverse(row => Run(row.Event, row.Replay)
                    .Ensuring(Changed(static state => state with { Running = None }).Bind(_ => Release))).As().Map(unit));

        internal IO<Unit> Release
            => when(IO.lift(() => !_standing.Value.Held.IsEmpty),
                IO.lift(() => toHashSet(doc.GetUndoRecords().Concat(doc.GetRedoRecords()).Select(static entry => entry.SerialNumber)).TryAdd(doc.CurrentUndoRecordSerialNumber))
                    .Bind(records => Drop(held => !held.Record.Value.Exists(records.Contains)))).As().OnMainThread;

        private IO<Unit> Ended => Changed(static state => state with { Waiting = [] }).Bind(_ => Replays(doc) ? unitIO : _last).Ensuring(Drop(static _ => true));

        internal static IO<ReplayJournal> Of(RhinoDoc doc, Option<HostSession> owner) {
            object key = (typeof(ReplayJournal), owner);
            return IO.lift(() => Optional(doc.RuntimeData.TryGetValue<ReplayJournal>(key))).Bind(found => found.Match(Some: IO.pure, None: Opened));

            IO<ReplayJournal> Opened() {
                IO<ReplayJournal> followed = doc.Follow(
                        from scope in IO.env
                        from journal in Scopes.Acquired(IO.lift(() => new ReplayJournal(doc, scope)), static held => held.Ended)
                        from entered in Scopes.Acquired(IO.lift(() => { doc.RuntimeData[key] = journal; }), _ => IO.lift(() => ignore(doc.RuntimeData.Remove(key))))
                        from released in DocumentEvents.UndoRedone.In(doc).Signal(perTurn: true).Within(_ => journal.Release)
                        select journal)
                    .Map(static life => life.Value);
                return owner.Match(Some: session => followed.Scoped(Some(session.Scope)), None: () => followed.Scoped(Some(EnvIO.New(token: CancellationToken.None))));
            }
        }

        internal IO<Unit> Enqueue(CustomEvent held, IO<Unit> replay)
            => Changed(state => state with {
                Waiting = state.Waiting.Last.Exists(last => last.Event == held) ? state.Waiting.Init.Strict() : state.Waiting.Add((held, replay)),
            }).Bind(_ => Session.With(held.Owner, MainLoop.Post(IO.lift(() => { _last = Session.StartJoined(Next, _last, held.Description); }))));

        private IO<Unit> Run(CustomEvent held, IO<Unit> replay) {
            IO<Unit> marked = replay.Holding(s_replaying, doc.RuntimeSerialNumber).Bracket().Scoped(Some(scope));
            return (held.Delivery is Delivery.Posted ? marked.Blocking.OnMainThread : marked)
                | @catch(error => error.Is(Errors.Cancelled) && scope.Token.IsCancellationRequested, static _ => unitIO);
        }

        private IO<Standing> Changed(Func<Standing, Standing> change)
            => _standing.Exchange(change).Bind(prior => s_changed.SwapIO(_ => doc.RuntimeSerialNumber).Map(_ => prior));

        internal IO<Unit> Hold(CustomEvent held) => _standing.Exchange(state => state with { Held = state.Held.Add(held) }).Bind(_ => Release);

        private IO<Unit> Drop(Func<CustomEvent, bool> ended)
            => atomicIO(() => (Prior: _standing.Value, Current: _standing.Swap(state => {
                Seq<CustomEvent> active = state.Active;
                return state with { Held = state.Held.Filter(held => !ended(held) || active.Exists(running => running == held)).Strict() };
            }))).Bind(static change => change.Prior.Held.Choose(static held => held.Payload).AsEnumerable()
                .Except<IDisposable>(change.Current.Held.Choose(static held => held.Payload), ReferenceEqualityComparer.Instance)
                .Select(static payload => IO.lift(payload.Dispose)).RunEvery()).OnMainThread;
    }

    private static readonly AsyncLocal<uint> s_replaying = new();
    private static readonly ThreadLocal<(uint Document, Atom<Seq<Error>> Refusals)?> s_step = new();
    private static readonly Atom<uint> s_changed = Atom(0u);

    public static ReadModel<UndoState> History { get; } = new(HostEvent.Of(s_changed) + DocumentEvents.UndoRedone.Marks(), Read);

    internal static Option<uint> Stepping => s_step.Value is { } step ? Some(step.Document) : None;

    private static Seq<ReplayJournal> Journals(RhinoDoc doc) => toSeq(doc.RuntimeData.Values).Choose(static held => Optional(held as ReplayJournal)).Strict();

    private static IO<Unit> Settled(RhinoDoc doc)
        => IO.lift(() => Journals(doc)).Bind(static journals => journals.Map(static journal => journal.Release).RunEvery())
            .Bind(_ => s_changed.SwapIO(_ => doc.RuntimeSerialNumber)).Map(unit);

    // --- [READS]

    public static unsafe IO<UndoState> Read(RhinoDoc doc)
        => IO.lift(() => (doc.IsLive && Native.Available
                ? Native.Value<rhino_undo_records>(doc.RuntimeSerialNumber, records => NativeMethods.rhino_undo_records_cull(doc.RuntimeSerialNumber, int.MaxValue, nuint.MaxValue, records))
                    .Map(static records => Some(records.bytes))
                : Option<ulong>.None)
            .Map(bytes => new UndoState(
                toSeq(doc.GetUndoRecords()),
                toSeq(doc.GetRedoRecords()),
                Conversions.Present(doc.CurrentUndoRecordSerialNumber).Map(serial => (
                    SerialNumber: serial,
                    Description: doc.CurrentUndoRecordDescription,
                    Activity: (doc.UndoActive, doc.RedoActive) switch {
                        (true, _) => UndoActivity.Undoing,
                        (_, true) => UndoActivity.Redoing,
                        _ => UndoActivity.Recording,
                    })),
                Journals(doc).Bind(static journal => journal.Replaying).Strict(),
                doc.UndoRecordingEnabled,
                bytes)))
            .OnMainThread;

    internal static bool Replays(RhinoDoc doc) => s_replaying.Value == doc.RuntimeSerialNumber;

    // --- [STEPS]

    public static IO<int> Move(RhinoDoc doc, UndoTarget target) {
        return (from live in IO.lift(() => Fault.Unless(doc.IsLive, RhinoReason.Missing, doc.RuntimeSerialNumber))
                from idle in IO.lift(() => Fault.Unless(doc.CurrentUndoRecordSerialNumber is 0u && !Replays(doc), RhinoReason.Taken, doc.CurrentUndoRecordSerialNumber))
                from moved in IO.lift(Moved).Ensuring(Settled(doc))
                select moved).Uninterrupted.OnMainThread;

        Fin<int> Moved() {
            UndoRecordEntry[] undoable = doc.GetUndoRecords();
            UndoRecordEntry[] redoable = doc.GetRedoRecords();
            Fin<int> distance = target switch {
                int steps => int.Clamp(steps, -undoable.Length, redoable.Length),
                UndoRecordEntry entry => Through(entry.SerialNumber),
                Recording.Own own => Through(own.SerialNumber),
                null => Fault.Of(RhinoReason.Missing, nameof(UndoTarget)),
            };
            return distance.Bind(steps => toSeq(steps < 0 ? undoable : redoable).Take(int.Abs(steps)).Map(static (entry, index) => (Entry: entry, Index: index))
                .TraverseM(row => Step(doc, steps < 0 ? doc.Undo : doc.Redo, row.Entry, row.Index)).As().Map(_ => steps));

            Fin<int> Through(uint serial)
                => (Place(undoable, serial).Map(static place => -place) || Place(redoable, serial)).ToFin(Fault.Of(RhinoReason.Missing, serial));
        }

        static Option<int> Place(UndoRecordEntry[] entries, uint serial)
            => Conversions.Present(System.Array.FindIndex(entries, entry => entry.SerialNumber == serial)).Map(static index => index + 1);
    }

    internal static Fin<Unit> Step<TSubject>(RhinoDoc doc, Func<bool> step, TSubject subject, Option<int> index = default) {
        bool enabled = doc.UndoRecordingEnabled;
        Atom<Seq<Error>> refusals = Atom(Seq<Error>());
        (uint Document, Atom<Seq<Error>> Refusals)? prior = s_step.Value;
        Fin<Unit> stepped;
        try {
            s_step.Value = (doc.RuntimeSerialNumber, refusals);
            stepped = Try.lift(() => Fault.Unless(step(), RhinoReason.Declined, subject, index)).Run();
        } finally {
            s_step.Value = prior;
        }

        Fin<Unit> finished = Fault.Unless(doc.IsLive, RhinoReason.Unfinished, doc.RuntimeSerialNumber).Bind(_ => (
            Try.lift(() => Conversions.Present(doc.CurrentUndoRecordSerialNumber)
                .Traverse(open => Fault.Unless(doc.EndUndoRecord(open), RhinoReason.Declined, open)).As()).Run(),
            Try.lift(() => ignore(doc.UndoRecordingEnabled = enabled)).Run()).Apply(static (_, _) => unit).As());
        Fin<Unit> replayed = refusals.Value.IsEmpty ? unit : Fault.Of(RhinoReason.Failed, subject, index, Error.Many(refusals.Value));
        return (finished, stepped, replayed).Apply(static (_, _, _) => unit).As();
    }

    // --- [PURGES]

    public static unsafe IO<int> Purge(RhinoDoc doc, UndoPurge purge) {
        return (from removed in IO.lift(Fin<int> () => purge switch {
            UndoPurge.Records records => Cleared(() => doc.ClearUndoRecords(records.PurgeDeletedObjects)),
            UndoPurge.Through through => Cleared(() => doc.ClearUndoRecords(through.Newest.SerialNumber, through.PurgeDeletedObjects)),
            UndoPurge.Redo => Cleared(doc.ClearRedoRecords),
            UndoPurge.Memory memory => Native.Value<rhino_undo_records>(doc.RuntimeSerialNumber, records =>
                NativeMethods.rhino_undo_records_cull(doc.RuntimeSerialNumber, memory.Kept, memory.Budget, records)).Map(static result => checked((int)result.culled)),
        })
                from settled in Settled(doc)
                select removed).OnMainThread;

        int Count() => doc.GetUndoRecords().Length + doc.GetRedoRecords().Length;
        int Cleared(Action clear) {
            int before = Count();
            clear();
            return before - Count();
        }
    }

    // --- [REGISTRATION]

    public static IO<Unit> Register(
        RhinoDoc doc, string description, IO<Unit> undo, IO<Unit> redo, Delivery delivery = Delivery.Raised, Option<IDisposable> payload = default)
        => Commits.Commit(doc, description, Registered(doc, description, undo, redo, delivery, payload), new Redraw.Silent());

    public static IO<Unit> Write<T>(RhinoDoc doc, string description, IO<T> read, Func<T, IO<Unit>> write, T next, Delivery delivery = Delivery.Raised)
        => Commits.Commit(doc, description,
            read.Bind(prior => Registered(doc, description, write(prior), write(next), delivery, None) >> write(next)), new Redraw.Silent());

    private static IO<Unit> Registered(RhinoDoc doc, string description, IO<Unit> undo, IO<Unit> redo, Delivery delivery, Option<IDisposable> payload) {
        return from owner in Session.Owner
               let held = new CustomEvent(owner, description, delivery, payload)
               from record in EditTransaction.Recorded(IO.lift(() => Entered(held)), _ => Withdrawn(held))
               from kept in payload.Traverse(owned => record.IsSome
                   ? ReplayJournal.Of(doc, owner).Bind(journal => journal.Hold(held))
                   : Scopes.Acquired(IO.pure(owned)).Map(unit)).As()
               select unit;

        Fin<Option<uint>> Entered(CustomEvent held)
            => Conversions.Present(doc.CurrentUndoRecordSerialNumber)
                .Traverse(_ => Placed(doc, held, undo, redo)).As();

        IO<Unit> Withdrawn(CustomEvent held) => undo.Ensuring(held.Record.SwapIO(static _ => None).Bind(_ => Settled(doc)));
    }

    private static Fin<uint> Placed(RhinoDoc doc, CustomEvent held, IO<Unit> replay, IO<Unit> inverse) {
        Option<uint> record = Conversions.Present(doc.AddCustomUndoEvent(held.Description, Replayed), doc.CurrentUndoRecordSerialNumber);
        return held.Record.Swap(_ => record).ToFin(Fault.Of(RhinoReason.Declined, held.Description));

        void Replayed(object? sender, CustomUndoEventArgs args)
            => _ = Conversions.Present(held.Stands(args.UndoSerialNumber), held).Iter(standing => {
                IO<Unit> delivered = standing.Delivery is Delivery.Raised
                    ? replay
                    : ReplayJournal.Of(doc, standing.Owner).Bind(journal => journal.Enqueue(standing, replay));
                _ = (Session.Run(delivered, nameof(Register), owner: standing.Owner), Try.lift(() => Placed(doc, standing, inverse, replay)).Run())
                    .Apply(static (_, _) => unit).As().IfFail(static error => s_step.Value is { Refusals: var failures }
                        ? ignore(failures.Swap(refusals => refusals.Add(error))) : Session.Failed(error));
            });
    }
}
