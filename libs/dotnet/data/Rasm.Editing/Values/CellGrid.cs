using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct CellPlace(int Column, int Row) {
    public static CellPlace operator +(CellPlace at, CellPlace by) => new(at.Column + by.Column, at.Row + by.Row);
    public static CellPlace operator -(CellPlace at, CellPlace from) => new(at.Column - from.Column, at.Row - from.Row);

    public Seq<CellPlace> To(CellPlace end) {
        CellPlace start = this;
        CellPlace way = end - start;
        int steps = int.Max(int.Abs(way.Column), int.Abs(way.Row));
        return toSeq(Range(0, steps + 1)).Map(step => start + new CellPlace(Share(way.Column, step), Share(way.Row, step))).Strict();

        int Share(int distance, int step) => steps is 0 ? 0 : (int)double.Round((double)distance * step / steps, MidpointRounding.AwayFromZero);
    }
}

public sealed record CellSpan(CellPlace First, int Columns, int Rows) {
    public int Columns { get; init => field = int.Max(1, value); } = int.Max(1, Columns);
    public int Rows { get; init => field = int.Max(1, value); } = int.Max(1, Rows);

    public CellPlace Last => First + new CellPlace(Columns - 1, Rows - 1);
    public Seq<CellPlace> Places => toSeq(Range(0, Columns * Rows)).Map(at => First + new CellPlace(at % Columns, at / Columns)).Strict();

    public static CellSpan Between(CellPlace start, CellPlace end)
        => new(new(int.Min(start.Column, end.Column), int.Min(start.Row, end.Row)), int.Abs(end.Column - start.Column) + 1, int.Abs(end.Row - start.Row) + 1);

    public bool Contains(CellPlace at) => at.Column >= First.Column && at.Column <= Last.Column && at.Row >= First.Row && at.Row <= Last.Row;

    public CellSpan Within(CellSpan whole)
        => Between(Clamped(First, whole), Clamped(Last, whole));

    private static CellPlace Clamped(CellPlace at, CellSpan whole)
        => new(int.Clamp(at.Column, whole.First.Column, whole.Last.Column), int.Clamp(at.Row, whole.First.Row, whole.Last.Row));
}

[SmartEnum]
public sealed partial class CellLine {
    public static readonly CellLine Column = new(static at => at.Column, static at => at.Row, static (line, place) => new(line, place));
    public static readonly CellLine Row = new(static at => at.Row, static at => at.Column, static (line, place) => new(place, line));

    [UseDelegateFromConstructor]
    public partial int Of(CellPlace at);

    [UseDelegateFromConstructor]
    public partial int Along(CellPlace at);

    [UseDelegateFromConstructor]
    public partial CellPlace At(int line, int along);
}

[SmartEnum]
public sealed partial class CellTransform {
    public static readonly CellTransform Same = new(turns: false, static (at, _) => at);
    public static readonly CellTransform MirrorAcross = new(turns: false, static (at, part) => new(part.Columns - 1 - at.Column, at.Row));
    public static readonly CellTransform MirrorDown = new(turns: false, static (at, part) => new(at.Column, part.Rows - 1 - at.Row));
    public static readonly CellTransform HalfTurn = new(turns: false, static (at, part) => new(part.Columns - 1 - at.Column, part.Rows - 1 - at.Row));
    public static readonly CellTransform QuarterTurn = new(turns: true, static (at, part) => new(at.Row, part.Rows - 1 - at.Column));
    public static readonly CellTransform ThreeQuarterTurn = new(turns: true, static (at, part) => new(part.Columns - 1 - at.Row, at.Column));

    public bool Turns { get; }

    [UseDelegateFromConstructor]
    public partial CellPlace Source(CellPlace at, CellSpan part);
}

