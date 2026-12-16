#if !WINDOWS
using System.Runtime.Versioning;
#endif
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation;

public sealed class AnnotationAndStylesTests {
    [Fact]
    public async Task AStyleCyclePreventsPendingWritesToTheOtherTables() {
        StyleSpec spec = new() {
            Linetypes = [new RowSpec<Linetype>("Centerline", [Step.Of<Linetype>(static line => line.SetSegments([2d, -1d]))])],
            DimensionStyles = [
                new DimensionStyleSpec("East", []) { Source = Some<ComponentRef<DimensionStyle>>(new ComponentRef<DimensionStyle>.ByName("West")) },
                new DimensionStyleSpec("West", []) { Source = Some<ComponentRef<DimensionStyle>>(new ComponentRef<DimensionStyle>.ByName("East")) },
            ],
        };

        (Fin<RowChanges> result, int added) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from before in IO.lift(() => doc.Linetypes.Count)
            from changed in StyleSets.Reconcile(doc, spec).Try().Run().As()
            select (changed, doc.Linetypes.Count - before)));

        Expect.FailedReason(result, RhinoReason.Repeated);
        Assert.Equal(0, added);
    }

    [Fact]
    public async Task AnUnknownPageCannotFallBackToModelSpace() {
        Guid missing = Guid.NewGuid();
        (Fin<Guid> result, int count) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from text in use(() => TextEntity.Create("Note", Plane.WorldXY, doc.DimStyles.Current, false, 0d, 0d))
            from result in Annotations.Add(doc, text, Some<AnnotationSpace>(new AnnotationSpace.Page(missing))).Try().Run().As()
            select (result, doc.Objects.Count)));

        Assert.Equal(missing, Assert.IsType<Guid>(Expect.FailedReason(result, RhinoReason.Missing).Subject));
        Assert.Equal(0, count);
    }

    [Fact]
    public async Task CombinedSilhouettesUseTheCutWeightBeforeTangentAndOmitDuplicates() {
        HiddenLine tangent = new(HiddenLineDrawingSegment.Visibility.Visible, SilhouetteType.Tangent | SilhouetteType.Crease,
            None, ComponentIndex.Unset, None, false, []);
        HiddenLine cut = tangent with { Kind = tangent.Kind | SilhouetteType.SectionCut };
        HiddenLine duplicate = cut with { Visibility = HiddenLineDrawingSegment.Visibility.Duplicate };
        (double[] weights, Point3d start, Point3d original) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from first in use(static () => new LineCurve(Point3d.Origin, new Point3d(2, 0, 0)))
            from second in use(static () => new LineCurve(Point3d.Origin, new Point3d(0, 3, 0)))
            from attributes in use(doc.CreateDefaultAttributes)
            from ids in HiddenLineObjects.Draw(doc, [(first, tangent), (second, duplicate), (second, cut)],
                LineGroup.Group050, Transform.Translation(5, 7, 11), attributes)
            select (ids.Map(id => doc.Objects.FindId(id).Attributes.PlotWeight).ToArray(),
                Assert.IsAssignableFrom<Curve>(doc.Objects.FindId(ids[0]).Geometry).PointAtStart, first.PointAtStart)));

        Assert.Equal([0.25d, 1d], weights);
        Assert.Equal((new Point3d(5, 7, 11), Point3d.Origin), (start, original));
    }

    [Fact]
    public async Task StaleSectionStyleIsRemovedBeforeItsHatchAndBoundaryLinetype() {
        (Seq<ComponentIdentity> removed, Guid hatchId, Guid lineId, Guid sectionId, bool remains, (bool Valid, string Log) audit) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from hatch in HatchPatterns.Table.Put(doc, Some<ComponentRef<HatchPattern>>(new ComponentRef<HatchPattern>.ByName("Obsolete fill")), [
                    Step.Set<HatchPattern, HatchPatternFillType>(static row => row.FillType, static (row, fill) => row.FillType = fill, HatchPatternFillType.Solid),
                ])
                from line in Linetypes.Table.Put(doc, Some<ComponentRef<Linetype>>(new ComponentRef<Linetype>.ByName("Obsolete boundary")), [
                    Step.Write<Linetype>(static row => Products.Accepted(() => row.SetSegments([3d, -1d]))),
                ])
                from section in SectionStyles.Table.Put(doc, Some<ComponentRef<SectionStyle>>(new ComponentRef<SectionStyle>.ByName("Obsolete section")), [
                    SectionStyles.SetHatch(doc, new ComponentRef<HatchPattern>.ById(hatch.Id)),
                    SectionStyles.SetBoundary(doc, new LinetypeRef.Row(new ComponentRef<Linetype>.ById(line.Id))),
                ])
                let hatchId = hatch.Id
                let lineId = line.Id
                let sectionId = section.Id
                from pruned in Commits.Commit(doc, "Prune dependent styles", StyleSets.Reconcile(doc, new StyleSpec { Prune = Prune.Delete }), Some<Redraw>(new Redraw.Silent()))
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

    public static TheoryData<LinetypeRef, RhinoReason> InvalidCurrents => new() {
        { new LinetypeRef.ByLayer(), RhinoReason.Declined },
        { new LinetypeRef.ByParent(), RhinoReason.Declined },
        { new LinetypeRef.Row(new ComponentRef<Linetype>.ByIndex(Linetype.Continuous.Index)), RhinoReason.Missing },
    };

    [Theory]
    [MemberData(nameof(InvalidCurrents), DisableDiscoveryEnumeration = true)]
    public async Task ARefusedCurrentLinetypeLeavesThePreviousPatternSourceAndScaleIntact(LinetypeRef proposed, RhinoReason reason) {
        (Fin<Unit> outcome, bool unchanged) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from line in use(static () => new Linetype { Name = "Broken line" })
            from segments in Products.Accepted(() => line.SetSegments([3d, -1d]))
            let index = doc.Linetypes.Add(line)
            from current in Products.Accepted(() => doc.Linetypes.SetCurrentLinetypeIndex(index, quiet: true))
            let source = doc.Linetypes.CurrentLinetypeSource
            let scale = doc.Linetypes.LinetypeScale
            from result in Linetypes.WriteTable(doc, new LinetypeTableState(proposed, ObjectLinetypeSource.LinetypeFromObject, scale * 2)).Try().Run().As()
            select (result, (index, source, scale) == (doc.Linetypes.CurrentLinetypeIndex, doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale))));

        Expect.FailedReason(outcome, reason);
        Assert.True(unchanged);
    }

