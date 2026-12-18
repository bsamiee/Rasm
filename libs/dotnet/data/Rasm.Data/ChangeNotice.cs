using Rasm.Traversals;
using NodaTime;

namespace Rasm.Data;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ChangeKind {
    Upserted,
    Deleted,
    Invalidated,
    Renamed,
    Channel,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ChangeNotice(string Channel, string Key, ChangeKind Kind, Option<string> Data, Instant At) {
    public bool Matches(Option<string> prefix) => Kind is ChangeKind.Invalidated or ChangeKind.Channel || prefix.ForAll(stated => Key.StartsWith(stated, StringComparison.Ordinal));

    public static Operation<Source<ChangeNotice>> Watch(string channel, Option<string> prefix = default)
        => new(Replay.Idempotent, (target, scope, _) => Fault
            .Unless(scope.IsNone, DataReason.Unsupported, (Channel: channel, Scope: scope))
            .Bind(_ => target.Watch(channel, prefix)));

    public static Operation<Source<ChangeNotice>> Follow(string subscriber, Seq<string> channels)
        => new(Replay.Idempotent, (target, scope, _) => (
                Fault.Unless(scope.IsNone, DataReason.Unsupported, (Subscriber: subscriber, Scope: scope)),
                Fault.Unless(!string.IsNullOrWhiteSpace(subscriber) && !channels.IsEmpty, DataReason.Invalid, (Subscriber: subscriber, Channels: channels)))
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => target.Follow(subscriber, channels)));

    public static Operation<Option<long>> Publish(string channel, string message) => Operation.Write(Replay.Atomic, target => target.Publish(channel, message));

    public static IO<LiveView<T>> Bind<T>(Store store, Operation<Seq<T>> read, string channel, Func<T, string> keyOf, Func<T, Operation<Unit>> write,
        Option<string> prefix = default)
        => from notices in store.Run(Watch(channel, prefix))
           from rows in store.Run(read)
           from view in new LiveView<T>(store, read, keyOf, write, rows).Watching(notices)
           select view;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LiveView<T> : IAsyncDisposable {

    // --- [STATE]

    private readonly Store _store;
    private readonly Operation<Seq<T>> _read;
    private readonly Func<T, string> _keyOf;
    private readonly Func<T, Operation<Unit>> _write;
    private readonly Atom<(long Ticket, Seq<T> Rows)> _rows;
    private readonly Atom<long> _issued = Atom(0L);
    private readonly Atom<Option<ForkIO<Unit>>> _watch = Atom(Option<ForkIO<Unit>>.None);
    private readonly Action<Unit> _raise = static _ => { };
    private readonly Event<Unit> _ticks;

    internal LiveView(Store store, Operation<Seq<T>> read, Func<T, string> keyOf, Func<T, Operation<Unit>> write, Seq<T> rows) {
        (_store, _read, _keyOf, _write, _rows) = (store, read, keyOf, write, Atom((Ticket: 0L, Rows: rows)));
        _ticks = new Event<Unit>(ref _raise);
    }

    // --- [READS]

    public IO<Seq<T>> Read => _rows.ValueIO.Map(static held => held.Rows);

    public Source<Unit> Changed => new(_ticks.Subscribe<IO>());

    // --- [WRITES]

    public IO<Unit> Apply(Func<T, Fin<T>> change, Option<string> key = default)
        => from rows in Read
           from edits in IO.lift(rows.Traverse(row => Edit(row, change, key)).As())
           from written in _store.Run(edits.Somes().Traverse(_write).As())
           from held in Refreshed
           select held;

    private Fin<Option<T>> Edit(T row, Func<T, Fin<T>> change, Option<string> key)
        => key.ForAll(chosen => string.Equals(_keyOf(row), chosen, StringComparison.Ordinal)) ? change(row).Map(Some) : Option<T>.None;

    // --- [LIFECYCLE]

    public ValueTask DisposeAsync() => new(_watch.Value.Traverse(static watch => watch.Cancel).As().Ensuring(IO.lift(fun(_ticks.Dispose))).RunAsync().AsTask());

    internal IO<LiveView<T>> Watching(Source<ChangeNotice> notices)
        => notices
            .ReduceIO(unit, (_, _) => Refreshed.Map(static held => Reduced.Continue(held)))
            .Fork()
            .Bind(watch => _watch.SwapIO(_ => Some(watch)))
            .Map(_ => this);

    private IO<Unit> Refreshed
        => from ticket in _issued.SwapIO(static issued => issued + 1)
           from rows in _store.Run(_read)
           from held in _rows.SwapIO(current => current.Ticket > ticket ? current : (ticket, rows))
           from raised in when(held.Ticket == ticket, IO.lift(() => fun(_raise)(unit))).As()
           select raised;
}
