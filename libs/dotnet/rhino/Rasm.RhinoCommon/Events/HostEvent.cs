using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Delivery { Raised, Posted, Started, Latest }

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

    public static HostEvent<TArgs> operator |(HostEvent<TArgs> first, HostEvent<TArgs> other)
        => new(first.Label, deliver => Scopes.Attached(first.Subscribe(deliver)) | @catch(RhinoResults.NotCancelled, _ => other.Subscribe(deliver)));

    // --- [FILTERS]

    public HostEvent<TOut> Choose<TOut>(Func<TArgs, Option<TOut>> pick) => new(Label, deliver => Subscribe(args => pick(args).Iter(deliver)));
    public HostEvent<TOut> Choose<TOut>(Func<TArgs, Seq<TOut>> pick) => new(Label, deliver => Subscribe(args => pick(args).Iter(deliver)));

    public HostEvent<Unit> Signal(bool perTurn = false)
        => perTurn ? PerTurn(unit, static (_, _) => unit) : new(Label, deliver => Subscribe(_ => deliver(unit)));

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
                from subscribed in Subscribe(args => open.Value.Filter(held => ReferenceEquals(held.Scope, scope))
                    .Iter(held => toSeq(held.Listeners.Keys).Iter(key => Notify(scope, key, args)))).Scoped(Some(scope))
                from raced in open.Exchange(held => held.Match(
                    Some: shared => (shared.Scope, shared.Listeners.Add(token, deliver)),
                    None: () => (scope, HashMap((token, deliver)))))
                from dropped in when(raced.IsSome, IO.lift(scope.Dispose)).As()
                select unit, static scope => IO.lift(scope.Dispose));

        void Notify(EnvIO scope, object key, TArgs args)
            => ignore(Try.lift(() => open.Value.Filter(current => ReferenceEquals(current.Scope, scope))
                .Bind(current => current.Listeners.Find(key)).Iter(listener => listener(args))).Run().IfFail(error => Session.Failed(error, Label)));

        IO<Unit> Left(object token)
            => open.Exchange(held => held.Map(shared => (shared.Scope, Listeners: shared.Listeners.Remove(token))).Filter(static shared => !shared.Listeners.IsEmpty))
                .Bind(prior => prior.Filter(held => held.Listeners.Count is 1 && held.Listeners.ContainsKey(token)).Traverse(static held => IO.lift(held.Scope.Dispose)).As().Map(unit));
    }

    public DocumentEvent<TArgs> Documented(Func<TArgs, Option<uint>> document) => new(Label, Subscribe, document);

    // --- [DELIVERY]

    public IO<Unit> Within(Func<TArgs, IO<Unit>> react, Delivery delivery = Delivery.Raised)
        => delivery is Delivery.Latest
            ? Scopes.Attached(
                from scope in IO.env
                from working in Scopes.Acquired(IO.lift(static () => Ref(Option<Owned<ForkIO<Unit>>>.None)), static held => Scopes.Clear(held))
                let renewed = fun((TArgs args) => (Scopes.Clear(working) >> Scopes.Replace(working, Scopes.Forked(
                    react(args) | @catch(RhinoResults.NotCancelled, error => IO.lift(() => Session.Failed(error, Label))))).Map(unit)).Scoped(Some(scope)))
                from post in MainLoop.Mailbox<Unit, TArgs>(rows => rows.Find(unit).Traverse(renewed).As().Map(unit), Label)
                from subscribed in Subscribe(args => ignore(post(unit, args).Run()))
                select unit)
            : Scopes.Attached(
                from scope in IO.env
                from owner in Session.Owner
                from live in Scopes.Acquired(atomIO(value: true), static held => held.SwapIO(static _ => false).Map(unit))
                from subscribed in Subscribe(args => {
                    IO<Unit> reaction = live.ValueIO.Bind(active => active ? react(args) : unitIO).Scoped(Some(scope))
                        | @catch(error => error.Is(Errors.Cancelled) && !live.Value, static _ => unitIO);
                    IO<Unit> run = delivery is Delivery.Started
                        ? IO.lift(() => ignore(Session.StartAsync(reaction, Label, owner: owner)))
                        : IO.lift(() => ignore(Session.Run(reaction, Label, owner: owner)));
                    ignore((delivery is Delivery.Raised && !RhinoApp.InvokeRequired ? run : MainLoop.Post(run)).Run());
                })
                select unit);

    public IO<Source<TArgs>> OpenFeed(Option<BoundedChannelOptions> bounds = default)
        => Scopes.Attached(Scopes.Acquired(
                IO.lift(() => bounds.Match(Some: static options => Channel.CreateBounded<TArgs>(options), None: static () => Channel.CreateUnbounded<TArgs>())),
                static channel => IO.lift(() => ignore(channel.Writer.TryComplete())))
            .Bind(channel => Subscribe(args => ignore(channel.Writer.TryWrite(args)
                || channel.Writer.TryComplete(Fault.Of(RhinoReason.Busy, Label).ToException()))).Map(_ => Source.lift(channel))));

    public Source<TArgs> Feed => new(SourceT.liftIO<IO, Source<TArgs>>(OpenFeed()).Bind(static source => source.runSource));
}

