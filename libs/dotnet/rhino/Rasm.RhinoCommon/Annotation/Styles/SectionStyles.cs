using System.Drawing;
using Rasm.Drafting;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Annotation.Styles;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SectionStyles {

    // --- [ROWS]

    public static TableKind<SectionStyle> Kind { get; } = new(
        static doc => doc.SectionStyles,
        static () => new SectionStyle(),
        static live => new SectionStyle(live),
        static (doc, row) => doc.SectionStyles.Add(row),
        static (doc, row, index) => doc.SectionStyles.Modify(row, index, quiet: true),
        static doc => doc.SectionStyles.GetUnusedSectionStyleName()) {
        InUse = static _ => static row => row.InUse,
        Unchanged = Some<Func<SectionStyle, SectionStyle, bool>>(static (live, staged) => StyleTables.Same(live, staged, static style => (
            style.SectionFillRule, style.BackgroundFillMode, style.BackgroundFillColor, style.BackgroundFillPrintColor,
            style.BoundaryVisible, style.BoundaryWidthScale, style.BoundaryPlotWeightMillimeters, style.BoundaryColor, style.BoundaryPrintColor, style.BoundaryLinetypeIndex,
            style.HatchIndex, style.HatchScale, style.HatchRotationRadians, style.HatchPatternPlotWeightMillimeters, style.HatchPatternColor, style.HatchPatternPrintColor)) && SameLinetype(live, staged)),
    };

    public static TableKind<SectionStyle> References { get; } = Kind with { Add = static (doc, row) => doc.SectionStyles.AddReferenceSectionStyle(row) };

    internal static Func<RhinoDoc, Func<T, bool>> Uses<T>(Func<RhinoDoc, T, bool> held, Func<SectionStyle, int> reference) where T : ModelComponent
        => doc => {
            HashSet<int> referenced = toHashSet(Kind.Live(doc).Map(reference));
            return row => held(doc, row) || referenced.Contains(row.Index);
        };

    internal static TableKind<SectionStyle> Pruning(StylePlan plan) {
        static HashSet<int> Removed<T>(Seq<RowPlan<T, RowSpec<T>>> steps) where T : ModelComponent
            => toHashSet(steps.Choose(static step => step is RowPlan<T, RowSpec<T>>.Remove remove ? Some(remove.Row.Index) : None));

        HashSet<int> hatches = Removed(plan.HatchPatterns);
        HashSet<int> lines = Removed(plan.Linetypes);
        return Kind with {
            Delete = (doc, row) => {
                using SectionStyle detached = new(row) {
                    HatchIndex = hatches.Contains(row.HatchIndex) ? RhinoMath.UnsetIntIndex : row.HatchIndex,
                    BoundaryLinetypeIndex = lines.Contains(row.BoundaryLinetypeIndex) ? RhinoMath.UnsetIntIndex : row.BoundaryLinetypeIndex,
                };
                return ((detached.HatchIndex, detached.BoundaryLinetypeIndex) == (row.HatchIndex, row.BoundaryLinetypeIndex)
                        || Kind.Modify(doc, detached, row.Index)) && Kind.Delete(doc, row);
            },
        };
    }

    private static bool SameLinetype(SectionStyle live, SectionStyle staged) {
        using Linetype? held = live.GetBoundaryLinetype();
        using Linetype? wanted = staged.GetBoundaryLinetype();
        return ReferenceEquals(held, wanted) || (held is not null && wanted is not null && Linetypes.Unchanged(held, wanted));
    }

    // --- [EDITS]

    public static RowEdit<SectionStyle> SetHatch(RhinoDoc doc, ComponentRef<HatchPattern> pattern)
        => Rows.Write<SectionStyle>(style => Rows.Find(doc.HatchPatterns, pattern).Bind(row => IO.lift(() => { style.HatchIndex = row.Index; })));

    public static RowEdit<SectionStyle> SetBoundary(RhinoDoc doc, LinetypeRef linetype)
        => Rows.Write<SectionStyle>(style => linetype.Resolve(doc).Bind(index => IO.lift(() => { style.BoundaryLinetypeIndex = index; })));

    public static RowEdit<SectionStyle> SetBoundary(Seq<RowEdit<Linetype>> linetype)
        => Rows.Write<SectionStyle>(style =>
            (from fresh in use(static () => new Linetype())
             from written in Edits.Apply(Stage.InPlace<Linetype>(), fresh, linetype.Map(static edit => edit.Write))
             from held in IO.lift(() => style.SetBoundaryLinetype(written))
             select held).Bracket());

    // --- [STANDARD]

    public static RowSpec<SectionStyle> Standard(RhinoDoc doc, LineGroup lines)
        => new(StyleTables.Sized("ISO 128 section", lines.Width(LineRole.Cut.Weight)), [
            Rows.Write<SectionStyle>(style => IO.lift(() => {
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
               HatchPatterns = patterns.Map(static pattern => StyleTables.Copied(HatchPatterns.Kind, pattern)).Strict(),
               Linetypes = boundaries.Map(static row => StyleTables.Copied(Linetypes.Kind, row)).Strict(),
               SectionStyles = rows,
           };

    private static Fin<RowSpec<SectionStyle>> Row(RhinoDoc doc, SectionStyle style, Seq<HatchPattern> patterns, HashMap<int, Linetype> linetypes)
        => (Conversions.Present(style.HatchIndex).Traverse(index => Conversions.Within(index, patterns.Count).Map(_ => SetHatch(doc, patterns[index].Name))).As(),
            Conversions.Present(style.BoundaryLinetypeIndex).Traverse(index => linetypes.Find(index)
                .Map(row => SetBoundary(doc, new LinetypeRef.Row(row.Name)))
                .ToFin(Fault.Of(RhinoReason.Missing, (style.Name, nameof(Linetype), index)))).As())
            .Apply((hatch, boundary) => new RowSpec<SectionStyle>(style.Name, StyleTables.Copied(Kind, style).Edits + hatch.ToSeq() + boundary.ToSeq())).As();

    public static IO<Committed<RowChanges<ComponentIdentity>>> Import(RhinoDoc doc, InputPath path, string name, RedrawPolicy redraw)
        => ReadFile(doc, path).Bind(spec => StyleTables.Reconcile(doc, spec, name, redraw)).Bracket();
}