[SmartEnum]
public sealed partial class CellSymmetry {
    public static readonly CellSymmetry None = new([[CellTransform.Same]]);
    public static readonly CellSymmetry MirrorAcross = new([[CellTransform.Same, CellTransform.MirrorAcross]]);
    public static readonly CellSymmetry MirrorDown = new([[CellTransform.Same], [CellTransform.MirrorDown]]);
    public static readonly CellSymmetry MirrorBoth = new([[CellTransform.Same, CellTransform.MirrorAcross], [CellTransform.MirrorDown, CellTransform.HalfTurn]]);
    public static readonly CellSymmetry HalfTurn = new([[CellTransform.Same, CellTransform.HalfTurn]]);
    public static readonly CellSymmetry QuarterTurn = new([[CellTransform.Same, CellTransform.QuarterTurn], [CellTransform.ThreeQuarterTurn, CellTransform.HalfTurn]]);

    internal Seq<Seq<CellTransform>> Tiles { get; }

    public bool Mirrors => this == MirrorAcross || this == MirrorDown || this == MirrorBoth;
    internal bool Squares => Tiles.Exists(static row => row.Exists(static tile => tile.Turns));
}

[ImmutableObject(true)]
public sealed record CellGrid<T>(int Columns, ImmutableArray<T> Cells) where T : notnull {
    public int Columns { get; } = int.Max(1, Columns);
    public ImmutableArray<T> Cells { get; } = Cells[..^(Cells.Length % int.Max(1, Columns))];

    public int Rows => Cells.Length / Columns;
    public CellSpan Whole => new(default, Columns, Rows);

    public Option<T> At(CellPlace at) => Holds(at) ? Cells[Index(at)] : Option<T>.None;
    public bool Holds(CellPlace at) => at.Column >= 0 && at.Column < Columns && at.Row >= 0 && at.Row < Rows;

    private CellGrid<T> Changed(IEnumerable<(CellPlace At, T Kind)> squares) {
        HashMap<int, T> kinds = HashMap<int, T>().TryAddRange(squares.Select(square => (Index(square.At), square.Kind)));
        return kinds.IsEmpty ? this : new(Columns, [.. Cells.Select((kind, at) => kinds.Find(at).IfNone(kind))]);
    }

    private int Index(CellPlace at) => at.Row * Columns + at.Column;

    // --- [DRAWING]

    public CellGrid<T> With(Seq<CellPlace> places, T kind, Option<(CellLine Line, T Ground)> alone = default) {
        Seq<CellPlace> held = places.Filter(Holds);
        return alone.Match(
            Some: one => {
                HashMap<int, CellPlace> last = HashMap<int, CellPlace>().TryAddRange(held.Rev().Map(at => (one.Line.Of(at), at)));
                return last.IsEmpty ? this : Arranged(Columns, Rows, at => last.Find(one.Line.Of(at))
                    .Map(chosen => chosen == at ? kind : one.Ground).IfNone(Cells[Index(at)]));
            },
            None: () => Changed(held.Map(at => (at, kind))));
    }

    public Seq<CellPlace> Region(CellPlace at)
        => At(at).Map(kind => {
            Seq<CellPlace> steps = [new(1, 0), new(-1, 0), new(0, 1), new(0, -1)];
            return toSeq(LanguageExt.List.unfold((Seq(at), toHashSet(Seq(at))), (layer, seen) => {
                Seq<CellPlace> next = layer.Bind(place => steps.Map(step => place + step))
                    .Filter(place => !seen.Contains(place) && At(place) == Some(kind)).Distinct().Strict();
                return layer.IsEmpty ? None : Some((layer, next, seen.TryAddRange(next)));
            })).Flatten().Strict();
        }).IfNone([]);

    // --- [ARRANGING]

    internal CellGrid<T> Repeated(Func<CellPlace, CellPlace> source) => Arranged(Columns, Rows, at => At(source(at)).IfNone(Cells[Index(at)]));

    public CellGrid<T> Part(CellSpan span) {
        CellSpan part = span.Within(Whole);
        return Cells.IsEmpty ? this : Arranged(part.Columns, part.Rows, at => Cells[Index(part.First + at)]);
    }

    public CellGrid<T> Placed(CellGrid<T> part, CellPlace first)
        => Arranged(Columns, Rows, at => part.At(at - first).IfNone(Cells[Index(at)]));

