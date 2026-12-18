using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Styles;

public static class ViewportStyles {
    private static readonly Lazy<DisplayModeDefinition> s_paleGum = new(static () =>
        Mode("Pale Gum", DisplayModeDescription.ShadedId,
            ViewportAppearance.Background(ColorTranslator.FromHtml("#fff8f7"), Some(ColorTranslator.FromHtml("#ede1e4"))),
            new ViewportMaterial(ColorTranslator.FromHtml("#ffbfbf")) {
                Shine = Material.MaxShine * 0.05d, ShineIntensity = Some(5), Transparency = 0.35d, Reflectivity = 0.05d,
            }.Override,
            ViewportAppearance.Edges(ColorTranslator.FromHtml("#987580"), meshEdges: false),
            ViewportAppearance.Shadows(30, quality: 8, blur: 7d, color: Some(ColorTranslator.FromHtml("#94717a"))),
            ViewportAppearance.ShadowGround(visible: true),
            ViewportAppearance.Lighting(DisplayPipelineAttributes.LightingSchema.AmbientOcclusion, Some(ColorTranslator.FromHtml("#9a8990")))));

    private static readonly Lazy<Seq<DisplayModeDefinition>> s_architectural = new(ArchitecturalPresets);

    public static DisplayModeDefinition PaleGum => s_paleGum.Value;

    public static Seq<DisplayModeDefinition> Architectural => s_architectural.Value;

