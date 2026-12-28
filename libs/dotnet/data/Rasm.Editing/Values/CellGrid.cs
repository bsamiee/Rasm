using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using SuperLinq;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

[ImmutableObject(true)]
[Description("A drawing on squares, row after row from its top left, each square naming a kind. Squares that fill no whole row are left out")]
public sealed record CellGrid<T>(int Columns, ImmutableArray<T> Cells) where T : notnull {
    public int Columns { get; } = int.Max(1, Columns);
    public ImmutableArray<T> Cells { get; } = Cells[..^(Cells.Length % int.Max(1, Columns))];

    public int Rows => Cells.Length / Columns;

    public CellSpan Whole => new(default, Columns, Rows);

    public T this[CellPlace at] => Cells[Index(at)];

    public bool Holds(CellPlace at) => at.Column >= 0 && at.Column < Columns && at.Row >= 0 && at.Row < Rows;

    // --- [DRAWING]

    [Description("Draws a kind on squares. Where a line holds one drawn square alone, the rest of that line returns to the ground")]
    public CellGrid<T> With(Seq<CellPlace> places, T kind, Option<(CellLine Line, T Ground)> alone = default) {
        T[] cells = [.. Cells];
        Seq<CellPlace> held = places.Filter(Holds).Strict();
        _ = alone.Iter(one => held.Bind(at => Through(one.Line, at)).Iter(at => cells[Index(at)] = one.Ground));
        _ = alone.Match(
            Some: one => toSeq(held.Rev().DistinctBy(one.Line.Of)),
            None: () => held).Iter(at => cells[Index(at)] = kind);
        return new(Columns, ImmutableCollectionsMarshal.AsImmutableArray(cells));
    }

    [Description("Every square of one kind that a square reaches without crossing another kind")]
    public Seq<CellPlace> Region(CellPlace at) {
        bool[] seen = new bool[Cells.Length];
        return Holds(at)
            ? toSeq(SuperEnumerable.TraverseBreadthFirst(at, place => Seq<CellPlace>(new(1, 0), new(-1, 0), new(0, 1), new(0, -1)).Map(way => place + way).Filter(Fresh).Strict())).Strict()
            : [];

        bool Fresh(CellPlace next)
            => Holds(next) && next != at && !seen[Index(next)] && EqualityComparer<T>.Default.Equals(this[next], this[at]) && (seen[Index(next)] = true);
    }

    // --- [ARRANGING]

    [Description("Repeats a part over the whole drawing")]
    public CellGrid<T> Repeated(CellRepeat repeat)
        => Arranged(Columns, Rows, at => repeat.Source(at) is var source && Holds(source) ? this[source] : this[at]);

    public CellGrid<T> Part(CellSpan span) {
        CellSpan part = span.Within(Whole);
        return Arranged(part.Columns, part.Rows, at => this[part.First + at]);
    }

    public CellGrid<T> Placed(CellGrid<T> part, CellPlace first)
        => Arranged(Columns, Rows, at => part.Holds(at - first) ? part[at - first] : this[at]);

    public CellGrid<T> Transformed(CellTransform transform) {
        (int columns, int rows) = transform.Turns ? (Rows, Columns) : (Columns, Rows);
        return Arranged(columns, rows, at => this[transform.Source(at, Whole)]);
    }

    [Description("Shows columns and rows in the order two lists name them, as a draft shows its tie-up through threading and treadling. An empty list shows every line once, and a line this drawing lacks shows the ground")]
    public CellGrid<T> Through(Seq<int> columns, Seq<int> rows, T ground) {
        (ImmutableArray<int> across, ImmutableArray<int> down) = (Lines(columns, Columns), Lines(rows, Rows));
        return Arranged(across.Length, down.Length, at => new CellPlace(across[at.Column], down[at.Row]) is var source && Holds(source) ? this[source] : ground);
    }

