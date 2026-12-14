using System.Globalization;
using Rasm.Drafting;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Annotation.Styles;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StyleSpec {
    public Seq<RowSpec<HatchPattern>> HatchPatterns { get; init; }
    public Seq<RowSpec<Linetype>> Linetypes { get; init; }
    public Seq<RowSpec<SectionStyle>> SectionStyles { get; init; }
    public Seq<DimensionStyleSpec> DimensionStyles { get; init; }
    public Option<ComponentRef<HatchPattern>> CurrentHatchPattern { get; init; }
    public Option<LinetypeTableState> LinetypeTable { get; init; }
    public Option<ComponentRef<DimensionStyle>> CurrentDimensionStyle { get; init; }
    public Option<Prune> Prune { get; init; }

    public static StyleSpec From(RhinoDoc doc, SheetSize size, DraftingConvention convention, LineGroup lines, Seq<DrawingScale> scales)
        => new() {
            HatchPatterns = [Styles.HatchPatterns.Standard(lines)],
            Linetypes = toSeq(LineType.Items).Map(type => Styles.Linetypes.Standard(type, lines.Width(LineWeight.Narrow), LineCap.Butt)),
            SectionStyles = [Styles.SectionStyles.Standard(doc, lines)],
            DimensionStyles = scales.Map(scale => Styles.DimensionStyles.Standard(doc, new StyleMetrics(size, convention, scale))),
            CurrentDimensionStyle = scales.Head.Map<ComponentRef<DimensionStyle>>(scale => Styles.DimensionStyles.Name(size, scale)),
        };
}

public sealed record StylePlan(
    Seq<RowPlan<HatchPattern, RowSpec<HatchPattern>>> HatchPatterns,
    Seq<RowPlan<Linetype, RowSpec<Linetype>>> Linetypes,
    Seq<RowPlan<SectionStyle, RowSpec<SectionStyle>>> SectionStyles,
    Seq<RowPlan<DimensionStyle, RowSpec<DimensionStyle>>> DimensionStyles);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StyleTables {

    // --- [ROWS]

    internal static string Sized(string stem, LineWidth width) => string.Create(CultureInfo.InvariantCulture, $"{stem} {width.Width.Millimeters.ToDouble():0.00}");

    // --- [PROGRAMS]

    public static IO<StylePlan> Plan(RhinoDoc doc, StyleSpec spec)
        => from ordered in DimensionStyles.Ordered(doc, spec.DimensionStyles)
           from hatchPatterns in HatchPatterns.Table.Plan(doc, spec.HatchPatterns, spec.Prune)
           from linetypes in Linetypes.Table.Plan(doc, spec.Linetypes, spec.Prune)
           from sectionStyles in SectionStyles.Table.Plan(doc, spec.SectionStyles, spec.Prune)
           from dimensionStyles in DimensionStyles.Table.Plan(doc, ordered, spec.Prune)
           select new StylePlan(hatchPatterns, linetypes, sectionStyles, dimensionStyles);

    public static IO<Committed<RowChanges>> Reconcile(RhinoDoc doc, StyleSpec spec, string name, RedrawPolicy redraw, Option<IO<Unit>> reassign = default)
        => Rows.Commit(doc, name, redraw, Plan(doc, spec).Map(plan => {
            (Seq<IO<RowChanges>> hatchesRemoved, Seq<IO<RowChanges>> hatches) = Steps(doc, HatchPatterns.Table, plan.HatchPatterns);
            (Seq<IO<RowChanges>> linesRemoved, Seq<IO<RowChanges>> lines) = Steps(doc, Linetypes.Table, plan.Linetypes);
            (Seq<IO<RowChanges>> sectionsRemoved, Seq<IO<RowChanges>> sections) = Steps(doc, SectionStyles.Table, plan.SectionStyles);
            (Seq<IO<RowChanges>> dimensionsRemoved, Seq<IO<RowChanges>> dimensions) = Steps(doc, DimensionStyles.Table, plan.DimensionStyles);
            return hatches + lines + sections + dimensions
                + Seq(
                    spec.CurrentHatchPattern.Map(address => HatchPatterns.Table.SetCurrent(doc, address)),
                    spec.LinetypeTable.Map(state => Linetypes.WriteTable(doc, state)),
                    spec.CurrentDimensionStyle.Map(address => DimensionStyles.Table.SetCurrent(doc, address)),
                    reassign).Somes().Map(static written => written.Map(static _ => new RowChanges()))
                + dimensionsRemoved + sectionsRemoved + linesRemoved + hatchesRemoved;
        }));

    private static (Seq<IO<RowChanges>> Removals, Seq<IO<RowChanges>> Writes) Steps<T>(RhinoDoc doc, Table<T> table, Seq<RowPlan<T, RowSpec<T>>> plan) where T : ModelComponent {
        (Seq<RowPlan<T, RowSpec<T>>> removals, Seq<RowPlan<T, RowSpec<T>>> writes) = plan.Partition(static step => step is RowPlan<T, RowSpec<T>>.Remove);
        return (table.Steps(doc, removals), table.Steps(doc, writes));
    }

    // --- [FILES]

    public static IO<Committed<RowChanges>> Import(RhinoDoc doc, IO<StyleSpec> file, string name, RedrawPolicy redraw)
        => file.Bind(spec => Reconcile(doc, spec, name, redraw)).Bracket();
}