    private static Seq<DisplayModeDefinition> ArchitecturalPresets() {
        Color paper = ColorTranslator.FromHtml("#f8f6f0");
        Color ink = ColorTranslator.FromHtml("#24282e");
        Color fineInk = ColorTranslator.FromHtml("#666b71");
        Color coolPaper = ColorTranslator.FromHtml("#edf3f4");
        Color navy = ColorTranslator.FromHtml("#142e45");
        Color blueprintInk = ColorTranslator.FromHtml("#e7f4f9");
        Color blueprintDetail = ColorTranslator.FromHtml("#87b4cc");
        Color marine = ColorTranslator.FromHtml("#254d5c");
        Color solarInk = ColorTranslator.FromHtml("#435e9c");
        Color topologyInk = ColorTranslator.FromHtml("#647984");
        Color defectInk = ColorTranslator.FromHtml("#b4523e");
        Step<DisplayModeDescription> ceramicLights = DisplayModes.Lighting(
            (new(-0.64d, -0.53d, -0.56d), Color.White),
            (new(0.72d, 0.31d, -0.62d), ColorTranslator.FromHtml("#98bac8")));
        Seq<TechnicalStyle> drafting = [
            new(TechnicalLine.Silhouettes, Some(ink), 2),
            new(TechnicalLine.Edges, Some(fineInk), 1),
            new(TechnicalLine.Intersections, Some(fineInk), 1),
        ];
        DisplayModeDefinition solar = Mode("Sun Shadows", DisplayModeDescription.ShadedId,
            ViewportAppearance.Background(ColorTranslator.FromHtml("#f3f5fb")),
            ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#fffaf0")),
            ViewportAppearance.Curves(Some((solarInk, 1))),
            ViewportAppearance.Shadows(75, quality: 1, blur: 1d, color: Some(solarInk)),
            ViewportAppearance.ShadowGround(visible: true),
            ViewportAppearance.Lighting(DisplayPipelineAttributes.LightingSchema.SceneLighting, Some(ColorTranslator.FromHtml("#8199cb")), lightColors: Some(false)));
        return [
            PaleGum,
            Mode("Chalk Maquette", DisplayModeDescription.AmbientOcclusionId,
                ViewportAppearance.Background(ColorTranslator.FromHtml("#e4e7e7"), Some(paper)),
                ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#faf6e9")),
                ViewportAppearance.Shadows(49, quality: 10, blur: 10d, color: Some(ColorTranslator.FromHtml("#585b62"))),
                ViewportAppearance.ShadowGround(visible: true)),
            Mode("Layer Diagram", DisplayModeDescription.ShadedId, ViewportAppearance.Background(paper),
                ViewportAppearance.Curves(), ViewportAppearance.Edges(ink), ViewportAppearance.ObjectColors(),
                ViewportAppearance.Lighting(DisplayPipelineAttributes.LightingSchema.None)),
            Mode("Blueprint", DisplayModeDescription.TechId,
                ViewportAppearance.Background(navy), ViewportAppearance.Section(Some((blueprintInk, 2)), Some(ColorTranslator.FromHtml("#375771"))))
                .Styled(TechnicalDrawing(ColorTranslator.FromHtml("#1d3a53"), [
                    new(TechnicalLine.Silhouettes, Some(blueprintInk), 2),
                    new(TechnicalLine.Edges, Some(ColorTranslator.FromHtml("#b3d3e3")), 1),
                    new(TechnicalLine.Creases, Some(blueprintDetail), 1),
                    new(TechnicalLine.Intersections, Some(blueprintDetail), 1),
                ], Some((blueprintDetail, 1)))),
            Mode("Section Poché", DisplayModeDescription.ShadedId, ViewportAppearance.Background(paper),
                ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#eee8dc")),
                ViewportAppearance.Edges(fineInk, meshEdges: false),
                ViewportAppearance.Section(fill: Some(ink)),
                ViewportAppearance.Shadows(18, quality: 6, blur: 5d)),
            solar,
            Mode("Construction Axon", DisplayModeDescription.TechId, ViewportAppearance.Background(coolPaper))
                .Styled(TechnicalDrawing(coolPaper,
                    drafting.Add(new(TechnicalLine.Hidden, Some(ColorTranslator.FromHtml("#a5bac4")), 1)),
                    Some((marine, 1)))),
            Mode("Ink Elevation", DisplayModeDescription.PenId, ViewportAppearance.Background(paper),
                ViewportAppearance.Section(Some((ink, 2))))
                .Styled(TechnicalDrawing(paper, drafting, Some((fineInk, 1)))),
            Mode("Etched Plate", DisplayModeDescription.MonochromeId, ViewportAppearance.Background(paper),
                ViewportAppearance.Shadows(0, quality: 0, blur: 0d), ViewportAppearance.ShadowGround(visible: false))
                .Styled(TechnicalDrawing(ColorTranslator.FromHtml("#efe4d0"), drafting, Some((fineInk, 1)),
                    DisplayPipelineAttributes.LightingSchema.DefaultLighting)
                    + new ParallelLineShading(WidthInPixels: 1, SeparationInLines: 5, RotationInDegrees: 23).Appearance),
            Mode("Contour Drawing", DisplayModeDescription.PenId, ViewportAppearance.Background(paper))
                .Styled(TechnicalDrawing(paper, [new(TechnicalLine.Silhouettes, Some(ink), 3)])),
            Mode("Shaded Ink", DisplayModeDescription.MonochromeId,
                ViewportAppearance.Background(ColorTranslator.FromHtml("#e7e9e6"), Some(ColorTranslator.FromHtml("#c2c8c7"))),
                ViewportAppearance.Shadows(50, quality: 4, blur: 3d, color: Some(ink)),
                ViewportAppearance.ShadowGround(visible: true))
                .Styled(TechnicalDrawing(ColorTranslator.FromHtml("#d2d7ce"), [
                    new(TechnicalLine.Silhouettes, Some(ink), 3),
                    new(TechnicalLine.Creases, Some(ink), 2),
                ], lighting: DisplayPipelineAttributes.LightingSchema.DefaultLighting)),
            Mode("Silhouette", DisplayModeDescription.ShadedId, ViewportAppearance.Background(paper),
                ViewportAppearance.SurfaceColor(ink), ViewportAppearance.Section(fill: Some(ink)),
                ViewportAppearance.Lighting(DisplayPipelineAttributes.LightingSchema.None)),
            Mode("Drawing Underlay", DisplayModeDescription.GhostedId,
                ViewportAppearance.Background(ColorTranslator.FromHtml("#f7faf9")),
                new ViewportMaterial(ColorTranslator.FromHtml("#aebfc2")) { Transparency = 0.78d }.Override,
                ViewportAppearance.Curves(),
                ViewportAppearance.Lighting(DisplayPipelineAttributes.LightingSchema.None)),
            Mode("Structure Through Cladding", DisplayModeDescription.XRayId, ViewportAppearance.Background(coolPaper),
                new ViewportMaterial(ColorTranslator.FromHtml("#c0d4d8")) { Transparency = 0.64d }.Override,
                ViewportAppearance.Edges(marine), ViewportAppearance.Curves(Some((marine, 2))),
                DisplayModes.Attributes(static attributes => attributes.XrayAllObjects = true)),
            Mode("Ghosted Assembly", DisplayModeDescription.GhostedId,
                ViewportAppearance.Background(ColorTranslator.FromHtml("#e4eaed"), Some(ColorTranslator.FromHtml("#b4c3ce"))),
                ViewportAppearance.Edges(fineInk, meshEdges: false), ViewportAppearance.ObjectColors(transparent: true),
                DisplayModes.Attributes(static attributes => {
                    attributes.FrontMaterial.Transparency = 0.52d;
                    attributes.BackMaterial.Transparency = 0.52d;
                })),
            Mode("Dithered Massing", DisplayModeDescription.ShadedId, ViewportAppearance.Background(paper),
                ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#496c66")), ViewportAppearance.Edges(marine, meshEdges: false),
                DisplayModes.Attributes(static attributes => {
                    attributes.DisableTransparency = false;
                    attributes.SetDitherTransparencyEffect(0.57f);
                })),
            Mode("Faceted Card", DisplayModeDescription.ShadedId,
                ViewportAppearance.Background(ColorTranslator.FromHtml("#e3eaf0")),
                new ViewportMaterial(ColorTranslator.FromHtml("#e9c79e")) { FlatShaded = true }.Override),
            Mode("Glazed Ceramic", DisplayModeDescription.ShadedId,
                ViewportAppearance.Background(ColorTranslator.FromHtml("#d5dedf"), Some(ColorTranslator.FromHtml("#8eaaae"))),
                new ViewportMaterial(ColorTranslator.FromHtml("#538887")) {
                    Shine = Material.MaxShine * 0.44d, ShineIntensity = Some(62), Reflectivity = 0.16d,
                }.Override, Step.Then<DisplayModeDescription>(draft => Native.Available ? ceramicLights.Run(draft) : IO.pure(draft))),
            Mode("Glazing Study", DisplayModeDescription.ShadedId,
                ViewportAppearance.Background(ColorTranslator.FromHtml("#eef2f2"), Some(ColorTranslator.FromHtml("#aac3ce"))),
                new ViewportMaterial(ColorTranslator.FromHtml("#b3d3dc")) {
                    Shine = Material.MaxShine * 0.57d, ShineIntensity = Some(55), Transparency = 0.83d, IndexOfRefraction = 1.44d, Reflectivity = 0.13d,
                }.Override,
                ViewportAppearance.Edges(ColorTranslator.FromHtml("#638f9d"), meshEdges: false),
                DisplayModes.Attributes(static attributes => attributes.ShadowTransparencyTolerance = 0)),
            Mode("Project Materials", DisplayModeDescription.RenderedId,
                DisplayModes.Attributes(static attributes => attributes.UseAssignedObjectMaterial = true)),
            Mode("Material Proof", DisplayModeDescription.RenderedId,
                ViewportAppearance.Background(ColorTranslator.FromHtml("#d7d9d9")),
                ViewportAppearance.Shadows(0, quality: 0, blur: 0d), ViewportAppearance.ShadowGround(visible: false),
                DisplayModes.Attributes(static attributes => attributes.UseAssignedObjectMaterial = true),
                ViewportAppearance.Lighting(DisplayPipelineAttributes.LightingSchema.DefaultLighting, lightColors: Some(false))),
            Mode("Section Materials", DisplayModeDescription.ShadedId,
                ViewportAppearance.Background(ColorTranslator.FromHtml("#f9f5ed")),
                ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#e2d8c7")),
                ViewportAppearance.Edges(ColorTranslator.FromHtml("#938471"), meshEdges: false),
                ViewportAppearance.SectionStyles()),
            Mode("Open Cutaway", DisplayModeDescription.ShadedId,
                ViewportAppearance.Background(ColorTranslator.FromHtml("#eaf0ee"), Some(ColorTranslator.FromHtml("#c7d5d2"))),
                ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#eeeee3")),
                ViewportAppearance.Edges(ColorTranslator.FromHtml("#797e71"), meshEdges: false),
                ViewportAppearance.Section(Some((marine, 2))),
                ViewportAppearance.Shadows(27, quality: 7, blur: 6d), ViewportAppearance.ShadowGround(visible: true)),
            Mode("Backface Review", DisplayModeDescription.ShadedId, ViewportAppearance.Background(coolPaper),
                ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#c0cdd0")), ViewportAppearance.Edges(fineInk),
                DisplayModes.Attributes(static attributes => {
                    attributes.BackfaceDisplayStyle = DisplayPipelineAttributes.BackfaceStyle.SingleColorAllBackfaces;
                    attributes.BackMaterialDiffuseColor = ColorTranslator.FromHtml("#be4f47");
                })),
            Mode("Mesh Survey", DisplayModeDescription.ShadedId, ViewportAppearance.Background(coolPaper),
                DisplayModes.Attributes(attributes => {
                    attributes.ShadeVertexColors = true;
                    attributes.ShowMeshEdges = true;
                    attributes.ShowMeshNakedEdges = true;
                    attributes.ShowMeshNonmanifoldEdges = true;
                    attributes.MeshSpecificAttributes.ShowMeshWires = true;
                    attributes.MeshSpecificAttributes.AllMeshWiresColor = fineInk;
                    attributes.MeshEdgeColor = fineInk;
                    attributes.MeshNakedEdgeColor = ColorTranslator.FromHtml("#327381");
                    attributes.MeshNonmanifoldEdgeColor = defectInk;
                    attributes.MeshNakedEdgeThickness = 2;
                    attributes.MeshNonmanifoldEdgeThickness = 2;
                })),
            Mode("Surface Flow", DisplayModeDescription.ShadedId, ViewportAppearance.Background(coolPaper),
                ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#dde5e4")),
                ViewportAppearance.Edges(marine, meshEdges: false),
                ViewportAppearance.Isocurves(ColorTranslator.FromHtml("#59769a"), ColorTranslator.FromHtml("#b66c47")),
                DisplayModes.Attributes(static attributes => attributes.ShowTangentSeams = true)),
            Mode("SubD Topology", DisplayModeDescription.ShadedId, ViewportAppearance.Background(coolPaper),
                ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#d5e0e2")),
                ViewportAppearance.Edges(marine, width: 2, meshEdges: false),
                DisplayModes.Attributes(attributes => {
                    attributes.ShowSubDEdges = true;
                    attributes.ShowSubDNonmanifoldEdges = true;
                    attributes.SubDSmoothInteriorEdgeColorUsage = DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll;
                    attributes.SubDSmoothInteriorEdgeColor = topologyInk;
                    attributes.SubDSmoothInteriorThicknessUsage = DisplayPipelineAttributes.SubDThicknessUse.Pixels;
                    attributes.SubDSmoothInteriorEdgeThickness = 1;
                    attributes.SubDNonManifoldEdgeColorUsage = DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll;
                    attributes.SubDNonManifoldEdgeColor = defectInk;
                    attributes.SubDNonManifoldThicknessUsage = DisplayPipelineAttributes.SubDThicknessUse.Pixels;
                    attributes.SubDNonManifoldEdgeThickness = 3;
                })),
            Mode("Assembly Ink", DisplayModeDescription.MonochromeId, ViewportAppearance.Background(paper))
                .Styled(TechnicalDrawing(paper, drafting.Map(static line => line with { Thickness = 1 }), Some((fineInk, 1)))),
            solar with {
                Name = "Daylight Section",
                Steps = solar.Steps + Seq(ViewportAppearance.SectionStyles(fills: false),
                    DisplayModes.Attributes(static attributes => attributes.ShadowsIgnoreUserDefinedClippingPlanes = true)),
            },
        ];
    }