    [Description("Takes back what was drawn on the squares those lists show. A square that shows in several places changes in all of them, and what was drawn where no square shows is left out")]
    public CellGrid<T> Returned(CellGrid<T> shown, Seq<int> columns, Seq<int> rows) {
        (ImmutableArray<int> across, ImmutableArray<int> down) = (Lines(columns, Columns), Lines(rows, Rows));
        T[] cells = [.. Cells];
        _ = toSeq(shown.Cells.Select((kind, at) => (Kind: kind, At: new CellPlace(at % shown.Columns, at / shown.Columns)))
                .Where(square => square.At.Column < across.Length && square.At.Row < down.Length)
                .Select(square => square with { At = new(across[square.At.Column], down[square.At.Row]) })
                .Where(square => Holds(square.At) && !EqualityComparer<T>.Default.Equals(square.Kind, this[square.At])))
            .Iter(square => cells[Index(square.At)] = square.Kind);
        return new(Columns, ImmutableCollectionsMarshal.AsImmutableArray(cells));
    }

    [Description("Moves every square and brings those that leave one side in at the other")]
    public CellGrid<T> Shifted(CellPlace by)
        => Arranged(Columns, Rows, at => this[new(Wrapped(at.Column - by.Column, Columns), Wrapped(at.Row - by.Row, Rows))]);

    public CellGrid<T> Resized(int columns, int rows, T ground)
        => Arranged(int.Max(1, columns), int.Max(1, rows), at => Holds(at) ? this[at] : ground);

    [Description("Opens a number of lines before a place, or takes that many away from there where it is negative")]
    public CellGrid<T> Spliced(CellLine line, int at, int count, T ground) {
        int lines = line.Of(Whole.Last) + 1;
        int from = int.Clamp(at, 0, lines);
        int opened = int.Max(count, from - lines);
        CellPlace size = line.At(int.Max(1, lines + opened), line.Along(Whole.Last) + 1);
        return Arranged(size.Column, size.Row, place => Kept(line.Of(place)).Map(held => line.At(held, line.Along(place))).Filter(Holds).Map(source => this[source]).IfNone(ground));

        Option<int> Kept(int held) => held < from ? Some(held) : held < from + opened ? None : Some(held - opened);
    }

    public bool Equals(CellGrid<T>? other)
        => other is not null && Columns == other.Columns && Cells.AsSpan().SequenceEqual(other.Cells.AsSpan(), EqualityComparer<T>.Default);

    public override int GetHashCode() => Cells.Aggregate(HashCode.Combine(Columns, Cells.Length), static (hash, cell) => HashCode.Combine(hash, cell));

    private Seq<CellPlace> Through(CellLine line, CellPlace at)
        => toSeq(Range(0, line.Along(Whole.Last) + 1)).Map(along => line.At(line.Of(at), along));

    private static ImmutableArray<int> Lines(Seq<int> lines, int count)
        => lines.IsEmpty ? [.. Enumerable.Range(0, count)] : [.. lines];

    private int Index(CellPlace at) => at.Row * Columns + at.Column;

    private static CellGrid<T> Arranged(int columns, int rows, Func<CellPlace, T> cell)
        => new(columns, [.. Enumerable.Range(0, columns * rows).Select(at => cell(new(at % columns, at / columns)))]);

    private static int Wrapped(int at, int length) => (at % length + length) % length;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CellGrid {
    public static CellGrid<T> Filled<T>(int columns, int rows, T kind) where T : notnull => new(columns, [.. Enumerable.Repeat(kind, int.Max(1, columns) * int.Max(1, rows))]);

    [Description("Marks one place in each line, as the shaft each warp end is drawn through. A line without a place stays empty")]
    public static CellGrid<bool> Marked(CellLine line, int places, Seq<Option<int>> marks) {
        CellPlace size = line.At(int.Max(1, marks.Count), int.Max(1, places));
        return Filled(size.Column, size.Row, kind: false).With(marks.Map((mark, at) => mark.Map(place => line.At(at, place))).Somes(), kind: true);
    }

    extension(CellGrid<bool> grid) {
        [Description("The first marked place of each line")]
        public Seq<Option<int>> Marks(CellLine line) {
            CellPlace last = grid.Whole.Last;
            return toSeq(Range(0, line.Of(last) + 1)).Map(at => toSeq(Range(0, line.Along(last) + 1)).Find(along => grid[line.At(at, along)])).Strict();
        }
    }
}
