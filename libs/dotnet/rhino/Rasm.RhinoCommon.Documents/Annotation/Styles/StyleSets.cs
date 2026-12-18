using System.Globalization;
using LanguageExt.ClassInstances;
using Rasm.Data.Files;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Annotation.Styles;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StyleSpec {
    private static readonly HashMap<EqStringOrdinalIgnoreCase, string, Func<RhinoDoc, FilePath, IO<StyleSpec>>> s_readers
        = HashMap<EqStringOrdinalIgnoreCase, string, Func<RhinoDoc, FilePath, IO<StyleSpec>>>(
        (".3dm", static (doc, path) =>
            from read in Scopes.Acquired(new ArchiveSource.Located(path) {
                Filter = Some((Tables: File3dm.TableTypeFilter.SectionStyle | File3dm.TableTypeFilter.Hatchpattern | File3dm.TableTypeFilter.Linetype, Objects: File3dm.ObjectTypeFilter.None)),
            }.Opened, static read => IO.lift(read.Model.Dispose))
            let styles = Conversions.Rows(read.Model.AllSectionStyles)
            let hatches = toHashSet(styles.Choose(static style => Conversions.Present(style.HatchIndex)))
            let boundaries = toHashSet(styles.Choose(static style => Conversions.Present(style.BoundaryLinetypeIndex)))
            let patterns = Conversions.Rows(read.Model.AllHatchPatterns).Filter(row => hatches.Contains(row.Index)).Strict()
            let lines = Conversions.Rows(read.Model.AllLinetypes).Filter(row => boundaries.Contains(row.Index)).Strict()
            let fills = toHashMap(patterns.Map(static row => (row.Index, row.Name)))
            let strokes = toHashMap(lines.Map(static row => (row.Index, row.Name)))
            from sections in IO.lift(styles.Traverse(style =>
                (Reference<HatchPattern>(style, style.HatchIndex, fills).Map(found => found.Map(pattern => Styles.SectionStyles.SetHatch(doc, pattern))),
                 Reference<Linetype>(style, style.BoundaryLinetypeIndex, strokes).Map(found => found.Map(line => Styles.SectionStyles.SetBoundary(doc, new LinetypeRef.Row(line)))))
                .Apply((hatch, boundary) => new RowSpec<SectionStyle>(style.Name, Styles.SectionStyles.Table.Copied(style).Edits + hatch.ToSeq() + boundary.ToSeq())).As()).As())
            select new StyleSpec {
                HatchPatterns = patterns.Map(Styles.HatchPatterns.Table.Copied).Strict(),
                Linetypes = lines.Map(Styles.Linetypes.Table.Copied).Strict(),
                SectionStyles = sections,
            }),
        (".pat", static (_, path) =>
            Scopes.Acquired(Calls.Many(() => HatchPattern.ReadFromFile(path.To(), quiet: true)))
                .Map(static rows => new StyleSpec { HatchPatterns = rows.Map(Styles.HatchPatterns.Table.Copied).Strict() })),
        (".lin", static (_, path) =>
            Scopes.Acquired(Calls.Many(() => Linetype.ReadFromFile(path.To())))
                .Map(static rows => new StyleSpec { Linetypes = rows.Map(Styles.Linetypes.Table.Copied).Strict() })));

    public Seq<RowSpec<HatchPattern>> HatchPatterns { get; init; }

    public Seq<RowSpec<Linetype>> Linetypes { get; init; }

    public Seq<RowSpec<SectionStyle>> SectionStyles { get; init; }

    public Seq<DimensionStyleSpec> DimensionStyles { get; init; }

    public Option<ComponentRef<HatchPattern>> CurrentHatchPattern { get; init; }

    public Option<LinetypeTableState> LinetypeTable { get; init; }

    public Option<ComponentRef<DimensionStyle>> CurrentDimensionStyle { get; init; }

    public Option<Prune> Prune { get; init; }

    public static StyleSpec From(RhinoDoc doc, SheetSize size, DraftingConvention convention, LineGroup lines, Seq<DrawingScale> scales,
        Seq<StrokeStyle> additionalStrokes = default)
        => From(doc, lines, scales.Distinct().Map(scale => new StyleMetrics(size, convention, scale)), additionalStrokes);

    public static StyleSpec From(RhinoDoc doc, LineGroup lines, Seq<StyleMetrics> lettering, Seq<StrokeStyle> additionalStrokes = default) {
        Seq<StyleMetrics> styles = lettering.Strict();
        return new() {
            HatchPatterns = [Styles.HatchPatterns.Standard(lines)],
            Linetypes = (lines.StandardStrokes() + additionalStrokes).Distinct().Map(Styles.Linetypes.Standard).Strict(),
            SectionStyles = [Styles.SectionStyles.Standard(doc, lines)],
            DimensionStyles = styles.Map(metrics => Styles.DimensionStyles.Standard(doc, metrics)).Strict(),
            CurrentDimensionStyle = styles.Head.Map<ComponentRef<DimensionStyle>>(metrics => new ComponentRef<DimensionStyle>.ByName(Styles.DimensionStyles.Name(metrics.Size, metrics.Scale))),
        };
    }

    public static IO<StyleSpec> From(RhinoDoc doc, FilePath file)
        => IO.lift(file.Extension.Bind(static extension => s_readers.Find(extension.To())).ToFin(Fault.Of(RhinoReason.Unsupported, file)))
            .Bind(read => read(doc, file)).OnMainThread;

    private static Fin<Option<ComponentRef<T>>> Reference<T>(SectionStyle style, int index, HashMap<int, string> names) where T : ModelComponent
        => Conversions.Present(index).Traverse(key => names.Find(key).Map<ComponentRef<T>>(static name => new ComponentRef<T>.ByName(name))
            .ToFin(Fault.Of(RhinoReason.Missing, (style.Name, typeof(T), key)))).As();
}

