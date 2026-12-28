using System.Collections.Generic;
using System.Reflection;
using PolyType.Abstractions;

namespace Rasm.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record Indexed {
    private protected Indexed() { }

    public abstract Fin<Seq<(object Key, object? Value)>> ToEntries(object? dictionary);

    public abstract Fin<object> FromEntries(Seq<(object Key, object? Value)> entries);
}

public sealed record DictionaryForm<TDictionary, TKey, TValue> : Indexed where TKey : notnull {
    private readonly IDictionaryTypeShape<TDictionary, TKey, TValue?> _shape;

    internal DictionaryForm(IDictionaryTypeShape<TDictionary, TKey, TValue> shape) => _shape = (IDictionaryTypeShape<TDictionary, TKey, TValue?>)shape;

    private IReadOnlyDictionary<TKey, TValue?> Read(TDictionary held) => _shape.GetGetDictionary()(held);

    public Seq<KeyValuePair<TKey, TValue?>> Pairs(TDictionary held) => toSeq(Read(held));

    public bool Contains(TDictionary held, TKey key) => Read(held).ContainsKey(key);

    public Option<KeyValuePair<TKey, TValue?>> Entry(TDictionary held, TKey key)
        => Read(held).TryGetValue(key, out TValue? found) ? Some(KeyValuePair.Create(key, found)) : None;

    public Option<TValue> Find(TDictionary held, TKey key) => Entry(held, key).Bind(static found => Optional(found.Value));

    public CollectionConstructionOptions<TKey> Options(TDictionary held) {
        Option<object> comparer = _shape.SupportedComparer is CollectionComparerOptions.None
            ? None
            : Optional(held?.GetType()).ToSeq().Bind(static type => toSeq(type.GetProperties(BindingFlags.Public | BindingFlags.Instance)))
                .Find(static property => property is { CanRead: true, Name: nameof(Dictionary<,>.Comparer) or nameof(ImmutableDictionary<,>.KeyComparer) })
                .Bind(property => Optional(property.GetValue(held)));
        return _shape.SupportedComparer switch {
            CollectionComparerOptions.EqualityComparer => new() { EqualityComparer = comparer.ValueUnsafe() as IEqualityComparer<TKey> },
            CollectionComparerOptions.Comparer => new() { Comparer = comparer.ValueUnsafe() as IComparer<TKey> },
            CollectionComparerOptions.None => default,
        };
    }

    public Option<Func<Seq<KeyValuePair<TKey, TValue?>>, TDictionary>> Made(CollectionConstructionOptions<TKey> options = default)
        => _shape.ConstructionStrategy switch {
            CollectionConstructionStrategy.Parameterized
                => Some<Func<Seq<KeyValuePair<TKey, TValue?>>, TDictionary>>(pairs => _shape.GetParameterizedConstructor()(pairs.AsSpan(), in options)),
            CollectionConstructionStrategy.Mutable
                => Some<Func<Seq<KeyValuePair<TKey, TValue?>>, TDictionary>>(pairs => pairs.Fold(_shape.GetDefaultConstructor()(in options), (made, pair) => {
                    _shape.GetInserter()(ref made, pair.Key, pair.Value);
                    return made;
                })),
            CollectionConstructionStrategy.None => None,
        };

    public Option<Func<TDictionary, TKey, TValue?, TDictionary>> Put
        => Made().Map<Func<TDictionary, TKey, TValue?, TDictionary>>(_ => (held, key, value) =>
            held is IImmutableDictionary<TKey, TValue?> immutable && immutable.SetItem(key, value) is TDictionary updated
                ? updated
                : Made(Options(held)).Map(make => {
                    Func<TKey, bool> matches = Read(make([KeyValuePair.Create(key, value)])).ContainsKey;
                    Seq<KeyValuePair<TKey, TValue?>> pairs = Pairs(held).Strict();
                    return make(pairs.Exists(pair => matches(pair.Key))
                        ? pairs.Map(pair => matches(pair.Key) ? KeyValuePair.Create(pair.Key, value) : pair).Strict()
                        : pairs.Add(KeyValuePair.Create(key, value)));
                }).IfNone(held));

    public override Fin<Seq<(object Key, object? Value)>> ToEntries(object? dictionary)
        => dictionary is TDictionary held
            ? Pairs(held).Map<(object Key, object? Value)>(static pair => (pair.Key, pair.Value))
            : Fault.Of(EditingReason.Unfit, (dictionary?.GetType(), typeof(TDictionary)));

    public override Fin<object> FromEntries(Seq<(object Key, object? Value)> entries)
        => from make in Made().ToFin(Fault.Of(EditingReason.Missing, typeof(TDictionary)))
           from pairs in entries.Traverse(static entry => entry switch {
               (TKey key, TValue value) => Fin.Succ(KeyValuePair.Create(key, value)),
               (TKey key, null) when default(TValue) is null => KeyValuePair.Create<TKey, TValue?>(key, default),
               var (key, value) => Fault.Of(EditingReason.Unfit, (key.GetType(), value?.GetType(), typeof(TDictionary))),
           }).As()
           from made in Try.lift(() => Optional<object>(make(pairs)).ToFin(Fault.Of(EditingReason.Unfit, typeof(TDictionary)))).Run()
           select made;
}
