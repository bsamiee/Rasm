using Rasm.RhinoCommon.Annotation;
using Rasm.RhinoCommon.Annotation.Styles;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Document.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests;

using UnitsNet;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AnnotationAndStylesTests {

    // --- [STYLE_TABLES]

    [Fact]
    public async Task StaleSectionStyleIsRemovedBeforeItsHatchAndBoundaryLinetype() {
        (Seq<ComponentIdentity> removed, Guid hatchId, Guid lineId, Guid sectionId, bool remains, (bool Valid, string Log) audit) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from hatch in Rows.Add(doc, HatchPatterns.Kind, Some("Obsolete fill"), [
                    Rows.Set<HatchPattern, HatchPatternFillType>(static row => row.FillType, static (row, fill) => row.FillType = fill, HatchPatternFillType.Solid),
                ])
                from line in Rows.Add(doc, Linetypes.Kind, Some("Obsolete boundary"), [
                    Rows.Write<Linetype>(static row => Products.Accepted(() => row.SetSegments([3d, -1d]))),
                ])
                from section in Rows.Add(doc, SectionStyles.Kind, Some("Obsolete section"), [
                    SectionStyles.SetHatch(doc, new ComponentRef<HatchPattern>.ById(hatch.Id)),
                    SectionStyles.SetBoundary(doc, new LinetypeRef.Row(line.Name)),
                ])
                let hatchId = hatch.Id
                let lineId = line.Id
                let sectionId = section.Id
                from pruned in StyleTables.Reconcile(doc, new StyleSpec { Prune = Prune.Delete }, "Prune dependent styles", new RedrawPolicy.Silent())
                select (
                    pruned.Value.Removed, hatchId, lineId, sectionId,
                    doc.HatchPatterns.Any(row => row.Id == hatchId && !row.IsDeleted)
                        || doc.Linetypes.Any(row => row.Id == lineId && !row.IsDeleted)
                        || doc.SectionStyles.Any(row => row.Id == sectionId && !row.IsDeleted),
                    RhinoHost.Audit(doc))));

        Assert.False(remains);
        Seq<Guid> relevant = removed.Map(static row => row.Id).Filter(id => id == hatchId || id == lineId || id == sectionId).Strict();
        Assert.Equal(toHashSet(Seq(hatchId, lineId, sectionId)), toHashSet(relevant));
        Assert.Equal(sectionId, relevant[0]);
        Assert.True(audit.Valid, audit.Log);
    }

    // --- [ANNOTATION]

    [Fact]
    public async Task ExplicitStyleAndOverridesApplyToAnnotationWithoutChangingParent() {
        (Guid requested, Guid used, double height, double gap, double parentHeight, double parentGap, bool overrides) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from parent in Rows.Add(doc, DimensionStyles.Kind, Some("Label style"), [
                    Rows.Set<DimensionStyle, double>(static row => row.TextHeight, static (row, height) => row.TextHeight = height, 3d),
                    Rows.Set<DimensionStyle, double>(static row => row.TextGap, static (row, gap) => row.TextGap = gap, 1.25d),
                ])
                from text in use(Annotations.Create(doc, Some<ComponentRef<DimensionStyle>>(new ComponentRef<DimensionStyle>.ById(parent.Id)), [
                    Step.Of<DimensionStyle>(static row => { row.TextHeight = 7.5d; return true; }),
                ], static style => TextEntity.Create("Label", Plane.WorldXY, style, wrapped: false, 0d, 0d)))
                from effective in use(() => text.GetDimensionStyle(parent))
                select (parent.Id, text.DimensionStyleId, effective.TextHeight, effective.TextGap, parent.TextHeight, parent.TextGap, text.HasPropertyOverrides)));

        Assert.Equal(requested, used);
        Assert.Equal((7.5d, 1.25d, 3d, 1.25d, true), (height, gap, parentHeight, parentGap, overrides));
    }

    [Fact]
    public async Task LinetypeRetainsStrokeGapOrderWhenRemovingItsTaperWaist() {
        double[] pattern = [5d, -2d, 1d, -4d];
        Point2d start = new(0d, 1d);
        Point2d waist = new(0.5d, 0.75d);
        Point2d end = new(1d, 0.25d);
        (double[] stored, Seq<double> decoded, Point2d[] tapered, Point2d[] simplified) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from row in Rows.Add(doc, Linetypes.Kind, Some("Asymmetric dash"), [
                Linetypes.SetPattern(toSeq(pattern).Map(static value => Length.FromMillimeters(Quantities.Exact(value)))),
                Linetypes.SetTaper(start.Y, waist, end.Y),
            ])
            let before = row.GetTaperPoints()
            from edited in Rows.Edit(doc, Linetypes.Kind, new ComponentRef<Linetype>.ById(row.Id), [Linetypes.SetTaper(start.Y, None, end.Y)])
            select (Enumerable.Range(0, edited.SegmentCount).Select(index => {
                edited.GetSegment(index, out double length, out bool solid);
                return solid ? length : -length;
            }).ToArray(), Linetypes.Pattern(edited).Map(static value => value.Millimeters.ToDouble()).Strict(), before, edited.GetTaperPoints())));

        Assert.Equal(pattern, stored);
        Assert.Equal(pattern, decoded.ToArray());
        Assert.Equal([start, waist, end], tapered);
        Assert.Equal([start, end], simplified);
    }
}
