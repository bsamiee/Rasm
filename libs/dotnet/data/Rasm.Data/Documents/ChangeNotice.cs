using MessagePack;
using NodaTime;

namespace Rasm.Data.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ChangeKind {
    Upserted,
    Deleted,
    Invalidated,
    Renamed,
    Channel,
}

// --- [MODELS] --------------------------------------------------------------------------

[MessagePackObject(true)]
public sealed record ChangeNotice(string Channel, string Key, ChangeKind Kind, Option<string> Data, Instant At) {
    public static Op<Source<ChangeNotice>> Watch(string channel, Option<string> prefix = default)
        => new Planned<Source<ChangeNotice>>(Idempotent: false, (target, scope) => Fault
            .Unless(scope.IsNone, DataReason.Unsupported, (Channel: channel, Scope: scope))
            .Bind(_ => target.Watch(channel, prefix)));

    public static Op<Source<ChangeNotice>> Follow(string subscriber, Seq<string> channels)
        => new Planned<Source<ChangeNotice>>(Idempotent: true, (target, scope) => (
                Fault.Unless(scope.IsNone, DataReason.Unsupported, (Subscriber: subscriber, Scope: scope)),
                Fault.Unless(!string.IsNullOrWhiteSpace(subscriber) && !channels.IsEmpty, DataReason.Invalid, (Subscriber: subscriber, Channels: channels)))
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => target.Follow(subscriber, channels)));

    public static Op<Option<long>> Publish(string channel, string message) => new Planned<Option<long>>(Idempotent: false, (target, _) => target.Publish(channel, message));

    public static IO<LiveView<T>> Bind<T>(Store store, Op<Seq<T>> read, string channel, Func<T, string> keyOf, Func<T, Op<Unit>> write, Option<string> prefix = default)
        => from notices in store.Run(Watch(channel, prefix))
           from rows in store.Run(read)
           from view in new LiveView<T>(store, read, keyOf, write, rows).Watching(notices)
           select view;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LiveView<T> : IAsyncDisposable {

    // --- [STATE]

    private readonly Store _store;
    private readonly Op<Seq<T>> _read;
    private readonly Func<T, string> _keyOf;
    private readonly Func<T, Op<Unit>> _write;
    private readonly Atom<Seq<T>> _rows;
    private readonly Atom<Option<ForkIO<Unit>>> _watch = Atom(Option<ForkIO<Unit>>.None);
    private readonly Action<Unit> _raise = static _ => { };
    private readonly Event<Unit> _ticks;

    internal LiveView(Store store, Op<Seq<T>> read, Func<T, string> keyOf, Func<T, Op<Unit>> write, Seq<T> rows) {
        (_store, _read, _keyOf, _write, _rows) = (store, read, keyOf, write, Atom(rows));
        _ticks = new Event<Unit>(ref _raise);
    }

    // --- [READS]

    public IO<Seq<T>> Read => _rows.ValueIO;

    public Source<Unit> Changed => new(_ticks.Subscribe<IO>());

    // --- [WRITES]

    public IO<Unit> Apply(Func<T, Fin<T>> change, Option<string> key = default)
        => from changed in IO.lift(() => _rows.Value
               .Traverse(row => key.ForAll(chosen => string.Equals(_keyOf(row), chosen, StringComparison.Ordinal))
                   ? change(row).Map(static next => (Row: next, Changed: true))
                   : (Row: row, Changed: false))
               .As())
           from written in _store.Run(changed.Filter(static row => row.Changed).Traverse(row => _write(row.Row)).As())
           from held in Held(changed.Map(static row => row.Row))
           select held;

    // --- [LIFECYCLE]

    public ValueTask DisposeAsync() => new(_watch.Value.Traverse(static watch => watch.Cancel).As().Bind(_ => IO.lift(fun(_ticks.Dispose))).RunAsync().AsTask());

    internal IO<LiveView<T>> Watching(Source<ChangeNotice> notices)
        => notices
            .ReduceIO(unit, (_, _) => _store.Run(_read).Bind(Held).Map(static held => Reduced.Continue(held)))
            .Fork()
            .Bind(watch => _watch.SwapIO(_ => Some(watch)))
            .Map(_ => this);

    private IO<Unit> Held(Seq<T> rows) => _rows.SwapIO(_ => rows).Bind(_ => IO.lift(() => fun(_raise)(unit)));
}
