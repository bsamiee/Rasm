using Rasm.Drafting.Annotation;
using NodaTime.Text;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class RevisionColumn {
    public static readonly RevisionColumn Zone = new(LabelAnchor.Center, static revision => revision.Zone);
    public static readonly RevisionColumn Index = new(LabelAnchor.Center, static revision => revision.Index.ToString());
    public static readonly RevisionColumn Description = new(LabelAnchor.Left, static revision => revision.Description);
    public static readonly RevisionColumn Date = new(LabelAnchor.Center, static revision => LocalDatePattern.Iso.Format(revision.Date));
    public static readonly RevisionColumn Approval = new(LabelAnchor.Center, static revision => revision.Approval);

    public LabelAnchor Anchor { get; }

    [UseDelegateFromConstructor]
    public partial Option<string> Text(Revision revision);
}

public sealed record RevisionTableForm {
    private RevisionTableForm(string title, UnitsNet.Length rowHeight, Seq<(RevisionColumn Column, string Heading, UnitsNet.Length Width)> columns)
        => (Title, RowHeight, Columns) = (title, rowHeight, columns);

    public string Title { get; }
    public UnitsNet.Length RowHeight { get; }
    public Seq<(RevisionColumn Column, string Heading, UnitsNet.Length Width)> Columns { get; }
    public UnitsNet.Length Width => Columns.Fold(UnitsNet.Length.Zero, static (total, column) => total + column.Width);
    public Option<Clause> Source { get; private init; }

    public static Fin<RevisionTableForm> AsmeY14(UnitsNet.Length description, bool zoned = true)
        => Validated("REVISION HISTORY", UnitsNet.Length.FromInches(0.25m), [
            .. zoned ? Seq((RevisionColumn.Zone, "ZONE", UnitsNet.Length.FromInches(0.6m))) : [],
            (RevisionColumn.Index, "REV", UnitsNet.Length.FromInches(0.4m)),
            (RevisionColumn.Description, "DESCRIPTION", description),
            (RevisionColumn.Date, "DATE", UnitsNet.Length.FromInches(1.2m)),
            (RevisionColumn.Approval, "APPROVED", UnitsNet.Length.FromInches(1.2m)),
        ]).Map(static form => form with { Source = Publication.AsmeY14Part1.At("Fig. 7-1") });

    [MethodShape]
    public static Fin<RevisionTableForm> Validated(string title, UnitsNet.Length rowHeight, Seq<(RevisionColumn Column, string Heading, UnitsNet.Length Width)> columns)
        => (Fault.Unless(SheetBounds.Positive(rowHeight), DraftingReason.Range, rowHeight),
            Fault.Unless(!columns.IsEmpty, DraftingReason.Empty, nameof(Columns)),
            columns.Map(static (column, index) => Fault.Unless(SheetBounds.Positive(column.Width), DraftingReason.Range, column.Width, index)).Traverse(static held => held).As())
            .Apply((_, _, _) => new RevisionTableForm(title, rowHeight, columns.Strict())).As();

    // --- [MARKS]

    internal SheetMarks Marks(Seq<Revision> revisions, StyleMetrics style) {
        SheetBounds Cell(UnitsNet.Length left, UnitsNet.Length width, int row) => new(left, RowHeight * -(row + 1), left + width, RowHeight * -row);
        UnitsNet.Length height = UnitMath.Min(style.Height, RowHeight / 2);
        Seq<UnitsNet.Length> lefts = Columns.Scan(UnitsNet.Length.Zero, static (at, column) => at + column.Width).Strict();
        Seq<(SheetBounds Area, string Text, LabelAnchor Anchor)> cells =
            (Area: Cell(UnitsNet.Length.Zero, Width, 0), Text: Title, Anchor: LabelAnchor.Center)
                .Cons(Columns.Map((column, index) => (Area: Cell(lefts[index], column.Width, 1), Text: column.Heading, Anchor: LabelAnchor.Center)))
            + revisions.Map((revision, row) => Columns.Map((column, index) => (
                Area: Cell(lefts[index], column.Width, row + 2), Text: column.Column.Text(revision).IfNone(""), column.Column.Anchor))).Flatten();
        return new(
            cells.Map(cell => (style.Lines.Narrow, cell.Area.Outline)),
            cells.Filter(static cell => cell.Text.Length > 0).Map(cell => (
                cell.Text, (cell.Anchor is LabelAnchor.Left ? cell.Area.Left + style.LineThickness * 4 : cell.Area.Center.X, cell.Area.Center.Y), height, cell.Anchor)));
    }
}
