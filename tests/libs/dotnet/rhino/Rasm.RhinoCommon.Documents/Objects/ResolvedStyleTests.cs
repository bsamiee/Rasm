using System.Drawing;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ResolvedStyleTests {
    private static readonly Guid s_detail = Guid.NewGuid();

    // --- [MODELS]

    private static (int Joinery, int Site, int Dashed, int Paint, int Pattern) Rows(RhinoDoc doc) {
        using Linetype dashed = new() { Name = "Joinery line" };
        dashed.AppendSegment(4, isSolid: true);
        dashed.AppendSegment(2, isSolid: false);
        using Material paint = new() { Name = "Joinery paint", DiffuseColor = Color.Ivory };
        int line = doc.Linetypes.Add(dashed);
        int coat = doc.Materials.Add(paint);
        using Layer joinery = new() { Name = "Joinery", Color = Color.Teal, PlotColor = Color.DarkSlateGray, PlotWeight = 0.35, LinetypeIndex = line, RenderMaterialIndex = coat };
        joinery.SetPerViewportColor(s_detail, Color.Crimson);
        joinery.SetPerViewportPlotColor(s_detail, Color.Navy);
        joinery.SetPerViewportPlotWeight(s_detail, 0.7);
        using HatchPattern basis = HatchPattern.Defaults.Hatch1;
        using HatchPattern pattern = new(basis) { Name = "Joinery hatch" };
        using Layer site = new() { Name = "Site", Color = Color.SaddleBrown, PlotColor = Color.DimGray, PlotWeight = 0.13 };
        return (doc.Layers.Add(joinery), doc.Layers.Add(site), line, coat, doc.HatchPatterns.Add(pattern));
    }

    private static ObjectAttributes ByParent(int layer = 0)
        => new() {
            LayerIndex = layer,
            ColorSource = ObjectColorSource.ColorFromParent,
            PlotColorSource = ObjectPlotColorSource.PlotColorFromParent,
            PlotWeightSource = ObjectPlotWeightSource.PlotWeightFromParent,
            LinetypeSource = ObjectLinetypeSource.LinetypeFromParent,
            MaterialSource = ObjectMaterialSource.MaterialFromParent,
            SectionAttributesSource = ObjectSectionAttributesSource.FromParent,
        };

    private static IO<(Guid House, PlacedObject Piece)> Nested(RhinoDoc doc, GeometryBase shape, ObjectAttributes worn, ObjectAttributes inner, ObjectAttributes outer)
        => from house in IO.lift(() => {
            InstanceDefinition bay = doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Bay", "", Point3d.Origin, [shape], [worn])];
            using InstanceReferenceGeometry placed = new(bay.Id, Transform.Translation(3, 0, 0));
            return doc.Objects.AddInstanceObject(
                doc.InstanceDefinitions.Add("House", "", Point3d.Origin, [placed], [inner]), Transform.Rotation(0.5, Vector3d.ZAxis, Point3d.Origin), outer);
        })
           from pieces in new ObjectTarget.Ids([house]).In(doc).Bind(static found => Instances.Placed(found))
           select (house, Assert.Single(pieces));

    private static (int Drawn, int Plotted, PlotWeight Weight, string Line, int Material, int Hatch) Look(ResolvedStyle style)
        => (style.DrawColor.ToArgb(), style.PlotColor.ToArgb(), style.PlotWeight, style.Linetype.PatternString(millimeters: true), style.Material.Index, style.Section.HatchIndex);

    // --- [NESTING]

    [Fact]
    public async Task AWallByParentWearsTheLayerAroundItAsTheDetailShowsItAndIsCutInTheStyleOfThePlane()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from rows in IO.lift(() => Rows(doc))
            from wall in use(static () => new BoundingBox(0, 0, 0, 4, 0.3, 3).ToBrep())
            from worn in use(static () => ByParent())
            from inner in use(() => new ObjectAttributes { LayerIndex = rows.Joinery, SectionAttributesSource = ObjectSectionAttributesSource.FromSectioner })
            from outer in use(() => ByParent(rows.Site))
            from nested in Nested(doc, wall, worn, inner, outer)
            from poche in use(() => new SectionStyle { HatchIndex = rows.Pattern, HatchScale = 2, BackgroundFillMode = SectionBackgroundFillMode.SolidColor })
            from cutting in use(static () => new ObjectAttributes {
                ColorSource = ObjectColorSource.ColorFromObject,
                ObjectColor = Color.Goldenrod,
                SectionAttributesSource = ObjectSectionAttributesSource.FromObject,
            })
            from dressed in IO.lift(() => cutting.SetCustomSectionStyle(poche))
            from cut in ClippingPlanes.Add(doc, Plane.WorldXY, [], cutting)
            let plane = Assert.IsType<ClippingPlaneObject>(doc.Objects.FindId(cut))
            from model in ResolvedStyle.Of(doc, nested.Piece)
            from detail in ResolvedStyle.Of(doc, nested.Piece, s_detail, plane)
            from compared in IO.lift(() => {
                Assert.Equal((Color.Teal.ToArgb(), Color.DarkSlateGray.ToArgb(), PlotWeight.FromHost(0.35)), (model.DrawColor.ToArgb(), model.PlotColor.ToArgb(), model.PlotWeight));
                Assert.Equal((Color.Crimson.ToArgb(), Color.Navy.ToArgb(), PlotWeight.FromHost(0.7)), (detail.DrawColor.ToArgb(), detail.PlotColor.ToArgb(), detail.PlotWeight));
                Assert.Equal((rows.Dashed, rows.Paint), (detail.Linetype.Index, detail.Material.Index));
                Assert.Equal((rows.Pattern, 2d, 0.7), (detail.Section.HatchIndex, detail.Section.HatchScale, detail.Section.BoundaryPlotWeightMillimeters));
                Assert.All([detail.Section.HatchPatternColor, detail.Section.BoundaryColor, detail.Section.BackgroundFillColor], static color => Assert.Equal(Color.Goldenrod.ToArgb(), color.ToArgb()));
                using Linetype edge = detail.Section.GetBoundaryLinetype();
                Assert.InRange(edge.SegmentCount, 0, 1);
                Assert.True(detail.Hatch.IsNone);
            })
            select unit));

    [Fact]
    public async Task APieceNobodyAroundStatesAStyleForWearsTheLayerOfTheInstanceItStandsIn()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from rows in IO.lift(() => Rows(doc))
            from wall in use(static () => new BoundingBox(0, 0, 0, 4, 0.3, 3).ToBrep())
            from worn in use(static () => ByParent())
            from inner in use(() => ByParent(rows.Joinery))
            from outer in use(() => ByParent(rows.Site))
            from nested in Nested(doc, wall, worn, inner, outer)
            from style in ResolvedStyle.Of(doc, nested.Piece, s_detail)
            from compared in IO.lift(() => {
                Assert.Equal((Color.Crimson.ToArgb(), Color.Navy.ToArgb(), PlotWeight.FromHost(0.7), rows.Dashed),
                    (style.DrawColor.ToArgb(), style.PlotColor.ToArgb(), style.PlotWeight, style.Linetype.Index));
                Assert.Equal((RhinoMath.UnsetIntIndex, Color.Crimson.ToArgb()), (style.Section.HatchIndex, style.Section.BoundaryColor.ToArgb()));
            })
            select unit));

    [Fact]
    public async Task APieceTakenOutOfItsBlocksWearsWhatItWoreInside()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from rows in IO.lift(() => Rows(doc))
            from edge in use(static () => new LineCurve(new Point3d(0, 0, 0), new Point3d(4, 0, 0)))
            from worn in use(static () => ByParent())
            from poche in use(() => new SectionStyle { HatchIndex = rows.Pattern })
            from line in use(static () => new Linetype { Name = "Made for one bay" })
            from inner in use(() => new ObjectAttributes {
                LayerIndex = rows.Joinery,
                LinetypeSource = ObjectLinetypeSource.LinetypeFromObject,
                SectionAttributesSource = ObjectSectionAttributesSource.FromObject,
            })
            from outer in use(() => ByParent(rows.Site))
            from dressed in IO.lift(() => {
                line.AppendSegment(9, isSolid: true);
                line.AppendSegment(1, isSolid: false);
                inner.SetCustomLinetype(line);
                inner.SetCustomSectionStyle(poche);
            })
            from nested in Nested(doc, edge, worn, inner, outer)
            from inside in ResolvedStyle.Of(doc, nested.Piece).Map(Look)
            from exploded in Instances.Explode(doc, new ObjectTarget.Ids([nested.House]), nested: true)
            from alone in ResolvedStyle.Of(doc, Assert.IsType<CurveObject>(doc.Objects.FindId(Assert.Single(exploded)))).Map(Look)
            from compared in IO.lift(() => {
                Assert.Equal(inside, alone);
                Assert.Equal((line.PatternString(millimeters: true), rows.Pattern), (inside.Line, inside.Hatch));
            })
            select unit));

    [Fact]
    public async Task AWallTwoBlocksDeepWearsTheListedLinetypeOfAHouseThatHasALineOfItsOwn()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from rows in IO.lift(() => Rows(doc))
            from edge in use(static () => new LineCurve(new Point3d(0, 0, 0), new Point3d(4, 0, 0)))
            from worn in use(static () => ByParent())
            from inner in use(() => ByParent(rows.Joinery))
            from line in use(static () => new Linetype { Name = "Made for one house" })
            from outer in use(() => new ObjectAttributes { LayerIndex = rows.Site, LinetypeSource = ObjectLinetypeSource.LinetypeFromObject, LinetypeIndex = rows.Dashed })
            from dressed in IO.lift(() => {
                line.AppendSegment(9, isSolid: true);
                line.AppendSegment(1, isSolid: false);
                outer.SetCustomLinetype(line);
            })
            from nested in Nested(doc, edge, worn, inner, outer)
            from wall in ResolvedStyle.Of(doc, nested.Piece)
            from house in ResolvedStyle.Of(doc, nested.Piece.Owner)
            from compared in IO.lift(() => {
                Assert.Equal(line.PatternString(millimeters: true), house.Linetype.PatternString(millimeters: true));
                Assert.Equal(rows.Dashed, wall.Linetype.Index);
            })
            select unit));

    // --- [FILLS]

    [Fact]
    public async Task AHatchInABlockTakesItsEdgeFromTheInstanceAndItsPrintedEdgeFromItsOwnLayer()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from rows in IO.lift(() => Rows(doc))
            from boundary in use(static () => new Circle(Plane.WorldXY, 2).ToNurbsCurve())
            from hatch in use(() => Assert.Single(Hatch.Create(boundary, rows.Pattern, 0.25, 3, doc.ModelAbsoluteTolerance)))
            from worn in use(() => {
                ObjectAttributes held = ByParent(rows.Site);
                (held.HatchBoundaryVisible, held.HatchBoundaryColorSource, held.HatchBoundaryPlotColorSource) = (true, ItemColorSource.ColorFromParent, ItemColorSource.ColorFromLayer);
                return held;
            })
            from inner in use(() => new ObjectAttributes { LayerIndex = rows.Joinery })
            from outer in use(static () => new ObjectAttributes())
            from nested in Nested(doc, hatch, worn, inner, outer)
            from style in ResolvedStyle.Of(doc, nested.Piece, s_detail)
            from compared in IO.lift(() => {
                SectionStyle filled = Assert.Single(style.Hatch.ToSeq());
                Assert.Equal((rows.Pattern, 3d, 0.25), (filled.HatchIndex, filled.HatchScale, filled.HatchRotationRadians));
                Assert.Equal((Color.Crimson.ToArgb(), Color.Navy.ToArgb()), (filled.HatchPatternColor.ToArgb(), filled.HatchPatternPrintColor.ToArgb()));
                Assert.Equal((Color.Crimson.ToArgb(), Color.DimGray.ToArgb(), 0.7), (filled.BoundaryColor.ToArgb(), filled.BoundaryPrintColor.ToArgb(), filled.BoundaryPlotWeightMillimeters));
                Assert.Equal((true, SectionBackgroundFillMode.None), (filled.BoundaryVisible, filled.BackgroundFillMode));
            })
            select unit));

    [Fact]
    public async Task AnOpenSurfaceShowsNoHatchInAStyleThatFillsSolidsAlone()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from rows in IO.lift(() => Rows(doc))
            from poche in use(() => new SectionStyle { HatchIndex = rows.Pattern, SectionFillRule = ObjectSectionFillRule.SolidObjects })
            from attributes in use(static () => new ObjectAttributes { SectionAttributesSource = ObjectSectionAttributesSource.FromObject })
            from solid in use(static () => new BoundingBox(0, 0, 0, 4, 0.3, 3).ToBrep())
            from open in use(static () => new PlaneSurface(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3)))
            from ids in IO.lift(() => {
                attributes.SetCustomSectionStyle(poche);
                return Seq(doc.Objects.AddBrep(solid, attributes), doc.Objects.AddSurface(open, attributes));
            })
            from found in new ObjectTarget.Ids(ids).In(doc)
            from styles in found.MapM(item => ResolvedStyle.Of(doc, item))
            from compared in IO.lift(() => Assert.Equal([rows.Pattern, RhinoMath.UnsetIntIndex], styles.Map(static style => style.Section.HatchIndex)))
            select unit));
}
