using System.ComponentModel;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Naming;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DraftingConvention {
    public required string Name { get; init; }
    [Description("Sheets the practice draws on, lengths cut from a roll among them")]
    public required Seq<SheetSize> Sizes { get; init; }
    public required SheetFrame Frame { get; init; }
    public required SizeTable<LineGroup> Lines { get; init; }
    public required Lettering Lettering { get; init; }
    public required DimensionRule Dimensions { get; init; }
    public required ScaleSeries Scales { get; init; }
    public required RevisionScheme Revisions { get; init; }
    [Description("Weight and screening of what lies at a distance behind the cut, in the model. An outline keeps its weight without them")]
    public Seq<(UnitsNet.Length Beyond, LineWeight Weight, Ratio Screening)> Depth { get; init; }
    public Option<NamingStandard> SheetNames { get; init; }
    public Option<NamingStandard> LayerNames { get; init; }
    public Seq<TitleField> TitleFields { get; init; } = TitleField.Iso7200;
    public Option<SizeTable<TitleBlockForm>> TitleBlocks { get; init; }
    public Seq<SectionMaterial> Materials { get; init; }
    public Seq<PlantSymbol> Plants { get; init; }

    public override string ToString() => Name;

    // --- [SHEETS]

    [Description("The published practice whose publication states a size, a roll and a length cut from it too, and ISO for any other")]
    public static DraftingConvention Of(SheetSize size) {
        Option<Publication> stating = size.Source.Map(static clause => clause.Publication);
        return Published.Find(practice => practice.Sizes.Exists(held => held.Source.Map(static clause => clause.Publication) == stating)).IfNone(Iso);
    }

    [Description("The sheet of this practice a page of these sides is, however it lies")]
    public Option<Sheet> Match(UnitsNet.Length width, UnitsNet.Length height, UnitsNet.Length tolerance)
        => SheetBounds.Positive(width) && SheetBounds.Positive(height) && SheetBounds.Measured(tolerance)
            ? Sheets.Find(sheet => sheet.Extent.Width.Equals(width, tolerance) && sheet.Extent.Height.Equals(height, tolerance))
            : None;

    [Description("The largest scale of this practice that holds a model of these sides, then the smallest sheet for it")]
    public Option<(Sheet Sheet, DrawingScale Scale)> Fit(UnitsNet.Length modelWidth, UnitsNet.Length modelHeight, Option<UnitsNet.Length> margin = default)
        => toSeq(Sheets.Choose(sheet => sheet.FitScale(modelWidth, modelHeight, margin).Map(scale => (Sheet: sheet, Scale: scale)))
            .OrderByDescending(static fitted => fitted.Scale)
            .ThenBy(static fitted => fitted.Sheet.Size.Area)
            .ThenBy(fitted => (fitted.Sheet.Extent.Width >= fitted.Sheet.Extent.Height) != (modelWidth >= modelHeight)))
            .Head;

    private Seq<Sheet> Sheets => Sizes.Bind(size => toSeq(SheetOrientation.Items).Map(orientation => new Sheet(size, orientation, this)));

    // --- [INTERNATIONAL]

    public static readonly DraftingConvention Iso = new() {
        Name = "ISO", Sizes = SheetSize.Iso, Frame = SheetFrame.Iso5457,
        Lines = new(LineGroup.Group050, (UnitsNet.Length.FromMillimeters(420), LineGroup.Group070)),
        Lettering = Lettering.As1100, Dimensions = DimensionRule.Iso129, Scales = ScaleSeries.Iso5455, Revisions = RevisionScheme.Iso7200, LayerNames = NamingStandard.Iso13567,
        TitleBlocks = Some<SizeTable<TitleBlockForm>>(TitleBlockForm.Iso7200Compact), Plants = [PlantSymbol.Iso11091, PlantSymbol.Iso11091Shrub],
    };
    public static readonly DraftingConvention BsEn = Iso with {
        Name = "BS EN",
        Revisions = RevisionScheme.Preliminary,
        SheetNames = NamingStandard.Iso19650,
        LayerNames = NamingStandard.AecUk,
    };
    public static readonly DraftingConvention Din = Iso with { Name = "DIN", Materials = SectionMaterial.Din };
    public static readonly DraftingConvention Jis = Iso with { Name = "JIS", Frame = SheetFrame.JisZ8311 };

    // --- [UNITED_STATES]

    public static readonly DraftingConvention Asme = new() {
        Name = "ASME", Sizes = SheetSize.Ansi, Frame = SheetFrame.AsmeY14, Lines = LineGroup.Asme, Lettering = Lettering.AsmeY14,
        Dimensions = DimensionRule.AsmeY14, Scales = ScaleSeries.Iso5455, Revisions = RevisionScheme.AsmeY14,
        TitleBlocks = new SizeTable<TitleBlockForm>(TitleBlockForm.AsmeSmall, (UnitsNet.Length.FromInches(17), TitleBlockForm.AsmeLarge)),
    };
    public static readonly DraftingConvention Ncs = new() {
        Name = "US National CAD Standard", Sizes = SheetSize.Architectural, Frame = SheetFrame.Ncs, Lines = LineGroup.Ncs, Lettering = Lettering.Ncs,
        Dimensions = DimensionRule.Ncs, Scales = ScaleSeries.Architectural.Combine(ScaleSeries.Engineering), Revisions = RevisionScheme.Numbers,
        SheetNames = NamingStandard.Uds, LayerNames = NamingStandard.Ncs, Materials = SectionMaterial.Ncs,
        Plants = [PlantSymbol.NcsDeciduous, PlantSymbol.NcsGeneric],
    };

    public static Seq<DraftingConvention> Published { get; } = [Iso, BsEn, Din, Jis, Asme, Ncs];
}