    public CellGrid<T> Transformed(CellTransform transform) {
        (int columns, int rows) = transform.Turns ? (Rows, Columns) : (Columns, Rows);
        CellSpan whole = Whole;
        return Arranged(columns, rows, at => Cells[Index(transform.Source(at, whole))]);
    }

    public CellGrid<T> Through(Seq<int> columns, Seq<int> rows, T ground) {
        (ImmutableArray<int> across, ImmutableArray<int> down) = (Lines(columns, Columns), Lines(rows, Rows));
        return Arranged(across.Length, down.Length, at => At(new(across[at.Column], down[at.Row])).IfNone(ground));
    }

    public CellGrid<T> Returned(CellGrid<T> shown, Seq<int> columns, Seq<int> rows) {
        (ImmutableArray<int> across, ImmutableArray<int> down) = (Lines(columns, Columns), Lines(rows, Rows));
        return Changed(shown.Cells.Select((kind, at) => (At: new CellPlace(at % shown.Columns, at / shown.Columns), Kind: kind))
            .Where(square => square.At.Column < across.Length && square.At.Row < down.Length)
            .Select(square => square with { At = new(across[square.At.Column], down[square.At.Row]) })
            .Where(square => At(square.At).Exists(held => !EqualityComparer<T>.Default.Equals(square.Kind, held))));
    }

    public CellGrid<T> Shifted(CellPlace by)
        => Arranged(Columns, Rows, at => Cells[Index(new(Wrapped((long)at.Column - by.Column, Columns), Wrapped((long)at.Row - by.Row, Rows)))]);

    public CellGrid<T> Resized(int columns, int rows, T ground)
        => Arranged(int.Max(1, columns), int.Max(1, rows), at => At(at).IfNone(ground));

    public CellGrid<T> Spliced(CellLine line, int at, int count, T ground) {
        int lines = line.Of(Whole.Last) + 1;
        int from = int.Clamp(at, 0, lines);
        int opened = int.Max(count, from - lines);
        CellPlace size = line.At(int.Max(1, lines + opened), line.Along(Whole.Last) + 1);
        return Arranged(size.Column, size.Row, place => Kept(line.Of(place)).Bind(held => At(line.At(held, line.Along(place)))).IfNone(ground));

        Option<int> Kept(int held) => held < from ? Some(held) : held < from + opened ? None : Some(held - opened);
    }

    private static ImmutableArray<int> Lines(Seq<int> lines, int count)
        => lines.IsEmpty ? [.. Enumerable.Range(0, count)] : [.. lines];

    private static CellGrid<T> Arranged(int columns, int rows, Func<CellPlace, T> cell)
        => new(columns, [.. Enumerable.Range(0, columns * rows).Select(at => cell(new(at % columns, at / columns)))]);

    private static int Wrapped(long at, int length) => (int)((at % length + length) % length);

    // --- [EQUALITY]

    public bool Equals([NotNullWhen(true)] CellGrid<T>? other)
        => other is not null && Columns == other.Columns && Cells.AsSpan().SequenceEqual(other.Cells.AsSpan(), EqualityComparer<T>.Default);

    public override int GetHashCode() => Cells.Aggregate(HashCode.Combine(Columns, Cells.Length), static (hash, cell) => HashCode.Combine(hash, cell));
}

[SmartEnum]
public sealed partial class CellTool {
    public static readonly CellTool Pen = new(static (stroke, _) => stroke);
    public static readonly CellTool Line = new(static (stroke, _) => Between(stroke, static (start, end) => start.To(end)));
    public static readonly CellTool Box = new(static (stroke, _) => Between(stroke, static (start, end) => CellSpan.Between(start, end).Places));
    public static readonly CellTool Fill = new(static (stroke, region) => stroke.Last.Map(region).IfNone([]));
    public static readonly CellTool Part = new(static (_, _) => []);

