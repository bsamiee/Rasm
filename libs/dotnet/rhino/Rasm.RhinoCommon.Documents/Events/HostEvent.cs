using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Delivery { Raised, Posted, Started }

[Flags]
public enum HeadlessSources {
    None = (int)rhino_headless_flags.none,
    Documents = (int)rhino_headless_flags.documents,
    Application = (int)rhino_headless_flags.application,
    All = Documents | Application,
}

public record HostEvent<TArgs>(string Label, Func<Action<TArgs>, IO<Unit>> Subscribe) : Monoid<HostEvent<TArgs>> {

    // --- [COMBINATION]

    static HostEvent<TArgs> Monoid<HostEvent<TArgs>>.Empty => HostEvent.Empty<TArgs>();

    public HostEvent<TArgs> Combine(HostEvent<TArgs> other)
        => new(string.Join(" | ", Seq(Label, other.Label).Filter(static label => label.Length > 0)),
            deliver => Scopes.Attached(Subscribe(deliver).Bind(_ => other.Subscribe(deliver))));

    public static HostEvent<TArgs> operator +(HostEvent<TArgs> left, HostEvent<TArgs> right) => left.Combine(right);

    // --- [FILTERS]

    public HostEvent<TOut> Choose<TOut>(Func<TArgs, Option<TOut>> pick) => new(Label, deliver => Subscribe(args => pick(args).Iter(deliver)));

    public HostEvent<TOut> Choose<TOut>(Func<TArgs, Seq<TOut>> pick) => new(Label, deliver => Subscribe(args => pick(args).Iter(deliver)));

    public HostEvent<Unit> Signal() => Choose(static _ => Some(unit));

    public HostEvent<TArgs> Distinct<TKey, TMark>(Func<TArgs, TKey> key, Func<TArgs, TMark> mark) where TKey : notnull
        => new(Label, deliver => atomIO((Marks: HashMap<TKey, TMark>(), Fresh: false)).Bind(seen => Choose(args => {
            TKey id = key(args);
            TMark next = mark(args);
            return Conversions.Present(seen.Swap(held => held.Marks.Find(id) == Some(next)
                ? (held.Marks, false)
                : (held.Marks.AddOrUpdate(id, next), true)).Fresh, args);
        }).Subscribe(deliver)));

    public HostEvent<Seq<TArgs>> PerTurn()
        => new(Label, deliver => Scopes.Attached(
            MainLoop.Gathered(Seq<TArgs>(), static (Seq<TArgs> rows, TArgs args) => rows.Add(args), rows => IO.lift(() => deliver(rows)))
                .Bind(post => Subscribe(args => post(args).Run()))));

    public DocumentEvent<TArgs> Documented(Func<TArgs, Option<uint>> document) => new(Label, Subscribe, document);

    // --- [DELIVERY]

    public IO<Unit> Within(Func<TArgs, IO<Unit>> react, Delivery delivery = Delivery.Raised)
        => Scopes.Attached(
            from scope in IO.env
            from owner in IO.lift(static () => Session.Current.ToOption())
            from live in Scopes.Acquired(atomIO(value: true), static held => held.SwapIO(static _ => false).Map(unit))
            from subscribed in Subscribe(args => {
                IO<Unit> reaction = live.ValueIO.Bind(active => active ? react(args) : unitIO).Scoped(Some(scope));
                IO<Unit> run = IO.lift(() => ignore(owner.Match(Some: session => session.Run(reaction, Label), None: () => Session.Run(reaction, Label))));
                ignore((delivery switch {
                    Delivery.Raised when !RhinoApp.InvokeRequired => run,
                    Delivery.Raised or Delivery.Posted => MainLoop.Post(run),
                    Delivery.Started => MainLoop.Post(IO.lift(() => ignore(owner.Match(
                        Some: session => session.StartAsync(reaction, Label),
                        None: () => Session.StartAsync(reaction, Label))))),
                }).Run());
            })
            select unit);

    public IO<Source<TArgs>> OpenFeed() => OpenFeedFrom(static () => Channel.CreateUnbounded<TArgs>());

    public IO<Source<TArgs>> OpenFeed(BoundedChannelOptions options) => OpenFeedFrom(() => Channel.CreateBounded<TArgs>(options));

    public Source<TArgs> Feed => new(SourceT.liftIO<IO, Source<TArgs>>(OpenFeed()).Bind(static source => source.runSource));

    public Source<TArgs> FeedOf(BoundedChannelOptions options) => new(SourceT.liftIO<IO, Source<TArgs>>(OpenFeed(options)).Bind(static source => source.runSource));

    private IO<Source<TArgs>> OpenFeedFrom(Func<Channel<TArgs>> create)
        => Scopes.Attached(Scopes.Acquired(IO.lift(create), static channel => IO.lift(() => ignore(channel.Writer.TryComplete())))
            .Bind(channel => Subscribe(args => ignore(channel.Writer.TryWrite(args)
                || channel.Writer.TryComplete(Fault.Of(RhinoReason.Busy, Label).ToException()))).Map(_ => Source.lift(channel))));
}

public record DocumentEvent<TArgs>(string Label, Func<Action<TArgs>, IO<Unit>> Subscribe, Func<TArgs, Option<uint>> Document)
    : HostEvent<TArgs>(Label, Subscribe) {
    public DocumentEvent<TArgs> In(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        return Choose(args => Conversions.Present(Document(args) == Some(serial), args)).Documented(_ => Some(serial));
    }

    public HostEvent<uint> Marks() => Choose(Document);
}