public sealed record StylePlan(
    Seq<RowPlan<HatchPattern, RowSpec<HatchPattern>>> HatchPatterns, Seq<RowPlan<Linetype, RowSpec<Linetype>>> Linetypes,
    Seq<RowPlan<SectionStyle, RowSpec<SectionStyle>>> SectionStyles, Seq<RowPlan<DimensionStyle, RowSpec<DimensionStyle>>> DimensionStyles);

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
            let tables = Seq(
                Steps(doc, HatchPatterns.Table, plan.HatchPatterns),
                Steps(doc, Linetypes.Table, plan.Linetypes),
                Steps(doc, SectionStyles.Table, plan.SectionStyles),
                Steps(doc, DimensionStyles.Table, plan.DimensionStyles))
            from written in tables.MapM(static table => table.Writes)
            from current in Seq(
                    spec.CurrentHatchPattern.Map(address => HatchPatterns.Table.MakeCurrent(doc, address)),
                    spec.LinetypeTable.Map(state => Linetypes.WriteTable(doc, state)),
                    spec.CurrentDimensionStyle.Map(address => DimensionStyles.Table.MakeCurrent(doc, address)),
                    reassign)
                .Somes().MapM(static step => step)
            from removed in tables.Rev().MapM(static table => table.Removals)
            select RowChanges.All(written + removed)).OnMainThread;

    private static (IO<RowChanges> Writes, IO<RowChanges> Removals) Steps<T>(RhinoDoc doc, Table<T> table, Seq<RowPlan<T, RowSpec<T>>> plan) where T : ModelComponent {
        (Seq<RowPlan<T, RowSpec<T>>> removals, Seq<RowPlan<T, RowSpec<T>>> writes) = plan.Partition(static step => step is RowPlan<T, RowSpec<T>>.Remove);
        return (table.Apply(doc, writes), table.Apply(doc, removals));
    }
}
