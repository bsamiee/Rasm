using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Delivery { Raised, Posted, Started }

[Flags]
public enum HeadlessSources {
    None = (int)rasm_rhino_headless_flags.none,
    Documents = (int)rasm_rhino_headless_flags.documents,
    Application = (int)rasm_rhino_headless_flags.application,
    All = Documents | Application,
}

// --- [MODELS] --------------------------------------------------------------------------

public record HostEvent<TArgs>(string Label, Func<Action<TArgs>, IO<Unit>> Subscribe) : Monoid<HostEvent<TArgs>> {

    // --- [COMBINATION]

    static HostEvent<TArgs> Monoid<HostEvent<TArgs>>.Empty => Empty;

    protected static HostEvent<TArgs> Empty => HostEvent.Empty<TArgs>();

    public HostEvent<TArgs> Combine(HostEvent<TArgs> other)
        => new(string.Join(" | ", Seq(Label, other.Label).Filter(static label => label.Length > 0)), deliver => Subscribe(deliver).Bind(_ => other.Subscribe(deliver)));

    public static HostEvent<TArgs> operator +(HostEvent<TArgs> left, HostEvent<TArgs> right) => left.Combine(right);

    // --- [REACTIONS]

    public IO<Unit> Within(Func<TArgs, IO<Unit>> react, Delivery delivery = Delivery.Raised)
        => from live in IO.lift(static () => Atom(value: true))
           from subscribed in Subscribe(args => Reacted(live.ValueIO.Bind(active => when(active, react(args)).As()), delivery).Run())
           from released in Products.Released(() => live.Swap(static _ => false))
           select unit;

    private IO<Unit> Reacted(IO<Unit> reaction, Delivery delivery)
        => (delivery, RhinoApp.InvokeRequired) switch {
            (Delivery.Raised, false) => IO.lift(() => ignore(Session.Run(reaction, Label))),
            (Delivery.Raised, true) or (Delivery.Posted, _) => MainLoop.Post(IO.lift(() => ignore(Session.Run(reaction, Label)))),
            (Delivery.Started, _) => MainLoop.Post(IO.lift(() => ignore(Session.StartAsync(reaction, Label)))),
        };

    // --- [FILTERS]

    public HostEvent<TOut> Choose<TOut>(Func<TArgs, Option<TOut>> pick) => new(Label, deliver => Subscribe(args => pick(args).Iter(deliver)));

    public HostEvent<Unit> Signal => Choose(static _ => Some(unit));

    public HostEvent<TArgs> Distinct<TKey, TMark>(Func<TArgs, TKey> key, Func<TArgs, TMark> mark) where TKey : notnull
        => new(Label, deliver => IO.lift(static () => Atom((Marks: HashMap<TKey, TMark>(), Fresh: false)))
            .Bind(seen => Choose(args => Conversions.Present(
                    seen.Swap(held => (held.Marks.AddOrUpdate(key(args), mark(args)), held.Marks.Find(key(args)) != Some(mark(args)))).Fresh, args))
                .Subscribe(deliver)));

    public HostEvent<Seq<TArgs>> PerTurn
        => new(Label, deliver => MainLoop.Gathered(Seq<TArgs>(), static (Seq<TArgs> rows, TArgs args) => rows.Add(args), rows => IO.lift(() => deliver(rows)))
            .Bind(post => Subscribe(args => post(args).Run())));

    // --- [PROJECTIONS]

    public DocumentEvent<TArgs> Documented(Func<TArgs, Option<uint>> document) => new(Label, Subscribe, document);

    public Source<TArgs> Feed => Source.lift<TArgs>(new Observed(this));

    private sealed class Observed(HostEvent<TArgs> source) : IObservable<TArgs> {
        public IDisposable Subscribe(IObserver<TArgs> observer)
            => (from scope in IO.lift(static () => EnvIO.New(token: CancellationToken.None))
                from subscribed in source.Subscribe(observer.OnNext).Scoped(scope)
                    | @catch(error => IO.lift(scope.Dispose) >> IO.lift(() => observer.OnError(error.ToException())))
                select scope).Run();
    }
}

public record DocumentEvent<TArgs>(string Label, Func<Action<TArgs>, IO<Unit>> Subscribe, Func<TArgs, Option<uint>> Document)
    : HostEvent<TArgs>(Label, Subscribe) {
    public DocumentEvent<TArgs> In(RhinoDoc doc) => Choose(args => Conversions.Present(Document(args) == Some(doc.RuntimeSerialNumber), args)).Documented(Document);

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

    // --- [EMPTY]

    public static HostEvent<TArgs> Empty<TArgs>() => new("", static _ => unitIO);

    // --- [HANDLERS]

    public static HostEvent<TArgs> Of<TArgs>(
        Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, [CallerArgumentExpression(nameof(add))] string label = "")
        => Of<EventHandler<TArgs>, TArgs>(add, remove, static deliver => (_, args) => deliver(args), label);

    public static HostEvent<TArgs> Of<THandler, TArgs>(Action<THandler> add, Action<THandler> remove, Func<Action<TArgs>, THandler> adapt,
        [CallerArgumentExpression(nameof(add))] string label = "") where THandler : Delegate
        => new(label, deliver => IO.lift(() => adapt(args => ignore(Try.lift(() => deliver(args)).Run().IfFail(error => Session.Failed(error, label)))))
            .Bind(handler => Products.Acquired(IO.lift(() => add(handler)), _ => IO.lift(() => remove(handler)))));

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