#if !WINDOWS
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task ClearingTheDimensionLayerReturnsNewAnnotationsToTheCurrentLayer() {
        (int current, int special, int before, int after) = await RhinoHost.RunAsync(RhinoHost.Native(RhinoHost.Headless(static doc =>
            from layer in use(static () => new Layer { Name = "Measurements" })
            let alternate = doc.Layers.Add(layer)
            let original = doc.Layers.CurrentLayerIndex
            from text in use(() => TextEntity.Create("Depth", Plane.WorldXY, doc.DimStyles.Current, false, 0d, 0d))
            from enabled in Annotations.DimensionLayer(doc, Some(doc.Layers.FindIndex(alternate).Id))
            from one in Annotations.Add(doc, text)
            from cleared in Annotations.DimensionLayer(doc, None)
            from two in Annotations.Add(doc, text)
            select (original, alternate, doc.Objects.FindId(one).Attributes.LayerIndex, doc.Objects.FindId(two).Attributes.LayerIndex))));
        Assert.NotEqual(current, special);
        Assert.Equal((special, current), (before, after));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task RepeatedUseOfOneAbsentTypefaceProducesOneReplacementCandidate() {
        string family = $"Missing{Guid.NewGuid():N}"[..24];
        MissingFontReading missing = await RhinoHost.RunAsync(RhinoHost.Native(RhinoHost.Headless(doc =>
            from text in use(() => TextEntity.Create("East", Plane.WorldXY, doc.DimStyles.Current, false, 0d, 0d))
            from applied in IO.lift(() => { text.Font = new Font(family); })
            from one in Products.Accepted(() => doc.Objects.AddText(text) != Guid.Empty)
            from two in Products.Accepted(() => doc.Objects.AddText(text) != Guid.Empty)
            from result in Fonts.Missing(doc)
            select result)));
        Assert.Equal(Some(1u), missing.RhinoCount);
        Assert.Equal(family, Assert.Single(missing.CandidateNames));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task DoublingGlyphHeightQuadruplesTheMeasuredInkArea() {
        (double original, double stated, double measured) = await RhinoHost.RunAsync(RhinoHost.Native(
            from font in IO.lift(static () => Font.FromQuartetProperties("Arial", bold: false, italic: false))
            from small in Fonts.Mesh(font, "H", 2d, ModelGrid.Model)
            from first in use(() => small.Geometry)
            from initial in use(() => AreaMassProperties.Compute(first))
            from large in Fonts.Mesh(font, "H", 4d, ModelGrid.Model)
            from second in use(() => large.Geometry)
            from final in use(() => AreaMassProperties.Compute(second))
            select (initial.Area, large.TriangleArea, final.Area)));
        Assert.True(original > 0d);
        Assert.Equal(4 * original, measured, 4 * original * RhinoMath.SqrtEpsilon);
        Assert.Equal(measured, stated, measured * ModelGrid.Model.Relative);
    }
#endif

    [Fact]
    public async Task ExplicitStyleAndOverridesApplyToAnnotationWithoutChangingParent() {
        (Guid requested, Guid used, double height, double gap, double parentHeight, double parentGap, bool overrides) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from parent in DimensionStyles.Table.Put(doc, Some<ComponentRef<DimensionStyle>>(new ComponentRef<DimensionStyle>.ByName("Label style")), [
                    Step.Set<DimensionStyle, double>(static row => row.TextHeight, static (row, height) => row.TextHeight = height, 3d),
                    Step.Set<DimensionStyle, double>(static row => row.TextGap, static (row, gap) => row.TextGap = gap, 1.25d),
                ])
                from text in use(Annotations.Create(doc, static style => TextEntity.Create("Label", Plane.WorldXY, style, wrapped: false, 0d, 0d),
                    Some<ComponentRef<DimensionStyle>>(new ComponentRef<DimensionStyle>.ById(parent.Id)), [
                        Step.Set<DimensionStyle, double>(static row => row.TextHeight, static (row, height) => row.TextHeight = height, 7.5d),
                    ]))
                let stored = doc.DimStyles.Find(parent.Id, ignoreDeleted: false)
            from effective in use(() => text.GetDimensionStyle(stored))
                select (parent.Id, text.DimensionStyleId, effective.TextHeight, effective.TextGap, stored.TextHeight, stored.TextGap, text.HasPropertyOverrides)));

        Assert.Equal(requested, used);
        Assert.Equal((7.5d, 1.25d, 3d, 1.25d, true), (height, gap, parentHeight, parentGap, overrides));
    }

    [Fact]
    public async Task LinetypeRetainsStrokeGapOrderWhenRemovingItsTaperWaist() {
        int[] pattern = [5, -2, 1, -4];
        Point2d start = new(0d, 1d);
        Point2d waist = new(0.5d, 0.75d);
        Point2d end = new(1d, 0.25d);
        (double[] stored, Seq<double> decoded, Point2d[] tapered, Point2d[] simplified) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from row in Linetypes.Table.Put(doc, Some<ComponentRef<Linetype>>(new ComponentRef<Linetype>.ByName("Asymmetric dash")), [
                Linetypes.SetPattern(toSeq(pattern).Map(static value => UnitsNet.Length.FromMillimeters(value))),
                Linetypes.SetTaper(start.Y, waist, end.Y),
            ])
            let before = row.GetTaperPoints()
            from changed in Linetypes.Table.Put(doc, Some<ComponentRef<Linetype>>(new ComponentRef<Linetype>.ById(row.Id)), [Linetypes.SetTaper(start.Y, None, end.Y)])
            let edited = doc.Linetypes.FindIndex(row.Index)
            select (Enumerable.Range(0, edited.SegmentCount).Select(index => {
                edited.GetSegment(index, out double length, out bool solid);
                return solid ? length : -length;
            }).ToArray(), Linetypes.Pattern(edited).Map(static value => value.Millimeters.ToDouble()).Strict(), before, edited.GetTaperPoints())));

        Assert.Equal(pattern.Select(static value => (double)value), stored);
        Assert.Equal(stored, decoded.ToArray());
        Assert.Equal([start, waist, end], tapered);
        Assert.Equal([start, end], simplified);
    }
}
