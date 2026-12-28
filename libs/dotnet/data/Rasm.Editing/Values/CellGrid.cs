using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using SuperLinq;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A square of a drawing, counted from 0 at its top left")]
public readonly record struct CellPlace(int Column, int Row) {
    public static CellPlace operator +(CellPlace at, CellPlace by) => new(at.Column + by.Column, at.Row + by.Row);

    public static CellPlace operator -(CellPlace at, CellPlace from) => new(at.Column - from.Column, at.Row - from.Row);

    [Description("Squares of the straight line to another square, both ends included")]
    public Seq<CellPlace> To(CellPlace end) {
        CellPlace start = this;
        CellPlace way = end - start;
        int steps = int.Max(int.Abs(way.Column), int.Abs(way.Row));
        return toSeq(Range(0, steps + 1)).Map(step => start + new CellPlace(Share(way.Column, step), Share(way.Row, step))).Strict();

        int Share(int distance, int step) => steps is 0 ? 0 : (int)double.Round((double)distance * step / steps, MidpointRounding.AwayFromZero);
    }
}

[Description("A rectangle of squares, one at the least")]
public sealed record CellSpan(CellPlace First, int Columns, int Rows) {
    public int Columns { get; init => field = int.Max(1, value); } = int.Max(1, Columns);
    public int Rows { get; init => field = int.Max(1, value); } = int.Max(1, Rows);

    public CellPlace Last => First + new CellPlace(Columns - 1, Rows - 1);

    public Seq<CellPlace> Places => toSeq(Range(0, Columns * Rows)).Map(at => First + new CellPlace(at % Columns, at / Columns)).Strict();

    public static CellSpan Between(CellPlace start, CellPlace end)
        => new(new(int.Min(start.Column, end.Column), int.Min(start.Row, end.Row)), int.Abs(end.Column - start.Column) + 1, int.Abs(end.Row - start.Row) + 1);

    public bool Contains(CellPlace at) => at.Column >= First.Column && at.Column <= Last.Column && at.Row >= First.Row && at.Row <= Last.Row;

    [Description("What of it lies in another, or the nearest square of that one")]
    public CellSpan Within(CellSpan whole)
        => Between(Clamped(First, whole), Clamped(Last, whole));

    private static CellPlace Clamped(CellPlace at, CellSpan whole)
        => new(int.Clamp(at.Column, whole.First.Column, whole.Last.Column), int.Clamp(at.Row, whole.First.Row, whole.Last.Row));
}

[Description("The two ways a line of squares runs")]
[SmartEnum]
public sealed partial class CellLine {
    public static readonly CellLine Column = new(static at => at.Column, static at => at.Row, static (line, place) => new(line, place));
    public static readonly CellLine Row = new(static at => at.Row, static at => at.Column, static (line, place) => new(place, line));

    [Description("Which line a square is in")]
    [UseDelegateFromConstructor]
    public partial int Of(CellPlace at);

    [Description("How far along its line a square is")]
    [UseDelegateFromConstructor]
    public partial int Along(CellPlace at);

    [UseDelegateFromConstructor]
    public partial CellPlace At(int line, int along);
}

[Description("A drawing turned or mirrored in whole squares")]
[SmartEnum]
public sealed partial class CellTransform {
    public static readonly CellTransform Same = new(turns: false, static (at, _) => at);
    public static readonly CellTransform MirrorAcross = new(turns: false, static (at, part) => new(part.Columns - 1 - at.Column, at.Row));
    public static readonly CellTransform MirrorDown = new(turns: false, static (at, part) => new(at.Column, part.Rows - 1 - at.Row));
    public static readonly CellTransform HalfTurn = new(turns: false, static (at, part) => new(part.Columns - 1 - at.Column, part.Rows - 1 - at.Row));
    public static readonly CellTransform QuarterTurn = new(turns: true, static (at, part) => new(at.Row, part.Rows - 1 - at.Column));
    public static readonly CellTransform ThreeQuarterTurn = new(turns: true, static (at, part) => new(part.Columns - 1 - at.Row, at.Column));

    [Description("Whether its rows become columns")]
    public bool Turns { get; }

    [Description("Which square of a part, counted from its first, a square of the changed part shows")]
    [UseDelegateFromConstructor]
    public partial CellPlace Source(CellPlace at, CellSpan part);
}