    [UseDelegateFromConstructor]
    internal partial Seq<CellPlace> Covered(Seq<CellPlace> stroke, Func<CellPlace, Seq<CellPlace>> region);

    private static Seq<CellPlace> Between(Seq<CellPlace> stroke, Func<CellPlace, CellPlace, Seq<CellPlace>> shape)
        => (from start in stroke.Head from end in stroke.Last select shape(start, end)).IfNone([]);
}

public sealed record CellPen<T>(T Kind) where T : notnull {
    public CellTool Tool { get; init; } = CellTool.Pen;
    public Option<CellSpan> Part { get; init; }
    public CellSymmetry Symmetry { get; init; } = CellSymmetry.None;
    public bool SharesLine { get; init; }
    public int Step { get; init; }
    public bool Repeats { get; init; }

    public CellSpan Chosen(CellGrid<T> grid) => Part.Map(part => part.Within(grid.Whole)).IfNone(grid.Whole);

    public CellGrid<T> Drawn(CellGrid<T> grid, Seq<CellPlace> stroke, T ground, Option<CellLine> alone = default)
        => stroke.Head.Bind(grid.At).Map(first => {
            T kind = EqualityComparer<T>.Default.Equals(first, Kind) ? ground : Kind;
            Seq<CellPlace> covered = Tool.Covered(stroke, grid.Region);
            Option<(CellLine, T)> lone = alone.Map(line => (line, ground));
            return Repeats && Source(grid) is var source ? grid.With(covered.Map(source), kind, lone).Repeated(source) : grid.With(covered, kind, lone);
        }).IfNone(grid);

    public CellGrid<T> Repeated(CellGrid<T> grid) => grid.Repeated(Source(grid));

    public CellGrid<T> Transformed(CellGrid<T> grid, CellTransform transform) {
        CellSpan part = Chosen(grid);
        return grid.Placed(grid.Part(part).Transformed(transform), part.First);
    }

    public CellGrid<T> Filled(CellGrid<T> grid, T kind) => grid.With(Chosen(grid).Places, kind);

    public Func<CellPlace, CellPlace> Source(CellGrid<T> grid) {
        CellSpan chosen = Chosen(grid);
        int side = int.Min(chosen.Columns, chosen.Rows);
        CellSpan part = Symmetry.Squares ? chosen with { Columns = side, Rows = side } : chosen;
        bool shares = SharesLine && Symmetry.Mirrors;
        return at => {
            (int down, int row, long course) = Placed((long)at.Row - part.First.Row, part.Rows, Symmetry.Tiles.Count);
            (int across, int column, _) = Placed((long)at.Column - part.First.Column - course * Step, part.Columns, Symmetry.Tiles[down].Count);
            return part.First + Symmetry.Tiles[down][across].Source(new(column, row), part);
        };

        (int Tile, int Place, long Course) Placed(long from, int length, int tiles) {
            int stride = shares && tiles > 1 && length > 1 ? length - 1 : length;
            long period = (long)stride * tiles;
            long offset = (from % period + period) % period;
            return ((int)(offset / stride), (int)(offset % stride), (from - offset) / period);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CellGrid {
    public static CellGrid<T> Filled<T>(int columns, int rows, T kind) where T : notnull => new(columns, [.. Enumerable.Repeat(kind, int.Max(1, columns) * int.Max(1, rows))]);

    public static CellGrid<bool> Marked(CellLine line, int places, Seq<Option<int>> marks) {
        CellPlace size = line.At(int.Max(1, marks.Count), int.Max(1, places));
        return Filled(size.Column, size.Row, kind: false).With(marks.Map((mark, at) => mark.Map(place => line.At(at, place))).Somes(), kind: true);
    }

    extension(CellGrid<bool> grid) {
        public Seq<Option<int>> Marks(CellLine line) {
            CellPlace last = grid.Whole.Last;
            return toSeq(Range(0, line.Of(last) + 1)).Map(at => toSeq(Range(0, line.Along(last) + 1)).Find(along => grid.At(line.At(at, along)).IfNone(noneValue: false))).Strict();
        }
    }
}
