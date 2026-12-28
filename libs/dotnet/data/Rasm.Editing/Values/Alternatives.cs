using Rasm.Editing.Properties;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Alternatives<T>(Key Kind, T Value) where T : notnull {
    public HashMap<Key, T> Kept { get; init; }

    public Alternatives<T> Choose(Key kind, T start)
        => kind == Kind ? this : new(kind, Kept.Find(kind).IfNone(start)) { Kept = Kept.Remove(kind).AddOrUpdate(Kind, Value) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Alternatives {
    public static Fin<Alternatives<T>> Of<T>(T value) where T : notnull => KindOf(value).Map(held => new Alternatives<T>(held.Kind, value));

    extension<T>(Alternatives<T> held) where T : notnull {
        public Fin<Alternatives<T>> With(T value)
            => KindOf(value).Map(next => next.Kind == held.Kind ? held with { Value = value }
                : next.Seed ? held.Choose(next.Kind, value)
                : held.Choose(next.Kind, value) with { Value = value });
    }

    extension<TState, T>(Property<TState, Alternatives<T>> property) where TState : notnull where T : notnull {
        public Property<TState, T> Chosen
            => new(property.Key, property.Name, state => property.Read(state).Map(static held => held.Value)) {
                Help = property.Help,
                Write = property.Write.Map<Func<TState, T, Fin<TState>>>(_ => (state, value) => property.Read(state).ToFin(Fault.Of(EditingReason.Missing, property.Key))
                    .Bind(held => held.With(value)).Bind(next => property.Written(state, next))),
                Domain = static _ => StateShape.Of<T>() is StateShape.Cases { Instances: var seeds } ? new Domain<T>.Offered(toSeq(seeds.OfType<T>())) : new Domain<T>.Any(),
                Default = property.Default.Map<Func<TState, Option<T>>>(static rest => state => rest(state).Map(static held => held.Value)),
            };
    }

    private static Fin<(Key Kind, bool Seed)> KindOf<T>(T value) where T : notnull
        => StateShape.Of<T>() is StateShape.Cases cases
            ? cases.Unmarshal(value).Map(row => ((Key)new Key.Ordinal((uint)row.Index), cases.Instances.Exists(seed => seed.Equals(value)))).ToFin(Fault.Of(EditingReason.Unfit, value))
            : Fault.Of(EditingReason.Unfit, typeof(T));
}