[Description("How the repeats beside and below a part are turned. The arrangement then repeats whole")]
[SmartEnum]
public sealed partial class CellSymmetry {
    public static readonly CellSymmetry None = new([[CellTransform.Same]]);
    public static readonly CellSymmetry MirrorAcross = new([[CellTransform.Same, CellTransform.MirrorAcross]]);
    public static readonly CellSymmetry MirrorDown = new([[CellTransform.Same], [CellTransform.MirrorDown]]);
    public static readonly CellSymmetry MirrorBoth = new([[CellTransform.Same, CellTransform.MirrorAcross], [CellTransform.MirrorDown, CellTransform.HalfTurn]]);
    public static readonly CellSymmetry HalfTurn = new([[CellTransform.Same, CellTransform.HalfTurn]]);

    [Description("Four turns around one corner. A part that is not square repeats by its shorter side")]
    public static readonly CellSymmetry QuarterTurn = new([[CellTransform.Same, CellTransform.QuarterTurn], [CellTransform.ThreeQuarterTurn, CellTransform.HalfTurn]]);

    internal Seq<Seq<CellTransform>> Tiles { get; }

    [Description("Whether the repeats meet at a line that two of them can share")]
    public bool Mirrors => this == MirrorAcross || this == MirrorDown || this == MirrorBoth;

    internal bool Squares => Tiles.Exists(static row => row.Exists(static tile => tile.Turns));
}

[Description("A part of a drawing that stands for the rest")]
public sealed record CellRepeat(CellSpan Part) {
    public CellSymmetry Symmetry { get; init; } = CellSymmetry.None;

    [Description("Whether a mirrored repeat leaves out the line it shares with the one before, as in a point threading")]
    public bool SharesLine { get; init; }

    [Description("Squares each repeat below stands further to the right, as in a half drop or a diagonal")]
    public int Step { get; init; }

    [Description("The square of the part that any other one shows")]
    public CellPlace Source(CellPlace at) {
        CellSpan part = Symmetry.Squares ? Part with { Columns = int.Min(Part.Columns, Part.Rows), Rows = int.Min(Part.Columns, Part.Rows) } : Part;
        bool shares = SharesLine && Symmetry.Mirrors;
        CellPlace from = at - part.First;
        (int down, int row, int course) = Placed(from.Row, part.Rows, Symmetry.Tiles.Count);
        (int across, int column, _) = Placed(from.Column - course * Step, part.Columns, Symmetry.Tiles[0].Count);
        return part.First + Symmetry.Tiles[down][across].Source(new(column, row), part);

        (int Tile, int Place, int Course) Placed(int from, int length, int tiles) {
            int period = tiles is 1 ? length : shares && length > 1 ? 2 * length - 2 : 2 * length;
            int within = (from % period + period) % period;
            return within < length ? (0, within, (from - within) / period) : (1, within - length + (shares && length > 1 ? 1 : 0), (from - within) / period);
        }
    }
}

[ImmutableObject(true)]
[Description("A drawing on squares, row after row from its top left, each square naming a kind. Squares that fill no whole row are left out")]
public sealed record CellGrid<T>(int Columns, ImmutableArray<T> Cells) where T : notnull {
    public int Columns { get; } = int.Max(1, Columns);
    public ImmutableArray<T> Cells { get; } = Cells[..^(Cells.Length % int.Max(1, Columns))];

    public int Rows => Cells.Length / Columns;

    public CellSpan Whole => new(default, Columns, Rows);

    [Description("The kind a square names, or none outside the drawing")]
    public Option<T> At(CellPlace at) => Holds(at) ? Cells[Index(at)] : Option<T>.None;

    public bool Holds(CellPlace at) => at.Column >= 0 && at.Column < Columns && at.Row >= 0 && at.Row < Rows;

    // --- [DRAWING]

    [Description("Draws a kind on squares. Where a line holds one drawn square alone, the rest of that line returns to the ground")]
    public CellGrid<T> With(Seq<CellPlace> places, T kind, Option<(CellLine Line, T Ground)> alone = default) {
        Seq<CellPlace> held = places.Filter(Holds).Strict();
        return alone.Match(
            Some: one => {
                Seq<CellPlace> last = toSeq(held.Rev().DistinctBy(one.Line.Of)).Strict();
                return Changed(last.Map(at => (at, kind)) + last.Bind(at => Through(one.Line, at)).Map(at => (at, kind: one.Ground)));
            },
            None: () => Changed(held.Map(at => (at, kind))));
    }

