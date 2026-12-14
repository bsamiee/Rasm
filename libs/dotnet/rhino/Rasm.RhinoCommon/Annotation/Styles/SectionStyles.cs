using System.Drawing;
using Rasm.Drafting;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Annotation.Styles;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SectionStyles : Table<SectionStyle> {

    // --- [ROWS]

    private SectionStyles() { }

    public static SectionStyles Table { get; } = new();

    protected override RhinoDocCommonTable<SectionStyle> Host(RhinoDoc doc) => doc.SectionStyles;

    protected override SectionStyle Fresh() => new();

    protected override SectionStyle Copy(SectionStyle live) => new(live);

    protected override string FreeName(RhinoDoc doc) => doc.SectionStyles.GetUnusedSectionStyleName();

    protected override int Insert(RhinoDoc doc, SectionStyle row) => doc.SectionStyles.Add(row);

    protected override Option<Func<RhinoDoc, SectionStyle, int>> Reference => Some<Func<RhinoDoc, SectionStyle, int>>(static (doc, row) => doc.SectionStyles.AddReferenceSectionStyle(row));

    protected override bool Write(RhinoDoc doc, SectionStyle row, int index) => doc.SectionStyles.Modify(row, index, quiet: true);

    protected override Func<SectionStyle, bool> InUse(RhinoDoc doc) => static row => row.InUse;

    protected override bool Delete(RhinoDoc doc, SectionStyle row) {
        using SectionStyle detached = new(row) { HatchIndex = RhinoMath.UnsetIntIndex, BoundaryLinetypeIndex = RhinoMath.UnsetIntIndex };
        return ((detached.HatchIndex, detached.BoundaryLinetypeIndex) == (row.HatchIndex, row.BoundaryLinetypeIndex) || Write(doc, detached, row.Index)) && base.Delete(doc, row);
    }

    internal static Func<T, bool> Uses<T>(RhinoDoc doc, Func<SectionStyle, int> reference) where T : ModelComponent {
        HashSet<int> referenced = toHashSet(Table.Live(doc).Map(reference));
        return row => referenced.Contains(row.Index);
    }

    // --- [EDITS]

    public static Step<SectionStyle> SetHatch(RhinoDoc doc, ComponentRef<HatchPattern> pattern)
        => Step.Write<SectionStyle>(style => HatchPatterns.Table.Find(doc, pattern).Bind(row => IO.lift(() => { style.HatchIndex = row.Index; })));

    public static Step<SectionStyle> SetBoundary(RhinoDoc doc, LinetypeRef linetype)
        => Step.Write<SectionStyle>(style => linetype.Resolve(doc).Bind(index => IO.lift(() => { style.BoundaryLinetypeIndex = index; })));

    public static Step<SectionStyle> SetBoundary(Seq<Step<Linetype>> linetype)
        => Step.Write<SectionStyle>(style =>
            (from fresh in use(static () => new Linetype())
             from written in Edits.Apply(Stage.InPlace<Linetype>(), fresh, linetype)
             from held in IO.lift(() => style.SetBoundaryLinetype(written))
             select held).Bracket());

    // --- [STANDARD]

    public static RowSpec<SectionStyle> Standard(RhinoDoc doc, LineGroup lines)
        => new(StyleTables.Sized("ISO 128 section", lines.Width(LineRole.Cut.Weight)), [
            Step.Write<SectionStyle>(style => IO.lift(() => {
                (double cut, double hatching) = (PlotWeight.Of(lines.Width(LineRole.Cut.Weight)).ToHost(), PlotWeight.Of(lines.Width(LineRole.Hatching.Weight)).ToHost());
                style.RemoveBoundaryLinetype();
                (style.SectionFillRule, style.BackgroundFillMode, style.BackgroundFillColor, style.BackgroundFillPrintColor) =
                    (ObjectSectionFillRule.ClosedCurves, SectionBackgroundFillMode.Viewport, Color.Empty, Color.Empty);
                (style.BoundaryVisible, style.BoundaryWidthScale, style.BoundaryPlotWeightMillimeters, style.BoundaryColor, style.BoundaryPrintColor, style.BoundaryLinetypeIndex) =
                    (true, 1d, cut, Color.Empty, Color.Empty, RhinoMath.UnsetIntIndex);
                (style.HatchScale, style.HatchRotationRadians, style.HatchPatternPlotWeightMillimeters, style.HatchPatternColor, style.HatchPatternPrintColor) =
                    (1d, 0d, hatching, Color.Empty, Color.Empty);
            })),
            SetHatch(doc, HatchPatterns.Name(lines)),
        ]);

    // --- [FILES]

    public static IO<StyleSpec> ReadFile(RhinoDoc doc, InputPath path)
        => from native in IO.lift(() => (Read: SectionStyle.ReadFromFile(path, out SectionStyle[] styles, out HatchPattern[] patterns), Styles: styles, Patterns: patterns))
           from read in IO.lift(Fault.Unless(native.Read, RhinoReason.Unreadable, path))
           from styles in Products.Acquired(Products.Many(() => native.Styles, required: false))
           from patterns in Products.Acquired(Products.Many(() => native.Patterns, required: false))
           let bound = toHashSet(styles.Choose(static style => Conversions.Present(style.BoundaryLinetypeIndex)))
           from linetypes in bound.IsEmpty ? IO.pure(Seq<Linetype>()) : Products.Acquired(Products.Many(() => Linetype.ReadFromFile(path)))
           let boundaries = linetypes.Filter(row => bound.Contains(row.Index)).Strict()
           let byIndex = toHashMap(boundaries.Map(static row => (row.Index, row)))
           from rows in IO.lift(styles.Traverse(style => Row(doc, style, patterns, byIndex)).As())
           select new StyleSpec {
               HatchPatterns = patterns.Map(HatchPatterns.Table.Copied).Strict(),
               Linetypes = boundaries.Map(Linetypes.Table.Copied).Strict(),
               SectionStyles = rows,
           };

    private static Fin<RowSpec<SectionStyle>> Row(RhinoDoc doc, SectionStyle style, Seq<HatchPattern> patterns, HashMap<int, Linetype> linetypes)
        => (Conversions.Present(style.HatchIndex).Traverse(index => Conversions.Within(index, patterns.Count).Map(_ => SetHatch(doc, patterns[index].Name))).As(),
            Conversions.Present(style.BoundaryLinetypeIndex).Traverse(index => linetypes.Find(index)
                .Map(row => SetBoundary(doc, new LinetypeRef.Row(row.Name)))
                .ToFin(Fault.Of(RhinoReason.Missing, (style.Name, nameof(Linetype), index)))).As())
            .Apply((hatch, boundary) => new RowSpec<SectionStyle>(style.Name, Table.Copied(style).Edits + hatch.ToSeq() + boundary.ToSeq())).As();
}
