using System.ComponentModel;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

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
