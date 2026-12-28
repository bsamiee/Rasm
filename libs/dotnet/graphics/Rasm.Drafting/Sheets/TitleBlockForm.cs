using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TitleBlockForm {
    private TitleBlockForm(UnitsNet.Length width, UnitsNet.Length height, Seq<(Seq<TitleField> Fields, SheetBounds Area)> cells) => (Width, Height, Cells) = (width, height, cells);

    public UnitsNet.Length Width { get; }
    public UnitsNet.Length Height { get; }
    public Seq<(Seq<TitleField> Fields, SheetBounds Area)> Cells { get; }
    public Option<Clause> Source { get; private init; }

    // --- [ISO_7200]

    public static readonly TitleBlockForm Iso7200Compact = Millimeters(27, "Figure 1",
        ([TitleField.Iso7200.ResponsibleDepartment], (0, 18, 32, 27)), ([TitleField.Iso7200.TechnicalReference], (32, 18, 74, 27)),
        ([TitleField.Iso7200.DocumentType], (74, 18, 135, 27)), ([TitleField.Iso7200.DocumentStatus], (135, 18, 180, 27)),
        ([TitleField.Iso7200.LegalOwner], (0, 0, 32, 18)), ([TitleField.Iso7200.Creator], (32, 9, 74, 18)), ([TitleField.Iso7200.ApprovalPerson], (32, 0, 74, 9)),
        ([TitleField.Iso7200.Title, TitleField.Iso7200.SupplementaryTitle], (74, 0, 129, 18)), ([TitleField.Iso7200.IdentificationNumber], (129, 9, 180, 18)),
        ([TitleField.Iso7200.RevisionIndex], (129, 0, 136, 9)), ([TitleField.Iso7200.DateOfIssue], (136, 0, 161, 9)),
        ([TitleField.Iso7200.LanguageCode], (161, 0, 171, 9)), ([TitleField.Iso7200.SegmentNumber], (171, 0, 180, 9)));
    public static readonly TitleBlockForm Iso7200Extended = Millimeters(36, "Figure 2",
        ([TitleField.Iso7200.ResponsibleDepartment], (0, 27, 32, 36)), ([TitleField.Iso7200.TechnicalReference], (32, 27, 74, 36)),
        ([TitleField.Iso7200.Creator], (74, 27, 116, 36)), ([TitleField.Iso7200.ApprovalPerson], (116, 27, 158, 36)), ([TitleField.Iso7200.Classification], (158, 27, 180, 36)),
        ([TitleField.Iso7200.LegalOwner], (0, 0, 74, 27)), ([TitleField.Iso7200.DocumentType], (74, 18, 129, 27)), ([TitleField.Iso7200.DocumentStatus], (129, 18, 180, 27)),
        ([TitleField.Iso7200.Title, TitleField.Iso7200.SupplementaryTitle], (74, 0, 129, 18)), ([TitleField.Iso7200.IdentificationNumber], (129, 9, 180, 18)),
        ([TitleField.Iso7200.RevisionIndex], (129, 0, 136, 9)), ([TitleField.Iso7200.DateOfIssue], (136, 0, 161, 9)),
        ([TitleField.Iso7200.LanguageCode], (161, 0, 171, 9)), ([TitleField.Iso7200.SegmentNumber], (171, 0, 180, 9)));

    private static TitleBlockForm Millimeters(int height, string figure, params Seq<(Seq<TitleField> Fields, (int Left, int Bottom, int Right, int Top) Area)> cells)
        => new(UnitsNet.Length.FromMillimeters(180), UnitsNet.Length.FromMillimeters(height), cells.Map(static cell => (cell.Fields, new SheetBounds(
            UnitsNet.Length.FromMillimeters(cell.Area.Left), UnitsNet.Length.FromMillimeters(cell.Area.Bottom),
            UnitsNet.Length.FromMillimeters(cell.Area.Right), UnitsNet.Length.FromMillimeters(cell.Area.Top)))).Strict()) { Source = Publication.Iso7200.At(figure) };

    // --- [ASME_Y14]

    public static readonly TitleBlockForm AsmeSmall = Inches(
        "Fig. 5-1", (6.25m, 4.25m, 3.87m, 3.25m, 2.75m, 1.75m, 0.38m), (0.25m, 0.62m, 1.38m, 2m));
    public static readonly TitleBlockForm AsmeLarge = Inches(
        "Fig. 5-2", (7.62m, 5.12m, 4.75m, 3.75m, 3.5m, 1.75m, 0.5m), (0.25m, 0.75m, 1.88m, 2.5m));

    private static TitleBlockForm Inches(
        string figure, (decimal Width, decimal Title, decimal Activity, decimal Weight, decimal Number, decimal Sheet, decimal Revision) fromRight,
        (decimal Scale, decimal Number, decimal Title, decimal Height) up) {
        SheetBounds Cell(decimal left, decimal right, decimal bottom, decimal top)
            => new(UnitsNet.Length.FromInches(fromRight.Width - left), UnitsNet.Length.FromInches(bottom), UnitsNet.Length.FromInches(fromRight.Width - right), UnitsNet.Length.FromInches(top));
        return new(UnitsNet.Length.FromInches(fromRight.Width), UnitsNet.Length.FromInches(up.Height), [
            ([TitleField.Iso7200.LegalOwner], Cell(fromRight.Title, 0, up.Title, up.Height)),
            ([TitleField.Iso7200.Title, TitleField.Iso7200.SupplementaryTitle], Cell(fromRight.Title, 0, up.Number, up.Title)),
            ([TitleField.Iso7200.PaperSize], Cell(fromRight.Title, fromRight.Activity, up.Scale, up.Number)),
            ([TitleField.Custom.DesignActivity], Cell(fromRight.Activity, fromRight.Number, up.Scale, up.Number)),
            ([TitleField.Iso7200.IdentificationNumber], Cell(fromRight.Number, fromRight.Revision, up.Scale, up.Number)),
            ([TitleField.Iso7200.RevisionIndex], Cell(fromRight.Revision, 0, up.Scale, up.Number)),
            ([TitleField.Custom.Scale], Cell(fromRight.Title, fromRight.Weight, 0, up.Scale)),
            ([TitleField.Custom.Weight], Cell(fromRight.Weight, fromRight.Sheet, 0, up.Scale)),
            ([TitleField.Iso7200.SegmentNumber, TitleField.Iso7200.SegmentCount], Cell(fromRight.Sheet, 0, 0, up.Scale)),
            ([TitleField.Iso7200.Creator, TitleField.Custom.Checker, TitleField.Iso7200.ApprovalPerson, TitleField.Iso7200.DateOfIssue], Cell(fromRight.Width, fromRight.Title, 0, up.Height)),
        ]) { Source = Publication.AsmeY14Part1.At(figure) };
    }

    [MethodShape]
    public static Fin<TitleBlockForm> Validated(UnitsNet.Length width, UnitsNet.Length height, Seq<(Seq<TitleField> Fields, SheetBounds Area)> cells)
        => (Fault.Unless(SheetBounds.Positive(width) && SheetBounds.Positive(height), DraftingReason.Range, (width, height)),
            cells.Map((cell, index) => Fault.Unless(SheetBounds.Positive(cell.Area.Width) && SheetBounds.Positive(cell.Area.Height)
                && cell.Area.Left >= UnitsNet.Length.Zero && cell.Area.Bottom >= UnitsNet.Length.Zero && cell.Area.Right <= width && cell.Area.Top <= height,
                DraftingReason.Range, cell.Area, index)).Traverse(static held => held).As())
            .Apply((_, _) => new TitleBlockForm(width, height, cells.Strict())).As();

    // --- [MARKS]

    internal SheetMarks Marks(TitleBlock block, StyleMetrics style) {
        LineWidth thin = style.Lines.Narrow;
        return new(
            (style.Lines.Wide, new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, Width, Height).Outline).Cons(Cells.Map(cell => (thin, cell.Area.Outline))),
            Cells.Bind(cell => {
                Seq<string> texts = cell.Fields.Choose(field => block.Text(field)).Strict();
                UnitsNet.Length height = UnitMath.Min(style.Height, cell.Area.Height / (texts.Count + 1));
                UnitsNet.Length pitch = cell.Area.Height / int.Max(1, texts.Count);
                return texts.Map((text, index) => (text, (cell.Area.Left + style.LineThickness * 4, cell.Area.Top - pitch * (index + 0.5m)), height, LabelAnchor.Left));
            }));
    }
}
