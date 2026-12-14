using Rasm.RhinoCommon.Document.Units;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct EditArgument(string Text, Option<Guid> Object, Point3d At);

public readonly record struct StateEdit {
    internal uint Index { get; init; }
}

internal sealed class StateReading(UnitsAndTolerances tolerances, bool held, Option<Error> refused) {
    public UnitsAndTolerances Tolerances { get; } = tolerances;

    public bool Observed { get; private set; }

    public bool Held => Observing(held);

    public Option<Error> Refused => Observing(refused);

    public TValue Observing<TValue>(TValue value) {
        Observed = true;
        return value;
    }
}

public sealed class WidgetState<T> {

    // --- [STATE]

    private readonly T _value;
    private readonly StateReading _reading;
    private readonly Func<Declaration<T>, uint> _declare;
    private readonly Func<Func<T, EditArgument, IO<Func<T, Fin<T>>>>, StateEdit> _edit;

    internal WidgetState(T value, StateReading reading, Func<Declaration<T>, uint> declare, Func<Func<T, EditArgument, IO<Func<T, Fin<T>>>>, StateEdit> edit)
        => (_value, _reading, _declare, _edit) = (value, reading, declare, edit);

    public T Value => _reading.Observing(_value);

    public UnitsAndTolerances Tolerances => _reading.Tolerances;

    public bool Held => _reading.Held;

    public Option<Error> Refused => _reading.Refused;

    // --- [DECLARATIONS]

    public Property<TValue> Property<TValue>(string caption, Measure<TValue> measure, Func<T, TValue> get, Func<T, TValue, Fin<T>> set, bool locked = false)
        => new(measure, _declare(new Declaration<T>(caption, measure, locked,
            (state, values) => measure.Write(get(state), values),
            (state, values) => measure.Read(values).Bind(value => set(state, value)))), caption);

    public StateEdit Press(Func<T, Fin<T>> set) => _edit((_, _) => IO.pure(set));

    public StateEdit Run(Func<T, IO<T>> run) => _edit((state, _) => run(state).Map(Replaced));

    public StateEdit Entry(Func<T, string, Fin<T>> set) => _edit((_, given) => IO.pure<Func<T, Fin<T>>>(state => set(state, given.Text)));

    public StateEdit Dropped(Func<T, Option<Guid>, Point3d, IO<T>> run) => _edit((state, given) => run(state, given.Object, given.At).Map(Replaced));

    private static Func<T, Fin<T>> Replaced(T next) => _ => next;

    // --- [COMPOSITION]

    public WidgetState<TValue> Zoom<TValue>(Func<T, TValue> get, Func<T, TValue, Fin<T>> set) => Zoomed(get(_value), state => Some(get(state)), set);

    public Seq<WidgetState<TItem>> Items<TItem>(Func<T, Seq<TItem>> get, Func<T, Seq<TItem>, Fin<T>> set)
        => get(Value).Map((item, index) => Zoomed(
            item,
            state => get(state).At(index),
            (state, changed) => set(state, get(state).Map((held, at) => at == index ? changed : held).Strict())));

    public Option<WidgetState<TValue>> Maybe<TValue>(Func<T, Option<TValue>> get, Func<T, Option<TValue>, Fin<T>> set)
        => get(Value).Map(item => Zoomed(item, get, (state, changed) => set(state, Some(changed))));

    private WidgetState<TValue> Zoomed<TValue>(TValue value, Func<T, Option<TValue>> get, Func<T, TValue, Fin<T>> set)
        => new(value, _reading,
            property => _declare(new Declaration<T>(property.Caption, property.Measure, property.Locked,
                (state, values) => property.Read(get(state).IfNone(value), values),
                (state, values) => get(state) is { IsSome: true } held
                    ? property.Set((TValue)held, values).Bind(part => set(state, part))
                    : Fault.Of(RhinoReason.Missing, property.Caption))),
            run => _edit((state, given) => IO.lift(Conversions.Required(get(state), subject: typeof(TValue))).Bind(part => run(part, given))
                .Map<Func<T, Fin<T>>>(change => whole => Conversions.Required(get(whole), subject: typeof(TValue)).Bind(change).Bind(part => set(whole, part)))));
}
