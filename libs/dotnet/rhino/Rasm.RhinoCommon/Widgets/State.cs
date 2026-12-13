using Rasm.RhinoCommon.Document.Units;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct EditArgument(string Text, Option<Guid> Object, Point3d At);

public readonly record struct StateEdit {
    internal uint Index { get; init; }
}

public sealed class WidgetState<T> {

    // --- [STATE]

    private readonly Func<string, Measure, Action<T, Span<double>>, Func<T, ReadOnlySpan<double>, Fin<T>>, uint> _declare;
    private readonly Func<Func<T, EditArgument, IO<Func<T, Fin<T>>>>, StateEdit> _edit;
    private T Initial { get; }
    private bool Pressed { get; }
    private Option<Error> Refusal { get; }
    private readonly Func<Unit> _read;

    internal WidgetState(
        T value,
        UnitsAndTolerances tolerances,
        bool held,
        Option<Error> refused,
        Func<Unit> read,
        Func<string, Measure, Action<T, Span<double>>, Func<T, ReadOnlySpan<double>, Fin<T>>, uint> declare,
        Func<Func<T, EditArgument, IO<Func<T, Fin<T>>>>, StateEdit> edit)
        => (Initial, Tolerances, Pressed, Refusal, _read, _declare, _edit) = (value, tolerances, held, refused, read, declare, edit);

    public T Value => Observed(Initial);

    public UnitsAndTolerances Tolerances { get; }

    public bool Held => Observed(Pressed);

    public Option<Error> Refused => Observed(Refusal);

    private TValue Observed<TValue>(TValue value) {
        _ = _read();
        return value;
    }

    // --- [DECLARATIONS]

    public Property<TValue> Property<TValue>(string caption, Measure<TValue> measure, Func<T, TValue> get, Func<T, TValue, Fin<T>> set)
        => new(measure, _declare(caption, measure, (state, values) => measure.Write(get(state), values), (state, values) => set(state, measure.Read(values))), caption);

    public StateEdit Press(Func<T, Fin<T>> set) => _edit((_, _) => IO.pure(set));

    public StateEdit Run(Func<T, IO<T>> run) => _edit((state, _) => run(state).Map(Replaced));

    public StateEdit Entry(Func<T, string, Fin<T>> set) => _edit((_, given) => IO.pure<Func<T, Fin<T>>>(state => set(state, given.Text)));

    public StateEdit Dropped(Func<T, Option<Guid>, Point3d, IO<T>> run) => _edit((state, given) => run(state, given.Object, given.At).Map(Replaced));

    private static Func<T, Fin<T>> Replaced(T next) => _ => next;

    // --- [COMPOSITION]

    public WidgetState<TValue> Zoom<TValue>(Func<T, TValue> get, Func<T, TValue, Fin<T>> set) => Zoomed(get(Value), get, set);

    public Seq<WidgetState<TItem>> Items<TItem>(Func<T, Seq<TItem>> get, Func<T, Seq<TItem>, Fin<T>> set)
        => get(Value).Map((item, index) => Zoomed(
            item,
            state => get(state)[index],
            (state, changed) => get(state) switch {
                var items => set(state, items.Take(index) + changed + items.Skip(index + 1)),
            }));

    public Option<WidgetState<TValue>> Maybe<TValue>(Func<T, Option<TValue>> get, Func<T, Option<TValue>, Fin<T>> set)
        => get(Value).Map(item => Zoomed(item, state => get(state).IfNone(item), (state, changed) => set(state, Some(changed))));

    private WidgetState<TValue> Zoomed<TValue>(TValue value, Func<T, TValue> get, Func<T, TValue, Fin<T>> set)
        => new(value, Tolerances, Pressed, Refusal, _read,
            (caption, measure, read, change) => _declare(caption, measure, (state, values) => read(get(state), values), (state, values) => change(get(state), values).Bind(part => set(state, part))),
            run => _edit((state, given) => run(get(state), given).Map<Func<T, Fin<T>>>(change => whole => change(get(whole)).Bind(part => set(whole, part)))));
}
