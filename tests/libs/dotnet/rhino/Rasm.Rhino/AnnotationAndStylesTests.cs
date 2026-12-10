using Rasm.Rhino.Annotation;
using Rasm.Rhino.Annotation.Styles;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Document.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.Rhino.Tests;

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
    public async Task LinetypePatternPreservesStrokeGapOrderAndSigns() {
        double[] pattern = [5d, -2d, 1d, -4d];
        (double[] stored, Seq<double> decoded) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from row in Rows.Add(doc, Linetypes.Kind, Some("Asymmetric dash"), [Linetypes.SetPattern(toSeq(pattern).Map(static value => UnitsNet.Length.FromMillimeters(Quantities.Exact(value))))])
            select (Enumerable.Range(0, row.SegmentCount).Select(index => {
                row.GetSegment(index, out double length, out bool solid);
                return solid ? length : -length;
            }).ToArray(), Linetypes.Pattern(row).Map(static value => value.Millimeters.ToDouble()).Strict())));

        Assert.Equal(pattern, stored);
        Assert.Equal(pattern, decoded.ToArray());
    }
}