public sealed record WatchedEvent<TArgs>(string Label, Func<HeadlessSources, Action<TArgs>, IO<Unit>> Watch, Func<TArgs, Option<uint>> Document)
    : DocumentEvent<TArgs>(Label, react => Watch(HeadlessSources.Application, react), Document) {
    public Func<HeadlessSources, Action<TArgs>, IO<Unit>> Watch { get; } = Watch;

    public DocumentEvent<TArgs> WithHeadless(HeadlessSources sources = HeadlessSources.All) => new(Label, deliver => Watch(sources, deliver), Document);
}

public sealed record HostQuestion<TArgs, TAnswer>(string Label, Func<HeadlessSources, Func<TArgs, TAnswer>, IO<Unit>> Attach) {
    public IO<Unit> Answer(Func<TArgs, TAnswer> answer, HeadlessSources headless = HeadlessSources.Application) => Attach(headless, answer);
}

public sealed record NamedCallback(string Name) {
    private const string HandledEntry = "handled";

    public IO<Unit> Register(Func<NamedParametersEventArgs, IO<Unit>> react)
        => Scopes.Acquired(IO.lift(() =>
                from valid in Fault.Unless(!string.IsNullOrEmpty(Name) && !Name.Contains('\0', StringComparison.Ordinal), RhinoReason.Unqualified, Name)
                from free in Fault.Unless(Native.NamedCallbacks(owner: null)?.ContainsKey(Name) is not true, RhinoReason.Taken, Name)
                let handler = new EventHandler<NamedParametersEventArgs>((_, args) => ignore(Session.Run(
                    (IO.lift(() => react(args)).Flatten() >> IO.lift(() => args.Set(HandledEntry, value: true))).OnMainThread, Name)))
                from registered in Try.lift(() => HostUtils.RegisterNamedCallback(Name, handler)).Run().MapFail(error => Remove(handler).Return(error))
                select handler).OnMainThread,
            handler => IO.lift(() => Remove(handler)).OnMainThread).Map(unit);

    private Unit Remove(EventHandler<NamedParametersEventArgs> handler)
        => ReferenceEquals(Native.NamedCallbacks(owner: null)?.GetValueOrDefault(Name), handler) ? fun(() => HostUtils.RemoveNamedCallback(Name))() : unit;

    public static Option<Unit> Handled(NamedParametersEventArgs args) => Conversions.Present(args.TryGetBool(HandledEntry, out bool handled) && handled, unit);

    public IO<T> Call<T>(Action<NamedParametersEventArgs> arguments, Func<NamedParametersEventArgs, Option<T>> read)
        => (from args in use(static () => new NamedParametersEventArgs())
            from entered in IO.lift(() => arguments(args))
            from executed in IO.lift(() => Fault.Unless(HostUtils.ExecuteNamedCallback(Name, args), RhinoReason.Declined, Name))
            from value in IO.lift(Conversions.Required(read(args), subject: Name))
            select value).Bracket().OnMainThread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostEvent {
    public static HostEvent<TArgs> Empty<TArgs>() => new("", static _ => unitIO);

    public static HostEvent<TArgs> Of<TArgs>(Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove,
        [CallerArgumentExpression(nameof(add))] string label = "", bool mainThread = false)
        => Of<EventHandler<TArgs>, TArgs>(add, remove, static deliver => (_, args) => deliver(args), label, mainThread);

    public static HostEvent<TArgs> Of<THandler, TArgs>(Action<THandler> add, Action<THandler> remove, Func<Action<TArgs>, THandler> adapt,
        [CallerArgumentExpression(nameof(add))] string label = "", bool mainThread = false) where THandler : Delegate {
        IO<T> Placed<T>(IO<T> work) => mainThread ? work.OnMainThread : work;
        return new(label, deliver => Scopes.Acquired(Placed(IO.lift(() => {
            Atom<bool> live = Atom(value: true);
            THandler handler = adapt(args => ignore(Try.lift(() => Conversions.Present(live.Value, args).Iter(deliver))
                .Run().IfFail(error => Session.Failed(error, label))));
            add(handler);
            return (Handler: handler, Live: live);
        })), held => Placed(IO.lift(() => {
            held.Live.Swap(static _ => false);
            remove(held.Handler);
        }))).Map(unit));
    }

    public static HostEvent<T> Of<T>(Atom<T> cell, [CallerArgumentExpression(nameof(cell))] string label = "")
        => Of<AtomChangedEvent<T>, T>(handler => cell.Change += handler, handler => cell.Change -= handler, static deliver => deliver.Invoke, label);

    public static HostEvent<T> Of<T>(Ref<T> cell, [CallerArgumentExpression(nameof(cell))] string label = "")
        => Of<AtomChangedEvent<T>, T>(handler => cell.Change += handler, handler => cell.Change -= handler, static deliver => deliver.Invoke, label);

    public static HostEvent<T> Of<T>(Source<T> source, [CallerArgumentExpression(nameof(source))] string label = "")
        => new(label, deliver => Scopes.Forked(source.ReduceIO(unit, (_, value) =>
                (IO.lift(() => deliver(value)) | @catch(error => IO.lift(() => Session.Failed(error, label)))).Map(static _ => Reduced.Continue(unit))))
            .Map(static _ => unit));
}
