using System.Drawing;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Annotation.Styles;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class SectionStyles : Table<SectionStyle> {

    // --- [ROWS]

    private SectionStyles() { }

    public static SectionStyles Table { get; } = new();

    protected override RhinoDocCommonTable<SectionStyle> Host(RhinoDoc doc) => doc.SectionStyles;

    protected override SectionStyle Fresh() => new();

    protected override SectionStyle Copy(SectionStyle live) => new(live);

    protected override string FreeName(RhinoDoc doc) => doc.SectionStyles.GetUnusedSectionStyleName();

    protected override int Insert(RhinoDoc doc, SectionStyle row) => doc.SectionStyles.Add(row);

    protected override Option<Func<RhinoDoc, SectionStyle, int>> Reference
        => Some<Func<RhinoDoc, SectionStyle, int>>(static (doc, row) => doc.SectionStyles.AddReferenceSectionStyle(row));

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
             from written in Products.Retained(fresh, EditStage.InPlace<Linetype>().Apply(fresh, linetype))
             from held in IO.lift(() => style.SetBoundaryLinetype(written))
             select held).Bracket());

    // --- [STANDARD]

    public static RowSpec<SectionStyle> Standard(RhinoDoc doc, LineGroup lines) {
        LineWidth boundary = lines.Width(LineRole.Cut.Weight);
        return new(StyleSets.Sized("ISO 128 section", boundary), [
            Step.Write<SectionStyle>(style => IO.lift(() => {
                (double cut, double hatching) = (PlotWeight.Of(boundary).ToHost(), PlotWeight.Of(lines.Width(LineRole.Hatching.Weight)).ToHost());
                style.RemoveBoundaryLinetype();
                (style.SectionFillRule, style.BackgroundFillMode, style.BackgroundFillColor, style.BackgroundFillPrintColor) =
                    (ObjectSectionFillRule.ClosedCurves, SectionBackgroundFillMode.Viewport, Color.Empty, Color.Empty);
                (style.BoundaryVisible, style.BoundaryWidthScale, style.BoundaryPlotWeightMillimeters, style.BoundaryColor, style.BoundaryPrintColor, style.BoundaryLinetypeIndex) =
                    (true, 1d, cut, Color.Empty, Color.Empty, RhinoMath.UnsetIntIndex);
                (style.HatchScale, style.HatchRotationRadians, style.HatchPatternPlotWeightMillimeters, style.HatchPatternColor, style.HatchPatternPrintColor) =
                    (1d, 0d, hatching, Color.Empty, Color.Empty);
            })),
            SetHatch(doc, new ComponentRef<HatchPattern>.ByName(HatchPatterns.Name(lines))),
        ]);
    }
}
