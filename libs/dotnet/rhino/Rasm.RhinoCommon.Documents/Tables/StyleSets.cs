using System.Globalization;
using LanguageExt.ClassInstances;
using Rasm.Storage.Files;
using Rasm.Drafting;
using Rasm.Drafting.Sheets;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StyleSpec {
    private static readonly HashMap<EqStringOrdinalIgnoreCase, string, Func<RhinoDoc, FilePath, IO<StyleSpec>>> s_readers
        = HashMap<EqStringOrdinalIgnoreCase, string, Func<RhinoDoc, FilePath, IO<StyleSpec>>>(
        (ModelFormat.Extension.To(), static (doc, path) => Scopes.Captured(
            Archives.Use(path, read => IO.lift(() => Materialize(doc, read.Model)), Some((
                Tables: File3dm.TableTypeFilter.SectionStyle | File3dm.TableTypeFilter.Hatchpattern | File3dm.TableTypeFilter.Linetype | File3dm.TableTypeFilter.Dimstyle,
                Objects: File3dm.ObjectTypeFilter.None))),
            static bundle => bundle.Owned)
            .Map(static bundle => bundle.Spec)),
        (".pat", static (_, path) =>
            Scopes.Acquired(Calls.Many(() => HatchPattern.ReadFromFile(path.To(), quiet: true)))
                .Map(static rows => new StyleSpec { HatchPatterns = rows.Map(Tables.HatchPatterns.Table.Copied).Strict() })),
        (".lin", static (_, path) =>
            Scopes.Acquired(Calls.Many(() => Linetype.ReadFromFile(path.To())))
                .Map(static rows => new StyleSpec { Linetypes = rows.Map(Tables.Linetypes.Table.Copied).Strict() })));

    public Seq<RowSpec<HatchPattern>> HatchPatterns { get; init; }

    public Seq<RowSpec<Linetype>> Linetypes { get; init; }

    public Seq<RowSpec<SectionStyle>> SectionStyles { get; init; }

    public Seq<RowSpec<DimensionStyle>> DimensionStyles { get; init; }

    public Option<ComponentRef<HatchPattern>> CurrentHatchPattern { get; init; }

    public Option<LinetypeTableState> LinetypeTable { get; init; }

    public Option<ComponentRef<DimensionStyle>> CurrentDimensionStyle { get; init; }

    public Option<Prune> Prune { get; init; }

    public static StyleSpec From(RhinoDoc doc, SheetSize size, Seq<DrawingScale> scales, Option<DraftingConvention> convention = default, Seq<StrokeStyle> additionalStrokes = default) {
        DraftingConvention held = convention.IfNone(size.Convention);
        return From(doc, held.Lines.At(size), scales.Distinct().Map(scale => new StyleMetrics(size, scale, held)), additionalStrokes);
    }

    public static StyleSpec From(RhinoDoc doc, LineGroup lines, Seq<StyleMetrics> lettering, Seq<StrokeStyle> additionalStrokes = default) {
        Seq<StyleMetrics> styles = lettering.Strict();
        return new() {
            HatchPatterns = Tables.HatchPatterns.Standard(lines).Cons(styles.Bind(metrics => metrics.Convention.Materials
                .Choose(material => Tables.HatchPatterns.Standard(material, metrics.Scale, lines.Stroke(LineRole.Hatching).Width)))).Strict(),
            Linetypes = (lines.StandardStrokes() + additionalStrokes).Distinct().Map(Tables.Linetypes.Standard).Strict(),
            SectionStyles = [Tables.SectionStyles.Standard(doc, lines)],
            DimensionStyles = styles.Map(metrics => Tables.DimensionStyles.Standard(doc, metrics)).Strict(),
            CurrentDimensionStyle = styles.Head.Map(metrics => new ComponentRef<DimensionStyle>(Tables.DimensionStyles.Name(metrics.Size, metrics.Scale))),
        };
    }

    public static IO<StyleSpec> From(RhinoDoc doc, FilePath file)
        => IO.lift(file.Extension.Bind(static extension => s_readers.Find(extension.To())).ToFin(Fault.Of(RhinoReason.Unsupported, file)))
            .Bind(read => read(doc, file)).OnMainThread;

    private static Fin<(StyleSpec Spec, Seq<ModelComponent> Owned)> Materialize(RhinoDoc doc, File3dm model) {
        Seq<HatchPattern> sourcePatterns = Conversions.Rows(model.AllHatchPatterns).Filter(static row => !row.IsDeleted && !string.IsNullOrWhiteSpace(row.Name)).Strict();
        Seq<Linetype> sourceLines = Conversions.Rows(model.AllLinetypes).Filter(static row => !row.IsDeleted && !string.IsNullOrWhiteSpace(row.Name)).Strict();
        Seq<SectionStyle> sourceSections = Conversions.Rows(model.AllSectionStyles).Filter(static row => !row.IsDeleted && !string.IsNullOrWhiteSpace(row.Name)).Strict();
        Seq<DimensionStyle> sourceDims = Conversions.Rows(model.AllDimStyles).Filter(static row => !row.IsDeleted && !string.IsNullOrWhiteSpace(row.Name)).Strict();
        HashMap<int, string> fills = toHashMap(sourcePatterns.Filter(static row => row.Index >= 0).Map(static row => (row.Index, row.Name)));
        HashMap<int, string> strokes = toHashMap(sourceLines.Filter(static row => row.Index >= 0).Map(static row => (row.Index, row.Name)));
        Seq<HatchPattern> patterns = sourcePatterns.Map(static row => new HatchPattern(row)).Strict();
        Seq<Linetype> lines = sourceLines.Map(static row => new Linetype(row)).Strict();
        Seq<SectionStyle> sections = sourceSections.Map(static row => new SectionStyle(row)).Strict();
        Seq<DimensionStyle> dims = sourceDims.Map(static row => row.Duplicate()).Strict();
        Seq<ModelComponent> owned = [.. patterns, .. lines, .. sections, .. dims];
        return sections.Traverse(style =>
            (Reference<HatchPattern>(style, style.HatchIndex, fills).Map(found => found.Map(pattern => Tables.SectionStyles.SetHatch(doc, pattern))),
             BoundaryReference(doc, style, strokes))
            .Apply((hatch, boundary) => new RowSpec<SectionStyle>(style.Name, Tables.SectionStyles.Table.Copied(style).Edits + hatch.ToSeq() + boundary.ToSeq())).As()).As()
            .Map(sectionSpecs => (new StyleSpec {
                HatchPatterns = patterns.Map(Tables.HatchPatterns.Table.Copied).Strict(),
                Linetypes = lines.Map(Tables.Linetypes.Table.Copied).Strict(),
                SectionStyles = sectionSpecs,
                DimensionStyles = dims.Map(Tables.DimensionStyles.Table.Copied).Strict(),
            }, owned))
            .MapFail(error => Calls.Disposed(owned).Return(error));
    }

    private static Fin<Option<Step<SectionStyle>>> BoundaryReference(RhinoDoc doc, SectionStyle style, HashMap<int, string> strokes) {
        using Linetype? custom = style.GetBoundaryLinetype();
        return custom is not null
            ? Option<Step<SectionStyle>>.None
            : style.BoundaryLinetypeIndex is < 0 and not RhinoMath.UnsetIntIndex
                ? LinetypeRef.FromHost(style.BoundaryLinetypeIndex).Map(builtIn => Tables.SectionStyles.SetBoundary(doc, builtIn))
                : Reference<Linetype>(style, style.BoundaryLinetypeIndex, strokes).Map(found => found.Map(line => Tables.SectionStyles.SetBoundary(doc, line)));
    }

    private static Fin<Option<ComponentRef<T>>> Reference<T>(SectionStyle style, int index, HashMap<int, string> names) where T : ModelComponent
        => Conversions.Present(index).Traverse(key => names.Find(key).Map(static name => new ComponentRef<T>(name))
            .ToFin(Fault.Of(RhinoReason.Missing, (style.Name, typeof(T), key)))).As();
}

