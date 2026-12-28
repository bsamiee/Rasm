namespace Rasm.Editing.Values;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