public sealed record DocumentEvent<TArgs> : HostEvent<TArgs> {
    public Func<HeadlessSources, Option<uint>, Action<TArgs>, IO<Unit>> Watch { get; }
    public Func<TArgs, Option<uint>> Document { get; }

    public DocumentEvent(string label, Func<HeadlessSources, Option<uint>, Action<TArgs>, IO<Unit>> watch, Func<TArgs, Option<uint>> document,
        HeadlessSources sources = HeadlessSources.Application)
        : base(label, deliver => watch(sources, None, deliver)) => (Watch, Document) = (watch, document);

    public DocumentEvent(string label, Func<Action<TArgs>, IO<Unit>> subscribe, Func<TArgs, Option<uint>> document)
        : this(label, (sources, wanted, deliver) => Listen(sources, wanted, subscribe, document, deliver), document) { }

    internal static IO<Unit> Listen(HeadlessSources sources, Option<uint> wanted, Func<Action<TArgs>, IO<Unit>> subscribe,
        Func<TArgs, Option<uint>> document, Action<TArgs> deliver)
        => unitIO.Bind(_ => wanted.IsSome ? subscribe(args => Conversions.Present(document(args) == wanted, args).Iter(deliver))
            : !sources.HasFlag(HeadlessSources.Application) && RhinoApp.IsRunningHeadless ? unitIO
            : sources.HasFlag(HeadlessSources.Documents) ? subscribe(deliver)
            : subscribe(args => Conversions.Present(document(args).ForAll(static serial =>
                RhinoApp.IsOnMainThread && RhinoDoc.FromRuntimeSerialNumber(serial) is { IsHeadless: false }), args).Iter(deliver)));

    public static DocumentEvent<TArgs> operator |(DocumentEvent<TArgs> first, DocumentEvent<TArgs> other)
        => new(first.Label, (headless, wanted, deliver) => Scopes.Attached(first.Watch(headless, wanted, deliver))
            | @catch(RhinoResults.NotCancelled, _ => other.Watch(headless, wanted, deliver)), first.Document);

    public DocumentEvent<TArgs> In(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        return new(Label, (_, _, deliver) => Watch(HeadlessSources.All, Some(serial), deliver), _ => Some(serial));
    }

    public DocumentEvent<TArgs> WithHeadless(HeadlessSources sources = HeadlessSources.All) => new(Label, Watch, Document, sources);

    internal HostEvent<TArgs> Heard(HeadlessSources sources, Option<uint> wanted) => new(Label, deliver => Watch(sources, wanted, deliver));

    internal DocumentEvent<TArgs> Posted() => new(Label, (sources, wanted, deliver) =>
        Heard(sources, wanted).PerTurn().Choose(static batch => batch).Subscribe(deliver), Document);

    public HostEvent<uint> Marks() => Choose(Document);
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
            from attached in Scopes.Acquired(place(IO.lift(() => add(handler))), _ => live.SwapIO(static _ => false).Bind(_ => place(IO.lift(() => remove(handler)))))
            select unit);
}