    [Description("Every square of one kind that a square reaches without crossing another kind")]
    public Seq<CellPlace> Region(CellPlace at) {
        bool[] seen = new bool[Cells.Length];
        return Holds(at)
            ? toSeq(SuperEnumerable.TraverseBreadthFirst(at, place => Seq<CellPlace>(new(1, 0), new(-1, 0), new(0, 1), new(0, -1)).Map(way => place + way).Filter(Fresh).Strict())).Strict()
            : [];

        bool Fresh(CellPlace next)
            => Holds(next) && next != at && !seen[Index(next)] && At(next) == At(at) && (seen[Index(next)] = true);
    }

    // --- [ARRANGING]

    [Description("Repeats a part over the whole drawing")]
    public CellGrid<T> Repeated(CellRepeat repeat)
        => Arranged(Columns, Rows, at => At(repeat.Source(at)).IfNone(Cells[Index(at)]));

    public CellGrid<T> Part(CellSpan span) {
        CellSpan part = span.Within(Whole);
        return Arranged(part.Columns, part.Rows, at => Cells[Index(part.First + at)]);
    }

    public CellGrid<T> Placed(CellGrid<T> part, CellPlace first)
        => Arranged(Columns, Rows, at => part.At(at - first).IfNone(Cells[Index(at)]));

    public CellGrid<T> Transformed(CellTransform transform) {
        (int columns, int rows) = transform.Turns ? (Rows, Columns) : (Columns, Rows);
        return Arranged(columns, rows, at => Cells[Index(transform.Source(at, Whole))]);
    }

    [Description("Shows columns and rows in the order two lists name them, as a draft shows its tie-up through threading and treadling. An empty list shows every line once, and a line this drawing lacks shows the ground")]
    public CellGrid<T> Through(Seq<int> columns, Seq<int> rows, T ground) {
        (ImmutableArray<int> across, ImmutableArray<int> down) = (Lines(columns, Columns), Lines(rows, Rows));
        return Arranged(across.Length, down.Length, at => At(new(across[at.Column], down[at.Row])).IfNone(ground));
    }

    [Description("Takes back what was drawn on the squares those lists show. A square that shows in several places changes in all of them, and what was drawn where no square shows is left out")]
    public CellGrid<T> Returned(CellGrid<T> shown, Seq<int> columns, Seq<int> rows) {
        (ImmutableArray<int> across, ImmutableArray<int> down) = (Lines(columns, Columns), Lines(rows, Rows));
        return Changed(toSeq(shown.Cells.Select((kind, at) => (At: new CellPlace(at % shown.Columns, at / shown.Columns), Kind: kind))
            .Where(square => square.At.Column < across.Length && square.At.Row < down.Length)
            .Select(square => square with { At = new(across[square.At.Column], down[square.At.Row]) })
            .Where(square => At(square.At).Exists(held => !EqualityComparer<T>.Default.Equals(square.Kind, held)))));
    }

    [Description("Moves every square and brings those that leave one side in at the other")]
    public CellGrid<T> Shifted(CellPlace by)
        => Arranged(Columns, Rows, at => Cells[Index(new(Wrapped(at.Column - by.Column, Columns), Wrapped(at.Row - by.Row, Rows)))]);

    public CellGrid<T> Resized(int columns, int rows, T ground)
        => Arranged(int.Max(1, columns), int.Max(1, rows), at => At(at).IfNone(ground));

    [Description("Opens a number of lines before a place, or takes that many away from there where it is negative")]
    public CellGrid<T> Spliced(CellLine line, int at, int count, T ground) {
        int lines = line.Of(Whole.Last) + 1;
        int from = int.Clamp(at, 0, lines);
        int opened = int.Max(count, from - lines);
        CellPlace size = line.At(int.Max(1, lines + opened), line.Along(Whole.Last) + 1);
        return Arranged(size.Column, size.Row, place => Kept(line.Of(place)).Bind(held => At(line.At(held, line.Along(place)))).IfNone(ground));

        Option<int> Kept(int held) => held < from ? Some(held) : held < from + opened ? None : Some(held - opened);
    }

    public bool Equals([NotNullWhen(true)] CellGrid<T>? other)
        => other is not null && Columns == other.Columns && Cells.AsSpan().SequenceEqual(other.Cells.AsSpan(), EqualityComparer<T>.Default);

    public override int GetHashCode() => Cells.Aggregate(HashCode.Combine(Columns, Cells.Length), static (hash, cell) => HashCode.Combine(hash, cell));

    private CellGrid<T> Changed(Seq<(CellPlace At, T Kind)> squares) {
        Dictionary<int, T> kinds = squares.DistinctBy(static square => square.At).ToDictionary(square => Index(square.At), static square => square.Kind);
        return kinds.Count is 0 ? this : new(Columns, [.. Cells.Select((kind, at) => kinds.GetValueOrDefault(at, kind))]);
    }

