using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Delivery { Raised, Posted, Started }

[Flags]
public enum HeadlessSources : uint {
    None = (uint)rasm_rhino_headless_flags.none,
    Documents = (uint)rasm_rhino_headless_flags.documents,
    Application = (uint)rasm_rhino_headless_flags.application,
    All = Documents | Application,
}

// --- [MODELS] --------------------------------------------------------------------------

public record HostEvent<TArgs>(string Label, Func<Action<TArgs>, IO<Unit>> Subscribe) : Monoid<HostEvent<TArgs>>, IObservable<TArgs> {

    // --- [COMBINATION]

    public static HostEvent<TArgs> Empty { get; } = new(string.Empty, static _ => unitIO);

    public HostEvent<TArgs> Combine(HostEvent<TArgs> other)
        => new(string.Join(" | ", Seq(Label, other.Label).Filter(static label => label.Length > 0)), deliver => Subscribe(deliver).Bind(_ => other.Subscribe(deliver)));

    public static HostEvent<TArgs> operator +(HostEvent<TArgs> left, HostEvent<TArgs> right) => left.Combine(right);

    // --- [REACTIONS]

    public IO<Unit> Within(Func<TArgs, IO<Unit>> react, Delivery delivery = Delivery.Raised)
        => from live in IO.lift(static () => Atom(true))
           from subscribed in Subscribe(args => Reacted(live.ValueIO.Bind(on => when(on, react(args)).As()), delivery).Run())
           from released in Products.Released(IO.lift(() => ignore(live.Swap(static _ => false))))
           select unit;

    private IO<Unit> Reacted(IO<Unit> reaction, Delivery delivery)
        => (delivery, RhinoApp.InvokeRequired) switch {
            (Delivery.Raised, false) => IO.lift(() => ignore(Session.Run(reaction, Label))),
            (Delivery.Raised, true) or (Delivery.Posted, _) => MainLoop.Post(IO.lift(() => ignore(Session.Run(reaction, Label)))),
            (Delivery.Started, _) => MainLoop.Post(IO.lift(() => ignore(Session.Start(reaction, Label)))),
        };

    // --- [FILTERS]

    public HostEvent<TOut> Choose<TOut>(Func<TArgs, Option<TOut>> pick) => new(Label, deliver => Subscribe(args => pick(args).Iter(deliver)));

    public HostEvent<Unit> Signal => Choose(static _ => Some(unit));

    public HostEvent<TArgs> Distinct<TKey, TMark>(Func<TArgs, TKey> key, Func<TArgs, TMark> mark) where TKey : notnull
        => new(Label, deliver => IO.lift(static () => Atom((Marks: HashMap<TKey, TMark>(), Repeated: false)))
            .Bind(seen => Choose(args => Some((Args: args, Key: key(args), Mark: mark(args))))
                .Choose(marked => Conversions.Present(
                    !seen.Swap(held => (held.Marks.AddOrUpdate(marked.Key, marked.Mark), held.Marks.Find(marked.Key) == Some(marked.Mark))).Repeated, marked.Args))
                .Subscribe(deliver)));

    public HostEvent<Seq<TArgs>> PerTurn
        => new(Label, deliver => IO.lift(static () => Atom((Rows: Seq<TArgs>(), Prior: Seq<TArgs>())))
            .Bind(pending => Subscribe(args => when(
                    pending.Swap(held => (held.Rows.Add(args), held.Rows)).Prior.IsEmpty,
                    MainLoop.Post(IO.lift(() => deliver(pending.Swap(static held => (Seq<TArgs>(), held.Rows)).Prior))))
                .As().Run())));

    // --- [PROJECTIONS]

    public DocumentEvent<TArgs> Documented(Func<TArgs, Option<uint>> document) => new(Label, Subscribe, document);

    public Source<TArgs> Source => LanguageExt.Source.lift<TArgs>(this);

    IDisposable IObservable<TArgs>.Subscribe(IObserver<TArgs> observer) {
        EnvIO scope = EnvIO.New(token: CancellationToken.None);
        return (Subscribe(observer.OnNext).Scoped(scope).Map(_ => scope)
            | @catch(error => IO.lift(scope.Dispose) >> IO.lift(() => observer.OnError(error.ToException())) >> IO.pure(scope))).Run();
    }
}

public record DocumentEvent<TArgs>(string Label, Func<Action<TArgs>, IO<Unit>> Subscribe, Func<TArgs, Option<uint>> Document)
    : HostEvent<TArgs>(Label, Subscribe) {
    public DocumentEvent<TArgs> In(RhinoDoc doc)
        => Choose(args => Document(args).Filter(serial => serial == doc.RuntimeSerialNumber).Map(_ => args)).Documented(Document);

    public HostEvent<uint> Marks => Choose(Document);
}

