using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.ApplicationSettings;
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

    public HostEvent<Seq<TArgs>> PerTurn() => PerTurn(Seq<TArgs>(), static (rows, args) => rows.Add(args));

    public HostEvent<TBatch> PerTurn<TBatch>(TBatch empty, Func<TBatch, TArgs, TBatch> add)
        => new(Label, deliver => Scopes.Attached(MainLoop.Gathered(empty, add, batch => IO.lift(() => deliver(batch))).Bind(post => Subscribe(args => post(args).Run()))));

    public HostEvent<TArgs> Shared() {
        Ref<Option<(EnvIO Scope, HashMap<object, Action<TArgs>> Listeners)>> open = Ref(Option<(EnvIO, HashMap<object, Action<TArgs>>)>.None);
        return new(Label, deliver => Scopes.Acquired(
            from token in IO.lift(static () => new object())
            from prior in open.Exchange(held => held.Map(shared => (shared.Scope, shared.Listeners.Add(token, deliver))))
            from started in prior.IsSome ? unitIO : Started(token, deliver)
            select token, Left).Map(unit));

        IO<Unit> Started(object token, Action<TArgs> deliver)
            => IO.lift(static () => EnvIO.New(token: CancellationToken.None)).Transferring(scope =>
                from subscribed in Subscribe(args => open.Value.Iter(held => toSeq(held.Listeners.Values).Iter(listener => listener(args)))).Scoped(Some(scope))
                from raced in open.Exchange(held => held.Match(
                    Some: shared => (shared.Scope, shared.Listeners.Add(token, deliver)),
                    None: () => (scope, HashMap((token, deliver)))))
                from dropped in when(raced.IsSome, IO.lift(scope.Dispose)).As()
                select unit, static scope => IO.lift(scope.Dispose));

        IO<Unit> Left(object token)
            => open.Exchange(held => held.Map(shared => (shared.Scope, Listeners: shared.Listeners.Remove(token))).Filter(static shared => !shared.Listeners.IsEmpty))
                .Bind(prior => prior.Filter(held => held.Listeners.Count is 1 && held.Listeners.ContainsKey(token)).Traverse(static held => IO.lift(held.Scope.Dispose)).As().Map(unit));
    }

    public DocumentEvent<TArgs> Documented(Func<TArgs, Option<uint>> document) => new(Label, Subscribe, document);

    // --- [DELIVERY]

    public IO<Unit> Within(Func<TArgs, IO<Unit>> react, Delivery delivery = Delivery.Raised)
        => Scopes.Attached(
            from scope in IO.env
            from owner in Session.Owner
            from live in Scopes.Acquired(atomIO(value: true), static held => held.SwapIO(static _ => false).Map(unit))
            from subscribed in Subscribe(args => {
                IO<Unit> reaction = live.ValueIO.Bind(active => active ? react(args) : unitIO).Scoped(Some(scope))
                    .Catch(error => error.Is(Errors.Cancelled) && !live.Value, static _ => unitIO).As();
                IO<Unit> run = IO.lift(() => ignore(Session.RunIn(owner, reaction, Label)));
                ignore((delivery switch {
                    Delivery.Raised when !RhinoApp.InvokeRequired => run,
                    Delivery.Raised or Delivery.Posted => MainLoop.Post(run),
                    Delivery.Started => MainLoop.Post(IO.lift(() => ignore(Session.StartInAsync(owner, reaction, Label)))),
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
    public virtual DocumentEvent<TArgs> In(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        return Choose(args => Conversions.Present(Document(args) == Some(serial), args)).Documented(_ => Some(serial));
    }

    public HostEvent<uint> Marks() => Choose(Document);
}

public sealed record WatchedEvent<TArgs>(string Label, Func<HeadlessSources, Option<uint>, Action<TArgs>, IO<Unit>> Watch, Func<TArgs, Option<uint>> Document)
    : DocumentEvent<TArgs>(Label, deliver => Watch(HeadlessSources.Application, None, deliver), Document) {
    public Func<HeadlessSources, Option<uint>, Action<TArgs>, IO<Unit>> Watch { get; } = Watch;

    public DocumentEvent<TArgs> WithHeadless(HeadlessSources sources = HeadlessSources.All) => new(Label, deliver => Watch(sources, None, deliver), Document);

    public override DocumentEvent<TArgs> In(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        return new(Label, deliver => Watch(HeadlessSources.All, Some(serial), deliver), _ => Some(serial));
    }
}

public sealed record HostQuestion<TArgs, TAnswer>(string Label, Func<HeadlessSources, Option<uint>, Func<TArgs, TAnswer>, IO<Unit>> Attach) {
    public IO<Unit> Answer(Func<TArgs, TAnswer> answer, HeadlessSources headless = HeadlessSources.Application) => Attach(headless, None, answer);

    public IO<Unit> Answer(RhinoDoc doc, Func<TArgs, TAnswer> answer) => Attach(HeadlessSources.All, Some(doc.RuntimeSerialNumber), answer);
}

public enum AliasChange {
    Added = (int)rhino_alias_change.added,
    Deleted = (int)rhino_alias_change.deleted,
    Undeleted = (int)rhino_alias_change.undeleted,
    Modified = (int)rhino_alias_change.modified,
    Sorted = (int)rhino_alias_change.sorted,
    Current = (int)rhino_alias_change.current,
}

public closed record ApplicationEvent {
    public sealed record LazyTimer : ApplicationEvent;

    public sealed record ModelessDocumentChanged(Option<RhinoDoc> Current, uint PreviousSerial, Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record TargetDocumentChanged(Option<RhinoDoc> Current, uint PreviousSerial, Option<RhinoDoc> Previous) : ApplicationEvent;

    public sealed record AliasesChanged(AliasChange Change, int Index, Option<CommandAlias> Previous) : ApplicationEvent;

    public static EventFamily<ApplicationEvent> Events { get; } = new(nameof(ApplicationEvent),
        static change => change switch {
            ModelessDocumentChanged { Current: var current } => current.Bind(static document => Conversions.Serial(document)),
            TargetDocumentChanged { Current: var current } => current.Bind(static document => Conversions.Serial(document)),
            LazyTimer or AliasesChanged => None,
        },
        EventRow.Of<ApplicationEvent, LazyTimer>(rhino_event_flags.lazy_timer, static _ => Some(new LazyTimer())),
        EventRow.Of<ApplicationEvent, RaisedEvent.OfDocument, ModelessDocumentChanged>(rhino_event_flags.modeless_user_interface_doc_changed,
            static raised => Some(new ModelessDocumentChanged(raised.Document, raised.PreviousSerial, raised.Previous))),
        EventRow.Of<ApplicationEvent, RaisedEvent.OfDocument, TargetDocumentChanged>(rhino_event_flags.target_doc_changed,
            static raised => Some(new TargetDocumentChanged(raised.Document, raised.PreviousSerial, raised.Previous))),
        EventRow.Of<ApplicationEvent, RaisedEvent.OfAlias, AliasesChanged>(rhino_event_flags.alias_table,
            static raised => Some(new AliasesChanged((AliasChange)raised.Change, raised.Index, raised.Previous))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostEvent {
    public static HostEvent<TArgs> Empty<TArgs>() => new("", static _ => unitIO);

    public static HostEvent<Unit> Of(Action<EventHandler> add, Action<EventHandler> remove, [CallerArgumentExpression(nameof(add))] string label = "")
        => Of<EventHandler, Unit>(add, remove, static deliver => (_, _) => deliver(unit), label);

    public static HostEvent<TArgs> Of<TArgs>(Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, [CallerArgumentExpression(nameof(add))] string label = "")
        => Of<EventHandler<TArgs>, TArgs>(add, remove, static deliver => (_, args) => deliver(args), label);

    public static HostEvent<TArgs> Of<THandler, TArgs>(
        Action<THandler> add, Action<THandler> remove, Func<Action<TArgs>, THandler> adapt, [CallerArgumentExpression(nameof(add))] string label = "") where THandler : Delegate
        => Attached(add, remove, adapt, static work => work.OnMainThread, label);

    public static HostEvent<T> Of<T>(Atom<T> cell, [CallerArgumentExpression(nameof(cell))] string label = "")
        => Attached<AtomChangedEvent<T>, T>(handler => cell.Change += handler, handler => cell.Change -= handler, static deliver => deliver.Invoke, static work => work, label);

    public static HostEvent<T> Of<T>(Ref<T> cell, [CallerArgumentExpression(nameof(cell))] string label = "")
        => Attached<AtomChangedEvent<T>, T>(handler => cell.Change += handler, handler => cell.Change -= handler, static deliver => deliver.Invoke, static work => work, label);

    public static HostEvent<T> Of<T>(Source<T> source, [CallerArgumentExpression(nameof(source))] string label = "")
        => new(label, deliver => Scopes.Forked(source.ReduceIO(unit, (_, value) =>
                (IO.lift(() => deliver(value)) | @catch(error => IO.lift(() => Session.Failed(error, label)))).Map(static _ => Reduced.Continue(unit))))
            .Map(static _ => unit));

    private static HostEvent<TArgs> Attached<THandler, TArgs>(
        Action<THandler> add, Action<THandler> remove, Func<Action<TArgs>, THandler> adapt, Func<IO<Unit>, IO<Unit>> place, string label) where THandler : Delegate
        => new(label, deliver =>
            from live in atomIO(value: true)
            let handler = adapt(args => ignore(Try.lift(() => Conversions.Present(live.Value, args).Iter(deliver)).Run().IfFail(error => Session.Failed(error, label))))
            from attached in Scopes.Acquired(place(IO.lift(() => add(handler))), _ => live.SwapIO(static _ => false) >> place(IO.lift(() => remove(handler))))
            select unit);
}

public static class ApplicationEvents {
    public static HostEvent<Unit> Initialized { get; } = HostEvent.Of(static h => RhinoApp.Initialized += h, static h => RhinoApp.Initialized -= h);

    public static HostEvent<Unit> Closing { get; } = HostEvent.Of(static h => RhinoApp.Closing += h, static h => RhinoApp.Closing -= h);

    public static HostEvent<Unit> EscapeKeyPressed { get; } = HostEvent.Of(static h => RhinoApp.EscapeKeyPressed += h, static h => RhinoApp.EscapeKeyPressed -= h);

    public static HostEvent<Unit> MainLoop { get; } = HostEvent.Of(static h => RhinoApp.MainLoop += h, static h => RhinoApp.MainLoop -= h);

    public static HostEvent<Unit> RendererChanged { get; } = HostEvent.Of(static h => RhinoApp.RendererChanged += h, static h => RhinoApp.RendererChanged -= h);

    public static HostEvent<LicenseStateChangedEventArgs> LicenseStateChanged { get; } =
        HostEvent.Of<LicenseStateChangedEventArgs>(static h => RhinoApp.LicenseStateChanged += h, static h => RhinoApp.LicenseStateChanged -= h);
}
