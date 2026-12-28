using System.ComponentModel;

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
