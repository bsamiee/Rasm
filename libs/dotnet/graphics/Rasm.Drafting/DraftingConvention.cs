using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Naming;
using Rasm.Drafting.Scales;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DraftingConvention {
    public required string Name { get; init; }
    public required SheetSeries Series { get; init; }
    public required SheetFrame Frame { get; init; }
    public required SizeTable<LineGroup> Lines { get; init; }
    public required Lettering Lettering { get; init; }
    public required DimensionRule Dimensions { get; init; }
    public required ScaleSeries Scales { get; init; }
    public required RevisionScheme Revisions { get; init; }
    public Option<NamingStandard> SheetNames { get; init; }
    public Option<NamingStandard> LayerNames { get; init; }
    public Seq<TitleField> TitleFields { get; init; } = TitleField.Iso7200.All;
    public Option<SizeTable<TitleBlockForm>> TitleBlocks { get; init; }
    public Seq<SectionMaterial> Materials { get; init; }
    public Seq<PlantSymbol> Plants { get; init; }

    public bool IsMetric => Series == SheetSeries.IsoA;
    public Seq<SheetSize> Sizes => SheetSize.In(Series);

    public override string ToString() => Name;

    // --- [INTERNATIONAL]

    public static readonly DraftingConvention Iso = new() {
        Name = "ISO", Series = SheetSeries.IsoA, Frame = SheetFrame.Iso5457,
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
    public static readonly DraftingConvention Din = Iso with { Name = "DIN", Materials = toSeq<SectionMaterial>(SectionMaterial.Din.Items).Strict() };
    public static readonly DraftingConvention Jis = Iso with { Name = "JIS", Frame = SheetFrame.JisZ8311 };

    // --- [UNITED_STATES]

    public static readonly DraftingConvention Asme = new() {
        Name = "ASME", Series = SheetSeries.Ansi, Frame = SheetFrame.AsmeY14, Lines = LineGroup.Asme, Lettering = Lettering.AsmeY14,
        Dimensions = DimensionRule.AsmeY14, Scales = ScaleSeries.Iso5455, Revisions = RevisionScheme.AsmeY14,
        TitleBlocks = new SizeTable<TitleBlockForm>(TitleBlockForm.AsmeSmall, (UnitsNet.Length.FromInches(17), TitleBlockForm.AsmeLarge)),
    };
    public static readonly DraftingConvention Ncs = new() {
        Name = "US National CAD Standard", Series = SheetSeries.Architectural, Frame = SheetFrame.Ncs, Lines = LineGroup.Ncs, Lettering = Lettering.Ncs,
        Dimensions = DimensionRule.Ncs, Scales = ScaleSeries.Architectural.Combine(ScaleSeries.Engineering), Revisions = RevisionScheme.Numbers,
        SheetNames = NamingStandard.Uds, LayerNames = NamingStandard.Ncs, Materials = toSeq<SectionMaterial>(SectionMaterial.Ncs.Items).Strict(),
        Plants = [PlantSymbol.NcsDeciduous, PlantSymbol.NcsGeneric],
    };
}
