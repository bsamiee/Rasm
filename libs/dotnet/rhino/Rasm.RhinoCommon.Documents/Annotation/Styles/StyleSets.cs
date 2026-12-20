using System.Globalization;
using LanguageExt.ClassInstances;
using Rasm.Storage.Files;
using Rasm.Drafting.Sheets;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using Rasm.RhinoCommon.Documents.Editing;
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
        (ModelFormat.Extension.To(), static (doc, path) => Scopes.Acquired(
            Archives.Use(new ArchiveSource.Located(path) {
                Filter = Some((
                    Tables: File3dm.TableTypeFilter.SectionStyle | File3dm.TableTypeFilter.Hatchpattern | File3dm.TableTypeFilter.Linetype | File3dm.TableTypeFilter.Dimstyle,
                    Objects: File3dm.ObjectTypeFilter.None)),
            }, read => IO.lift(() => Materialize(doc, read.Model))),
            static bundle => IO.lift(() => Calls.Disposed(bundle.Owned)))
            .Map(static bundle => bundle.Spec)),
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

    private static Fin<(StyleSpec Spec, Seq<ModelComponent> Owned)> Materialize(RhinoDoc doc, File3dm model) {
        Seq<HatchPattern> sourcePatterns = Conversions.Rows(model.AllHatchPatterns).Filter(static row => !row.IsDeleted && !string.IsNullOrWhiteSpace(row.Name)).Strict();
        Seq<Linetype> sourceLines = Conversions.Rows(model.AllLinetypes).Filter(static row => !row.IsDeleted && !string.IsNullOrWhiteSpace(row.Name)).Strict();
        Seq<SectionStyle> sourceSections = Conversions.Rows(model.AllSectionStyles).Filter(static row => !row.IsDeleted && !string.IsNullOrWhiteSpace(row.Name)).Strict();
        Seq<DimensionStyle> sourceDims = Conversions.Rows(model.AllDimStyles).Filter(static row => !row.IsDeleted && !string.IsNullOrWhiteSpace(row.Name)).Strict();
        HashMap<int, string> fills = toHashMap(sourcePatterns.Filter(static row => row.Index >= 0).Map(static row => (row.Index, row.Name)));
        HashMap<int, string> strokes = toHashMap(sourceLines.Filter(static row => row.Index >= 0).Map(static row => (row.Index, row.Name)));
        HashMap<Guid, string> dimNames = toHashMap(sourceDims.Map(static row => (row.Id, row.Name)));
        Seq<HatchPattern> patterns = sourcePatterns.Map(static row => new HatchPattern(row)).Strict();
        Seq<Linetype> lines = sourceLines.Map(static row => new Linetype(row)).Strict();
        Seq<SectionStyle> sections = sourceSections.Map(static row => new SectionStyle(row)).Strict();
        Seq<DimensionStyle> dims = sourceDims.Map(static row => row.Duplicate()).Strict();
        Seq<ModelComponent> owned = [.. patterns, .. lines, .. sections, .. dims];
        return sections.Traverse(style =>
            (Reference<HatchPattern>(style, style.HatchIndex, fills).Map(found => found.Map(pattern => Styles.SectionStyles.SetHatch(doc, pattern))),
             BoundaryReference(doc, style, strokes))
            .Apply((hatch, boundary) => new RowSpec<SectionStyle>(style.Name, Styles.SectionStyles.Table.Copied(style).Edits + hatch.ToSeq() + boundary.ToSeq())).As()).As()
            .Map(sectionSpecs => (new StyleSpec {
                HatchPatterns = patterns.Map(Styles.HatchPatterns.Table.Copied).Strict(),
                Linetypes = lines.Map(Styles.Linetypes.Table.Copied).Strict(),
                SectionStyles = sectionSpecs,
                DimensionStyles = dims.Map(dim => {
                    Option<string> parentName = Conversions.Present(dim.ParentId).Bind(dimNames.Find);
                    Step<DimensionStyle> parentLink = parentName.Match(
                        Some: name => Step.Write<DimensionStyle>(staged => Styles.DimensionStyles.Table.Find(doc, new ComponentRef<DimensionStyle>.ByName(name))
                            .Bind(parent => IO.lift(() => { staged.ParentId = parent.Id; }))),
                        None: static () => Step.Set<DimensionStyle, Guid>(static staged => staged.ParentId, static (staged, id) => staged.ParentId = id, Guid.Empty));
                    return new DimensionStyleSpec(dim.Name, Styles.DimensionStyles.Table.Copied(dim).Edits.Add(parentLink)) {
                        Source = parentName.Map<ComponentRef<DimensionStyle>>(static name => new ComponentRef<DimensionStyle>.ByName(name)),
                    };
                }).Strict(),
            }, owned))
            .MapFail(error => Calls.Disposed(owned).Return(error));
    }

    private static Fin<Option<Step<SectionStyle>>> BoundaryReference(RhinoDoc doc, SectionStyle style, HashMap<int, string> strokes) {
        using Linetype? custom = style.GetBoundaryLinetype();
        return custom is not null
            ? Option<Step<SectionStyle>>.None
            : style.BoundaryLinetypeIndex is < 0 and not RhinoMath.UnsetIntIndex
                ? LinetypeRef.FromHost(style.BoundaryLinetypeIndex).Map(builtIn => Styles.SectionStyles.SetBoundary(doc, builtIn))
                : Reference<Linetype>(style, style.BoundaryLinetypeIndex, strokes).Map(found => found.Map(line => Styles.SectionStyles.SetBoundary(doc, new LinetypeRef.Row(line))));
    }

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
        => Commits.Commit(doc, nameof(Reconcile),
            from plan in Plan(doc, spec)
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
            select RowChanges.All(written + removed),
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    private static (IO<RowChanges> Writes, IO<RowChanges> Removals) Steps<T>(RhinoDoc doc, Table<T> table, Seq<RowPlan<T, RowSpec<T>>> plan) where T : ModelComponent {
        (Seq<RowPlan<T, RowSpec<T>>> removals, Seq<RowPlan<T, RowSpec<T>>> writes) = plan.Partition(static step => step is RowPlan<T, RowSpec<T>>.Remove);
        return (table.Apply(doc, writes), table.Apply(doc, removals));
    }
}
