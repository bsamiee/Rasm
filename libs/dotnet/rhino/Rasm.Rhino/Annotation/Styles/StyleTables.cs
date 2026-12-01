using System.Collections.Generic;
using System.Globalization;
using Rasm.Drafting;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Tables;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.Rhino.Annotation.Styles;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StyleSpec {
    public Seq<RowSpec<HatchPattern>> HatchPatterns { get; init; }
    public Seq<RowSpec<Linetype>> Linetypes { get; init; }
    public Seq<RowSpec<SectionStyle>> SectionStyles { get; init; }
    public Seq<DimensionStyleSpec> DimensionStyles { get; init; }
    public Option<ComponentRef<HatchPattern>> CurrentHatchPattern { get; init; }
    public Option<LinetypeTableState> LinetypeTable { get; init; }
    public Option<ComponentRef<DimensionStyle>> CurrentDimensionStyle { get; init; }
    public Prune Prune { get; init; } = Prune.Keep;
    public IO<Unit> Reassign { get; init; } = IO.pure(unit);

    public static StyleSpec From(RhinoDoc doc, SheetSize size, DraftingConvention convention, LineGroup lines, Seq<DrawingScale> scales) =>
        new() {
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

public sealed record ReconciledStyles(Seq<ComponentIdentity> Written, Seq<ComponentIdentity> Removed);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StyleTables {

    // --- [ROWS]

    internal static string Sized(string stem, LineWidth width) => string.Create(CultureInfo.InvariantCulture, $"{stem} {width.Width.Millimeters.ToDouble():0.00}");

    internal static RowSpec<T> Copied<T>(TableKind<T> kind, T source) where T : ModelComponent =>
        new(source.Name, [new RowEdit<T>(new Step<T>(
            staged =>
                from copy in use(() => kind.Copy(source))
                from named in IO.lift(() => { copy.Name = staged.Name; })
                select copy,
            source.Name), None)]);

    internal static bool Same<T, TStated>(T live, T staged, Func<T, TStated> stated) => EqualityComparer<TStated>.Default.Equals(stated(live), stated(staged));

    // --- [PROGRAMS]

    public static IO<StylePlan> Plan(RhinoDoc doc, StyleSpec spec) =>
        from ordered in DimensionStyles.Ordered(doc, spec.DimensionStyles)
        from hatchPatterns in Rows.Plan(doc, HatchPatterns.Kind, spec.HatchPatterns, spec.Prune)
        from linetypes in Rows.Plan(doc, Linetypes.Kind, spec.Linetypes, spec.Prune)
        from sectionStyles in Rows.Plan(doc, SectionStyles.Kind, spec.SectionStyles, spec.Prune)
        from dimensionStyles in Rows.Plan(doc, DimensionStyles.Kind, ordered, spec.Prune)
        select new StylePlan(hatchPatterns, linetypes, sectionStyles, dimensionStyles);

    public static IO<Committed<ReconciledStyles>> Reconcile(RhinoDoc doc, StyleSpec spec, string name, RedrawPolicy redraw) =>
        from plan in Plan(doc, spec)
        let tables = Seq(
            Applied(doc, HatchPatterns.Kind, plan.HatchPatterns),
            Applied(doc, Linetypes.Kind, plan.Linetypes),
            Applied(doc, SectionStyles.Kind, plan.SectionStyles),
            Applied(doc, DimensionStyles.Kind, plan.DimensionStyles))
        from committed in Commits.Commit(doc, LocalText.Of(name).Local, redraw,
            from written in tables.TraverseM(static table => table.Written).As()
            from hatchPattern in spec.CurrentHatchPattern.Traverse(address => HatchPatterns.SetCurrent(doc, address)).As()
            from linetype in spec.LinetypeTable.Traverse(state => Linetypes.WriteTable(doc, state)).As()
            from dimensionStyle in spec.CurrentDimensionStyle.Traverse(address => DimensionStyles.SetCurrent(doc, address)).As()
            from reassigned in spec.Reassign
            from removed in tables.Rev().TraverseM(static table => table.Removed).As()
            select new ReconciledStyles(written.Flatten().Strict(), removed.Flatten().Strict()))
        select committed;

    private static (IO<Seq<ComponentIdentity>> Written, IO<Seq<ComponentIdentity>> Removed) Applied<T>(RhinoDoc doc, TableKind<T> kind, Seq<RowPlan<T, RowSpec<T>>> plan) where T : ModelComponent =>
        plan.Partition(static step => step is RowPlan<T, RowSpec<T>>.Remove) switch {
            var (removals, writes) => (
                Rows.Apply(doc, kind, writes).Map(static changes => changes.Written.Map(static row => ComponentIdentity.Of(row)).Strict()),
                Rows.Apply(doc, kind, removals).Map(static changes => changes.Removed)),
        };
}
