using System.Globalization;
using Rasm.Data.Files;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Annotation.Styles;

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
            CurrentDimensionStyle = scales.Head.Map<ComponentRef<DimensionStyle>>(scale => new ComponentRef<DimensionStyle>.ByName(Styles.DimensionStyles.Name(size, scale))),
        };

    public static IO<StyleSpec> From(RhinoDoc doc, FilePath file)
        => IO.lift(() => file.Extension.Bind(static extension => StyleFile.TryGet(extension.To(), out StyleFile? kind) ? Some(kind) : None).ToFin(Fault.Of(RhinoReason.Unsupported, file)))
            .Bind(kind => kind.Read(doc, file));
}

public sealed record StylePlan(
    Seq<RowPlan<HatchPattern, RowSpec<HatchPattern>>> HatchPatterns, Seq<RowPlan<Linetype, RowSpec<Linetype>>> Linetypes,
    Seq<RowPlan<SectionStyle, RowSpec<SectionStyle>>> SectionStyles, Seq<RowPlan<DimensionStyle, RowSpec<DimensionStyle>>> DimensionStyles);

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
internal sealed partial class StyleFile {
    public static readonly StyleFile Model = new(".3dm", static (doc, path) =>
        from native in IO.lift(() => (Read: SectionStyle.ReadFromFile(path.To(), out SectionStyle[] styles, out HatchPattern[] patterns), Styles: styles, Patterns: patterns))
        from read in IO.lift(Fault.Unless(native.Read, RhinoReason.Unreadable, path))
        from styles in Products.Acquired(Products.Many(() => native.Styles, required: false))
        from patterns in Products.Acquired(Products.Many(() => native.Patterns, required: false))
        let bound = toHashSet(styles.Choose(static style => Conversions.Present(style.BoundaryLinetypeIndex)))
        from linetypes in bound.IsEmpty ? IO.pure(Seq<Linetype>()) : Products.Acquired(Products.Many(() => Linetype.ReadFromFile(path.To())))
        let boundaries = linetypes.Filter(row => bound.Contains(row.Index)).Strict()
        let byIndex = toHashMap(boundaries.Map(static row => (row.Index, row)))
        from rows in IO.lift(styles.Traverse(style => Row(doc, style, patterns, byIndex)).As())
        select new StyleSpec {
            HatchPatterns = patterns.Map(HatchPatterns.Table.Copied).Strict(),
            Linetypes = boundaries.Map(Styles.Linetypes.Table.Copied).Strict(),
            SectionStyles = rows,
        });

    public static readonly StyleFile Patterns = new(".pat", static (_, path) =>
        Products.Acquired(Products.Many(() => HatchPattern.ReadFromFile(path.To(), quiet: true))).Map(static rows => new StyleSpec { HatchPatterns = rows.Map(HatchPatterns.Table.Copied).Strict() }));

    public static readonly StyleFile Linetypes = new(".lin", static (_, path) =>
        Products.Acquired(Products.Many(() => Linetype.ReadFromFile(path.To()))).Map(static rows => new StyleSpec { Linetypes = rows.Map(Styles.Linetypes.Table.Copied).Strict() }));

    [UseDelegateFromConstructor]
    internal partial IO<StyleSpec> Read(RhinoDoc doc, FilePath file);

    private static Fin<RowSpec<SectionStyle>> Row(RhinoDoc doc, SectionStyle style, Seq<HatchPattern> patterns, HashMap<int, Linetype> linetypes)
        => (Conversions.Present(style.HatchIndex).Traverse(index => Conversions.Within(index, patterns.Count)
                .Map(_ => SectionStyles.SetHatch(doc, new ComponentRef<HatchPattern>.ByName(patterns[index].Name)))).As(),
            Conversions.Present(style.BoundaryLinetypeIndex).Traverse(index => linetypes.Find(index)
                .Map(row => SectionStyles.SetBoundary(doc, new LinetypeRef.Row(new ComponentRef<Linetype>.ByName(row.Name))))
                .ToFin(Fault.Of(RhinoReason.Missing, (style.Name, nameof(Linetype), index)))).As())
            .Apply((hatch, boundary) => new RowSpec<SectionStyle>(style.Name, SectionStyles.Table.Copied(style).Edits + hatch.ToSeq() + boundary.ToSeq())).As();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StyleSets {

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

    public static IO<RowChanges> Reconcile(RhinoDoc doc, StyleSpec spec, Option<IO<Unit>> reassign = default)
        => (from plan in Plan(doc, spec)
            let hatches = Steps(doc, HatchPatterns.Table, plan.HatchPatterns)
            let lines = Steps(doc, Linetypes.Table, plan.Linetypes)
            let sections = Steps(doc, SectionStyles.Table, plan.SectionStyles)
            let dimensions = Steps(doc, DimensionStyles.Table, plan.DimensionStyles)
            from written in Seq(hatches.Writes, lines.Writes, sections.Writes, dimensions.Writes).MapM(static step => step)
            from current in Seq(
                    spec.CurrentHatchPattern.Map(address => HatchPatterns.Table.MakeCurrent(doc, address)),
                    spec.LinetypeTable.Map(state => Linetypes.WriteTable(doc, state)),
                    spec.CurrentDimensionStyle.Map(address => DimensionStyles.Table.MakeCurrent(doc, address)),
                    reassign)
                .Somes().MapM(static step => step)
            from removed in Seq(dimensions.Removals, sections.Removals, lines.Removals, hatches.Removals).MapM(static step => step)
            select RowChanges.All(written + removed)).OnMainThread;

    private static (IO<RowChanges> Writes, IO<RowChanges> Removals) Steps<T>(RhinoDoc doc, Table<T> table, Seq<RowPlan<T, RowSpec<T>>> plan) where T : ModelComponent
        => (table.Apply(doc, plan.Filter(static step => step is not RowPlan<T, RowSpec<T>>.Remove)), table.Apply(doc, plan.Filter(static step => step is RowPlan<T, RowSpec<T>>.Remove)));
}
