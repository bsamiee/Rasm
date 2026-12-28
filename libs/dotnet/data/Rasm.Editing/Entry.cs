using System.ComponentModel;
using System.ComponentModel.DataAnnotations;

namespace Rasm.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A value with a key that stays with it while others come, go and move")]
public sealed record Entry<T>([property: KeyAttribute] Key Key, T Value) where T : notnull;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Entries {
    public static Seq<Entry<T>> Of<T>(Seq<T> values) where T : notnull => Seq<Entry<T>>().Renewed(values);

    extension<T>(Seq<Entry<T>> entries) where T : notnull {
        public Seq<T> Values => entries.Map(static entry => entry.Value);

        public Seq<Entry<T>> Added(T value, Option<int> at = default)
            => entries.Placed(int.Clamp(at.IfNone(entries.Count), 0, entries.Count),
                new Entry<T>(new Key.Ordinal(entries.Choose(static entry => entry.Key is Key.Ordinal { Index: var index } ? Some(index + 1u) : None).Max(0u)), value));

        public Fin<Seq<Entry<T>>> With(Key key, Func<T, Fin<T>> change)
            => from place in entries.PlaceOf(key)
               from value in change(entries[place].Value)
               select entries.Map((entry, at) => at == place ? entry with { Value = value } : entry).Strict();

        public Fin<Seq<Entry<T>>> Without(Key key) => entries.PlaceOf(key).Map(place => entries.Omitted(place));

        public Fin<Seq<Entry<T>>> Moved(Key key, int to)
            => entries.PlaceOf(key).Map(place => entries.Relocated(place, int.Clamp(to, 0, entries.Count - 1)));

        public Fin<int> PlaceOf(Key key)
            => entries.Map(static (entry, at) => (entry.Key, At: at)).Find(row => row.Key == key).Map(static row => row.At).ToFin(Fault.Of(EditingReason.Missing, key));

        public Seq<Entry<T>> Renewed(Seq<T> values) {
            (Seq<Option<Entry<T>>> same, Seq<Entry<T>> free) = values.Fold((Kept: Seq<Option<Entry<T>>>(), Free: entries), static (held, value) => {
                Option<Entry<T>> found = held.Free.Find(entry => entry.Value.Equals(value));
                return (held.Kept.Add(found), held.Free.Filter(entry => !found.Exists(kept => kept.Key == entry.Key)).Strict());
            });
            return same.Map((kept, at) => kept || entries.At(at).Filter(entry => free.Exists(other => other.Key == entry.Key))).Zip(values)
                .Fold(Seq<Entry<T>>(), (held, row) => row.First.Match(
                    Some: entry => held.Add(entry with { Value = row.Second }),
                    None: () => (entries + held).Added(row.Second).Last.Match(Some: added => held.Add(added), None: () => held)));
        }
    }
}

internal static class SeqPlaces {
    extension<T>(Seq<T> items) {
        internal int Reached(double at, Func<T, double> place) {
            return Within(0, items.Count);

            int Within(int low, int high) {
                int middle = low + (high - low) / 2;
                return low == high ? low : place(items[middle]) <= at ? Within(middle + 1, high) : Within(low, middle);
            }
        }

        internal Seq<T> Placed(int index, T item) => (items.Take(index).Add(item) + items.Skip(index)).Strict();

        internal Seq<T> Omitted(int index) => (items.Take(index) + items.Skip(index + 1)).Strict();

        internal Seq<T> Relocated(int index, int to) => items.Omitted(index).Placed(to, items[index]);
    }
}