public sealed record StylePlan(
    StyleSpec Spec,
    Seq<RowPlan<HatchPattern, RowSpec<HatchPattern>>> HatchPatterns, Seq<RowPlan<Linetype, RowSpec<Linetype>>> Linetypes,
    Seq<RowPlan<SectionStyle, RowSpec<SectionStyle>>> SectionStyles, Seq<RowPlan<DimensionStyle, RowSpec<DimensionStyle>>> DimensionStyles);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StyleSets {
    internal static string Sized(string stem, LineWidth width) => string.Create(CultureInfo.InvariantCulture, $"{stem} {width.Width.Millimeters.ToDouble():0.00}");

    public static IO<StylePlan> Plan(RhinoDoc doc, StyleSpec spec)
        => from hatchPatterns in HatchPatterns.Table.Plan(doc, spec.HatchPatterns, spec.Prune)
           from linetypes in Linetypes.Table.Plan(doc, spec.Linetypes, spec.Prune)
           from sectionStyles in SectionStyles.Table.Plan(doc, spec.SectionStyles, spec.Prune)
           from dimensionStyles in DimensionStyles.Table.Plan(doc, spec.DimensionStyles, spec.Prune)
           select new StylePlan(spec, hatchPatterns, linetypes, sectionStyles, dimensionStyles);

    public static IO<RowChanges> Apply(RhinoDoc doc, StylePlan plan, Option<IO<Unit>> reassign = default)
        => Commits.Write(doc,
            from tables in IO.lift(() => Seq(
                HatchPatterns.Table.Applied(doc, plan.HatchPatterns),
                Linetypes.Table.Applied(doc, plan.Linetypes),
                SectionStyles.Table.Applied(doc, plan.SectionStyles),
                DimensionStyles.Table.Applied(doc, plan.DimensionStyles)))
            from written in tables.MapM(static table => table.Writes)
            from current in Seq(
                    plan.Spec.CurrentHatchPattern.Map(address => HatchPatterns.Table.MakeCurrent(doc, address)),
                    plan.Spec.LinetypeTable.Map(state => Linetypes.WriteTable(doc, state)),
                    plan.Spec.CurrentDimensionStyle.Map(address => DimensionStyles.Table.MakeCurrent(doc, address)),
                    reassign)
                .Somes().MapM(static step => step)
            from removed in tables.Rev().MapM(static table => table.Removals)
            select RowChanges.All(written + removed));

    public static IO<RowChanges> Reconcile(RhinoDoc doc, StyleSpec spec, Option<IO<Unit>> reassign = default)
        => Commits.Write(doc, Plan(doc, spec).Bind(plan => Apply(doc, plan, reassign)));
}
