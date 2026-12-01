using Rasm.Rhino.Document.Units;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct EditArgument(string Text, Option<Guid> Object, Point3d At);

public readonly record struct StateEdit {
    internal uint Index { get; init; }
}

public sealed class WidgetState<T> {

    // --- [STATE]

    private readonly Func<string, Measure, Action<T, Span<double>>, Func<T, ReadOnlySpan<double>, Fin<T>>, uint> declare;
    private readonly Func<Func<T, EditArgument, IO<Func<T, Fin<T>>>>, StateEdit> edit;
    private readonly Func<bool> held;

    internal WidgetState(
        T value,
        UnitsAndTolerances tolerances,
        Func<bool> held,
        Option<Error> refused,
        Func<string, Measure, Action<T, Span<double>>, Func<T, ReadOnlySpan<double>, Fin<T>>, uint> declare,
        Func<Func<T, EditArgument, IO<Func<T, Fin<T>>>>, StateEdit> edit) =>
        (Value, Tolerances, this.held, Refused, this.declare, this.edit) = (value, tolerances, held, refused, declare, edit);

    public T Value { get; }

    public UnitsAndTolerances Tolerances { get; }

    public bool Held => held();

    public Option<Error> Refused { get; }

    // --- [DECLARATIONS]

    public Property<A> Property<A>(string caption, Measure<A> measure, Func<T, A> get, Func<T, A, Fin<T>> set) =>
        new(measure, declare(caption, measure, (state, values) => measure.Write(get(state), values), (state, values) => set(state, measure.Read(values))), caption);

    public StateEdit Press(Func<T, Fin<T>> set) => edit((_, _) => IO.pure(set));

    public StateEdit Run(Func<T, IO<T>> run) => edit((state, _) => run(state).Map(Replaced));

    public StateEdit Entry(Func<T, string, Fin<T>> set) => edit((_, given) => IO.pure<Func<T, Fin<T>>>(state => set(state, given.Text)));

    public StateEdit Dropped(Func<T, Option<Guid>, Point3d, IO<T>> run) => edit((state, given) => run(state, given.Object, given.At).Map(Replaced));

    private static Func<T, Fin<T>> Replaced(T next) => _ => next;

    // --- [COMPOSITION]

    public WidgetState<A> Zoom<A>(Func<T, A> get, Func<T, A, Fin<T>> set) => Zoomed(get(Value), get, set);

    public Seq<WidgetState<A>> Items<A>(Func<T, Seq<A>> get, Func<T, Seq<A>, Fin<T>> set) =>
        get(Value).Map((item, index) => Zoomed(
            item,
            state => get(state)[index],
            (state, changed) => get(state) switch {
                var items => set(state, items.Take(index) + changed + items.Skip(index + 1)),
            }));

    public Option<WidgetState<A>> Maybe<A>(Func<T, Option<A>> get, Func<T, Option<A>, Fin<T>> set) =>
        get(Value).Map(item => Zoomed(item, state => get(state).IfNone(item), (state, changed) => set(state, Some(changed))));

    private WidgetState<A> Zoomed<A>(A value, Func<T, A> get, Func<T, A, Fin<T>> set) =>
        new(value, Tolerances, held, Refused,
            (caption, measure, read, change) => declare(caption, measure, (state, values) => read(get(state), values), (state, values) => change(get(state), values).Bind(part => set(state, part))),
            run => edit((state, given) => run(get(state), given).Map<Func<T, Fin<T>>>(change => whole => change(get(whole)).Bind(part => set(whole, part)))));
}
