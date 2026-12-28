using System.Runtime.CompilerServices;
using BitFaster.Caching.Lru;
using Rasm.Editing;
using SkiaSharp;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct KeyedEntry<T>(Key Key, T Item, int Order) where T : notnull;

public sealed class KeyedIndex<T> where T : notnull {
    private static class Cache<TOwner, TPolicy> where TOwner : class where TPolicy : notnull {
        internal static readonly ConditionalWeakTable<TOwner, FastConcurrentLru<TPolicy, KeyedIndex<T>>> s_indexes = [];
    }

    private readonly SpatialIndex<KeyedEntry<T>> _spatial;
    private readonly Seq<KeyedEntry<T>> _unbounded;
    private readonly FrozenDictionary<Key, Seq<int>> _orders;

    public Seq<KeyedEntry<T>> Entries { get; }

    public KeyedIndex(Seq<T> items, Func<T, Key> identity, Func<T, Option<SKRect>> bounds) {
        Seq<(KeyedEntry<T> Entry, Option<SKRect> Bounds)> built = items.Map((item, order) =>
            (new KeyedEntry<T>(identity(item), item, order), bounds(item).Filter(SpatialIndex.Finite))).Strict();
        Entries = built.Map(static held => held.Entry).Strict();
        _spatial = SpatialIndex.Of(built.Choose(static held => held.Bounds.Map(box => (box, held.Entry))));
        _unbounded = built.Filter(static held => held.Bounds.IsNone).Map(static held => held.Entry).Strict();
        _orders = Entries.GroupBy(static entry => entry.Key)
            .ToFrozenDictionary(static group => group.Key, static group => toSeq(group.Select(static entry => entry.Order)).Strict());
    }

    public static KeyedIndex<T> Cached<TOwner, TPolicy>(TOwner owner, TPolicy policy, Func<KeyedIndex<T>> build) where TOwner : class where TPolicy : notnull
        => Cache<TOwner, TPolicy>.s_indexes.GetValue(owner, static _ => new FastConcurrentLru<TPolicy, KeyedIndex<T>>(capacity: 4)).GetOrAdd(policy, _ => build());

    public Seq<int> OrdersOf(Key key) => _orders.TryGetValue(key, out Seq<int> orders) ? orders : [];

    public Seq<KeyedEntry<T>> Query(Option<SKRect> region, HashSet<Key> kept)
        => region.Filter(SpatialIndex.Finite).Map(rect => {
            Seq<KeyedEntry<T>> windowed = _spatial.Query(rect);
            return _unbounded.IsEmpty && kept.IsEmpty
                ? windowed
                : toSeq((windowed + _unbounded + toSeq(kept).Bind(key => OrdersOf(key).Map(order => Entries[order])))
                    .DistinctBy(static entry => entry.Order).OrderBy(static entry => entry.Order)).Strict();
        }).IfNone(Entries);
}
