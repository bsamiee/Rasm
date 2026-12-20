using System.Collections.Generic;
using System.Reflection;
using PolyType.Abstractions;

namespace Rasm.Skia.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Indexed {
    private protected Indexed() { }

    public abstract Fin<Seq<(object Key, object? Value)>> ToEntries(object? dictionary);

    public abstract Fin<object> FromEntries(Seq<(object Key, object? Value)> entries);
}

public sealed record DictionaryForm<TDictionary, TKey, TValue> : Indexed where TKey : notnull {
    private static readonly Func<TDictionary, IEqualityComparer<TKey>?> s_equality = Held<IEqualityComparer<TKey>>();
    private static readonly Func<TDictionary, IComparer<TKey>?> s_order = Held<IComparer<TKey>>();
    private readonly IDictionaryTypeShape<TDictionary, TKey, TValue?> _shape;

    internal DictionaryForm(IDictionaryTypeShape<TDictionary, TKey, TValue> shape) => _shape = (IDictionaryTypeShape<TDictionary, TKey, TValue?>)shape;

    public Seq<KeyValuePair<TKey, TValue?>> Pairs(TDictionary held) => toSeq(_shape.GetGetDictionary()(held));

    public Option<TValue> Find(TDictionary held, TKey key) => _shape.GetGetDictionary()(held).TryGetValue(key, out TValue? found) ? Optional(found) : None;

    public CollectionConstructionOptions<TKey> Options(TDictionary held)
        => _shape.SupportedComparer switch {
            CollectionComparerOptions.EqualityComparer => new() { EqualityComparer = s_equality(held) },
            CollectionComparerOptions.Comparer => new() { Comparer = s_order(held) },
            CollectionComparerOptions.None => default,
        };

    public Option<Func<Seq<KeyValuePair<TKey, TValue?>>, TDictionary>> Made(CollectionConstructionOptions<TKey> options = default) => Construct.Map(make => make(options));

    public Option<Func<TDictionary, TKey, TValue?, TDictionary>> Put
        => Construct.Map<Func<TDictionary, TKey, TValue?, TDictionary>>(make => (held, key, value) => held switch {
            IImmutableDictionary<TKey, TValue?> immutable when immutable.SetItem(key, value) is TDictionary updated => updated,
            _ => Replaced(held, KeyValuePair.Create(key, value), make(Options(held))),
        });

    private TDictionary Replaced(TDictionary held, KeyValuePair<TKey, TValue?> entry, Func<Seq<KeyValuePair<TKey, TValue?>>, TDictionary> make) {
        Seq<KeyValuePair<TKey, TValue?>> pairs = Pairs(held);
        return _shape.ConstructionStrategy is CollectionConstructionStrategy.Mutable ? make(pairs.Add(entry)) : Rebuilt();

        TDictionary Rebuilt() {
            IReadOnlyDictionary<TKey, TValue?> key = _shape.GetGetDictionary()(make([entry]));
            return make(pairs.Filter(pair => !key.ContainsKey(pair.Key)).Add(entry));
        }
    }

    private Option<Func<CollectionConstructionOptions<TKey>, Func<Seq<KeyValuePair<TKey, TValue?>>, TDictionary>>> Construct
        => _shape.ConstructionStrategy switch {
            CollectionConstructionStrategy.Parameterized => Some<Func<CollectionConstructionOptions<TKey>, Func<Seq<KeyValuePair<TKey, TValue?>>, TDictionary>>>(options => pairs =>
                _shape.GetParameterizedConstructor()(pairs.AsSpan(), in options)),
            CollectionConstructionStrategy.Mutable => Some<Func<CollectionConstructionOptions<TKey>, Func<Seq<KeyValuePair<TKey, TValue?>>, TDictionary>>>(options => pairs => {
                DictionaryInserter<TDictionary, TKey, TValue?> insert = _shape.GetInserter(DictionaryInsertionMode.Overwrite);
                return pairs.Fold(_shape.GetDefaultConstructor()(in options), (made, pair) => {
                    insert(ref made, pair.Key, pair.Value);
                    return made;
                });
            }),
            CollectionConstructionStrategy.None => None,
        };

    public override Fin<Seq<(object Key, object? Value)>> ToEntries(object? dictionary)
        => dictionary is TDictionary held
            ? Pairs(held).Map<(object Key, object? Value)>(static pair => (pair.Key, pair.Value))
            : Fault.Of(SkiaReason.Unfit, (dictionary?.GetType(), typeof(TDictionary)));

    public override Fin<object> FromEntries(Seq<(object Key, object? Value)> entries)
        => from make in Made().ToFin(Fault.Of(SkiaReason.Missing, typeof(TDictionary)))
           from pairs in entries.Traverse(static entry => entry switch {
               (TKey key, TValue value) => Fin.Succ(KeyValuePair.Create(key, value)),
               (TKey key, null) when default(TValue) is null => KeyValuePair.Create<TKey, TValue?>(key, default),
               var (key, value) => Fault.Of(SkiaReason.Unfit, (key.GetType(), value?.GetType(), typeof(TDictionary))),
           }).As()
           from made in Optional<object>(make(pairs)).ToFin(Fault.Of(SkiaReason.Unfit, typeof(TDictionary)))
           select made;

    private static Func<TDictionary, TComparer?> Held<TComparer>() where TComparer : class
        => Optional(typeof(TDictionary).GetProperties(BindingFlags.Public | BindingFlags.Instance).FirstOrDefault(static property =>
                property.PropertyType == typeof(TComparer) && property.Name is nameof(Dictionary<,>.Comparer) or nameof(ImmutableDictionary<,>.KeyComparer)))
            .Match<Func<TDictionary, TComparer?>>(Some: static property => held => property.GetValue(held) as TComparer, None: static () => static _ => null);
}
