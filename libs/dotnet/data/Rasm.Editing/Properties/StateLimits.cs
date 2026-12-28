using System.ComponentModel;
using Rasm.Editing.Quantities;

namespace Rasm.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record Held<TState>(Property<TState> Property, TState State) : IShapeReader<Seq<Error>> where TState : notnull {
    public Seq<Error> Read<T>() where T : notnull
        => Property is Property<TState, T> typed
            ? typed.Read(State).Map(value => StateLimits.Refusals(typed.Domain(State), value)).IfNone([])
                .Map<Error>(refusal => Fault.Of(EditingReason.Range, Property.Key, inner: refusal))
            : [];
}

file sealed record Within<TOuter>(TOuter Outer, Option<Scale> Measure) : IShapeReader<Seq<Error>> where TOuter : notnull {
    public Seq<Error> Read<TInner>() where TInner : notnull
        => (Outer is Option<TInner> held ? held.ToSeq() : StateShape.Collection<TOuter, TInner>().Map(list => list.Items(Outer)).IfNone([]))
            .Bind(inner => StateLimits.Refusals(Measure.Map<Domain<TInner>>(static scale => new Domain<TInner>.Measured(scale)).IfNone(static () => new Domain<TInner>.Any()), inner));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StateLimits {
    [Description("The state itself, or a fault for each of its numbers and texts outside the limits its members state, parts and list entries included")]
    public static Fin<TState> Admitted<TState>(TState state) where TState : notnull
        => Refusals(state) switch {
            { IsEmpty: true } => state,
            var refusals => Error.Many(refusals),
        };

    private static Seq<Error> Refusals<TState>(TState state) where TState : notnull
        => Property.Derived(state).Bind(property => property.Open(new Held<TState>(property, state))).Strict();

    internal static Seq<Error> Refusals<T>(Domain<T> domain, T value) where T : notnull
        => StateShape.Of<T>() switch {
            StateShape.Maybe { Inner: var inner } => inner.Read(new Within<T>(value, domain.Measure)),
            StateShape.Sequence { Element: var element } => element.Read(new Within<T>(value, domain.Measure)),
            StateShape.Record or StateShape.Cases => Refusals(value),
            StateShape.Value or StateShape.Choice or StateShape.Mapping => (domain is Domain<T>.Measured or Domain<T>.Text ? domain.Nearest(value).Refusal
                : Domain<T>.Number(value).Filter(double.IsNaN).Map<Error>(number => Fault.Of(EditingReason.Range, number))).ToSeq(),
        };
}