    private Seq<CellPlace> Through(CellLine line, CellPlace at)
        => toSeq(Range(0, line.Along(Whole.Last) + 1)).Map(along => line.At(line.Of(at), along));

    private static ImmutableArray<int> Lines(Seq<int> lines, int count)
        => lines.IsEmpty ? [.. Enumerable.Range(0, count)] : [.. lines];

    private int Index(CellPlace at) => at.Row * Columns + at.Column;

    private static CellGrid<T> Arranged(int columns, int rows, Func<CellPlace, T> cell)
        => new(columns, [.. Enumerable.Range(0, columns * rows).Select(at => cell(new(at % columns, at / columns)))]);

    private static int Wrapped(int at, int length) => (at % length + length) % length;
}

[Description("What a stroke over squares covers")]
[SmartEnum]
public sealed partial class CellTool {
    public static readonly CellTool Pen = new(static (stroke, _) => stroke);

    [Description("A straight line from where the stroke starts to where it ends")]
    public static readonly CellTool Line = new(static (stroke, _) => Between(stroke, static (start, end) => start.To(end)));

    [Description("A filled rectangle between its two ends")]
    public static readonly CellTool Box = new(static (stroke, _) => Between(stroke, static (start, end) => CellSpan.Between(start, end).Places));

    [Description("Every square of one kind around its end")]
    public static readonly CellTool Fill = new(static (stroke, region) => stroke.Last.Map(region).IfNone([]));

    [Description("Chooses the part that commands and repeats read, and draws nothing")]
    public static readonly CellTool Part = new(static (_, _) => []);

    [UseDelegateFromConstructor]
    internal partial Seq<CellPlace> Covered(Seq<CellPlace> stroke, Func<CellPlace, Seq<CellPlace>> region);

    private static Seq<CellPlace> Between(Seq<CellPlace> stroke, Func<CellPlace, CellPlace, Seq<CellPlace>> shape)
        => (from start in stroke.Head from end in stroke.Last select shape(start, end)).IfNone([]);
}

[Description("What a person draws on squares with: a tool, a kind, and the part that repeats")]
public sealed record CellPen<T>(T Kind) where T : notnull {
    public CellTool Tool { get; init; } = CellTool.Pen;

    [Description("Squares a repeat copies and a command changes. None for the whole drawing")]
    public Option<CellSpan> Part { get; init; }

    public CellSymmetry Symmetry { get; init; } = CellSymmetry.None;
    public bool SharesLine { get; init; }
    public int Step { get; init; }

    [Description("Whether a stroke shows in every repeat of the part at once")]
    public bool Repeats { get; init; }

    public CellSpan Chosen(CellGrid<T> grid) => Part.Map(part => part.Within(grid.Whole)).IfNone(grid.Whole);

    [Description("Draws a stroke, given as the squares it passes. One that starts on its own kind draws the ground instead")]
    public CellGrid<T> Drawn(CellGrid<T> grid, Seq<CellPlace> stroke, T ground, Option<CellLine> alone = default)
        => stroke.Head.Bind(grid.At).Map(first => {
            T kind = EqualityComparer<T>.Default.Equals(first, Kind) ? ground : Kind;
            Seq<CellPlace> covered = Tool.Covered(stroke, grid.Region);
            Option<(CellLine, T)> lone = alone.Map(line => (line, ground));
            CellRepeat repeat = Over(grid);
            return Repeats ? grid.With(covered.Map(repeat.Source), kind, lone).Repeated(repeat) : grid.With(covered, kind, lone);
        }).IfNone(grid);

    [Description("Repeats the part over the whole drawing")]
    public CellGrid<T> Repeated(CellGrid<T> grid) => grid.Repeated(Over(grid));

    [Description("Turns or mirrors the part where it stands")]
    public CellGrid<T> Transformed(CellGrid<T> grid, CellTransform transform) {
        CellSpan part = Chosen(grid);
        return grid.Placed(grid.Part(part).Transformed(transform), part.First);
    }

    [Description("Draws one kind over the part")]
    public CellGrid<T> Filled(CellGrid<T> grid, T kind) => grid.With(Chosen(grid).Places, kind);

    private CellRepeat Over(CellGrid<T> grid) => new(Chosen(grid)) { Symmetry = Symmetry, SharesLine = SharesLine, Step = Step };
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
            return toSeq(Range(0, line.Of(last) + 1)).Map(at => toSeq(Range(0, line.Along(last) + 1)).Find(along => grid.At(line.At(at, along)).IfNone(false))).Strict();
        }
    }
}