public sealed record WatchedEvent<TArgs>(string Label, Func<HeadlessSources, Action<TArgs>, IO<Unit>> Watch, Func<TArgs, Option<uint>> Document)
    : DocumentEvent<TArgs>(Label, react => Watch(HeadlessSources.Application, react), Document) {
    public DocumentEvent<TArgs> WithHeadless(HeadlessSources sources = HeadlessSources.All) => new(Label, deliver => Watch(sources, deliver), Document);
}

public sealed record HostQuestion<TArgs, TAnswer>(string Label, Func<HeadlessSources, Func<TArgs, TAnswer>, IO<Unit>> Attach) {
    public IO<Unit> Answer(Func<TArgs, TAnswer> answer, HeadlessSources headless = HeadlessSources.Application) => Attach(headless, answer);
}

public sealed record NamedCallback(string Name) {

    // --- [REGISTRY]

    private const string HandledEntry = "handled";

    [UnsafeAccessor(UnsafeAccessorKind.StaticField, Name = "_namedCallbacks")]
    private static extern ref Dictionary<string, EventHandler<NamedParametersEventArgs>> Handlers([UnsafeAccessorType("Rhino.Runtime.HostUtils, RhinoCommon")] object? owner);

    public IO<Unit> Register(Func<NamedParametersEventArgs, IO<Unit>> react)
        => IO.lift(() => Fault.Unless(!Handlers(owner: null).ContainsKey(Name), RhinoReason.Taken, Name))
        >> HostEvent.Of<NamedParametersEventArgs>(
                handler => HostUtils.RegisterNamedCallback(Name, handler),
                handler => ignore(((ICollection<KeyValuePair<string, EventHandler<NamedParametersEventArgs>>>)Handlers(owner: null)).Remove(new(Name, handler))),
                Name)
            .Within(args => react(args) >> IO.lift(() => args.Set(HandledEntry, value: true)));

    public static Option<Unit> Handled(NamedParametersEventArgs args) => Conversions.Present(args.TryGetBool(HandledEntry, out bool handled) && handled, unit);

    // --- [CALLS]

    public IO<T> Call<T>(Action<NamedParametersEventArgs> arguments, Func<NamedParametersEventArgs, Option<T>> read)
        => (from args in use(static () => new NamedParametersEventArgs())
            from entered in IO.lift(() => arguments(args))
            from executed in IO.lift(() => Fault.Unless(HostUtils.ExecuteNamedCallback(Name, args), RhinoReason.Declined, Name))
            from value in IO.lift(Conversions.Required(read(args), subject: Name))
            select value).Bracket();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostEvent {

    // --- [HANDLERS]

    public static HostEvent<TArgs> Of<TArgs>(
        Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, [CallerArgumentExpression(nameof(add))] string label = "")
        => Of<EventHandler<TArgs>, TArgs>(add, remove, static deliver => (_, args) => deliver(args), label);

    public static HostEvent<TArgs> Of<THandler, TArgs>(Action<THandler> add, Action<THandler> remove, Func<Action<TArgs>, THandler> adapt,
        [CallerArgumentExpression(nameof(add))] string label = "") where THandler : Delegate
        => new(label, deliver => IO.lift(() => adapt(Guarded(deliver, label)))
            .Bind(handler => Products.Acquired(IO.lift(() => add(handler)), _ => IO.lift(() => remove(handler)))));

    private static Action<TArgs> Guarded<TArgs>(Action<TArgs> deliver, string label)
        => args => Try.lift(() => deliver(args)).Run().IfFail(error => Session.Failed(error, label));

    // --- [CELLS]

    public static HostEvent<T> Of<T>(Atom<T> cell, [CallerArgumentExpression(nameof(cell))] string label = "")
        => Of<AtomChangedEvent<T>, T>(handler => cell.Change += handler, handler => cell.Change -= handler, static deliver => deliver.Invoke, label);

    public static HostEvent<T> Of<T>(Ref<T> cell, [CallerArgumentExpression(nameof(cell))] string label = "")
        => Of<AtomChangedEvent<T>, T>(handler => cell.Change += handler, handler => cell.Change -= handler, static deliver => deliver.Invoke, label);

    // --- [STREAMS]

    public static HostEvent<T> Of<T>(Source<T> source, [CallerArgumentExpression(nameof(source))] string label = "")
        => new(label, deliver => Products.Forked(source.ReduceIO(unit, (_, value) =>
                (IO.lift(() => deliver(value)) | @catch(error => IO.lift(() => Session.Failed(error, label)))).Map(static _ => Reduced.Continue(unit))))
            .Map(static _ => unit));
}