    /// <summary>Composes occluding faces and independently styled Rhino technical line families.</summary>
    public static DisplayModeAppearance TechnicalDrawing(Option<Color> surfaceColor, Seq<TechnicalStyle> lines, Option<(Color Color, int Thickness)> curves = default,
        DisplayPipelineAttributes.LightingSchema lighting = DisplayPipelineAttributes.LightingSchema.None) {
        (Seq<Step<DisplayModeDescription>> strokes, HashMap<ModeKey, ModeValue> keys) = TechnicalStyle.Edits(lines);
        Seq<Step<DisplayModeDescription>> unlit = lighting is DisplayPipelineAttributes.LightingSchema.None
            ? [ViewportAppearance.Shadows(0, quality: 0, blur: 0d), ViewportAppearance.ShadowGround(visible: false)]
            : [];
        return new([
            ViewportAppearance.WithoutEdges, surfaceColor.Match(Some: ViewportAppearance.SurfaceColor, None: static () => ViewportAppearance.ObjectColors()),
            ViewportAppearance.Lighting(lighting),
            DisplayModes.Attributes(static attributes => {
                attributes.XrayAllObjects = false;
                attributes.ShowCurves = false;
            }),
            .. unlit,
            .. curves.Map(stroke => ViewportAppearance.Curves(Some(stroke))).ToSeq(),
            .. strokes,
        ], keys);
    }

    private static DisplayModeDefinition Mode(string name, Guid basis, params Seq<Step<DisplayModeDescription>> steps)
        => new(name, basis) {
            Steps = [
                DisplayModes.Attributes(static attributes => {
                    DisplayPipelineAttributes.ViewDisplayAttributes view = attributes.ViewSpecificAttributes;
                    view.UseDocumentGrid = false;
                    view.DrawGrid = false;
                    view.DrawGridAxes = false;
                    view.DrawZAxis = false;
                    view.DrawWorldAxes = false;
                    attributes.ShowClippingPlanes = false;
                    attributes.ShowLights = false;
                    attributes.ShowPoints = false;
                    attributes.ShowPointClouds = false;
                    attributes.ShowCurves = false;
                    attributes.ShadowsIgnoreUserDefinedClippingPlanes = false;
                }),
                ViewportAppearance.WithoutEdges,
                .. steps,
            ],
        };
}
