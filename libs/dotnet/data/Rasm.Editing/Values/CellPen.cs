using System.Collections.Generic;
using System.ComponentModel;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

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
        => stroke.Head.Filter(grid.Holds).Map(first => {
            T kind = EqualityComparer<T>.Default.Equals(grid[first], Kind) ? ground : Kind;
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
