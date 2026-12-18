using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Styles;

public static class ViewportStyles {
    private static readonly Lazy<DisplayModeDefinition> s_paleGum = new(static () =>
        ShadedStudy("Pale Gum", DisplayModeDescription.AmbientOcclusionId,
            new ViewportMaterial(ColorTranslator.FromHtml("#ffbfbf")) {
                Shine = Material.MaxShine * 0.05d, ShineIntensity = Some(5), Transparency = 0.28d,
            },
            ColorTranslator.FromHtml("#fff8f7"), Some(ColorTranslator.FromHtml("#ded0d5")),
            ViewportAppearance.Edges(ColorTranslator.FromHtml("#987580"), meshEdges: false),
            ViewportAppearance.Shadows(33, quality: 8, blur: 7d, color: Some(ColorTranslator.FromHtml("#94717a"))),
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
        Seq<ViewportLight> ceramicLights = [
            new(new(-0.53d, -0.58d, -0.62d), ColorTranslator.FromHtml("#fff0d6"), ColorTranslator.FromHtml("#fff8ed")) { Intensity = 0.78d },
            new(new(0.72d, 0.25d, -0.64d), ColorTranslator.FromHtml("#93afb3"), Color.Black) { Intensity = 0.38d },
            new(new(0.43d, -0.37d, 0.82d), ColorTranslator.FromHtml("#4f8c9e"), ColorTranslator.FromHtml("#b2ebff")) { Intensity = 0.57d },
        ];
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
            ViewportAppearance.Lighting(DisplayPipelineAttributes.LightingSchema.SceneLighting, ambient: Some(ColorTranslator.FromHtml("#8199cb")), lightColors: Some(value: false)));
        return [
            PaleGum,
            ShadedStudy("Chalk Maquette", DisplayModeDescription.AmbientOcclusionId,
                new ViewportMaterial(ColorTranslator.FromHtml("#fbf3df")) { ShineIntensity = Some(0) },
                ColorTranslator.FromHtml("#d9d7ce"), Some(paper),
                ViewportAppearance.Shadows(47, quality: 10, blur: 10d, color: Some(ColorTranslator.FromHtml("#555758"))),
                ViewportAppearance.ShadowGround(visible: true)),
            Mode("Layer Diagram", DisplayModeDescription.ShadedId, ViewportAppearance.Background(paper),
                ViewportAppearance.Curves(), ViewportAppearance.Edges(ink), ViewportAppearance.ObjectColors(),
                ViewportAppearance.Lighting(DisplayPipelineAttributes.LightingSchema.None)),
            PaperDrawing("Blueprint", DisplayModeDescription.TechId, navy, Some(ColorTranslator.FromHtml("#1d3a53")), [
                    new(TechnicalLine.Silhouettes, Some(blueprintInk), 2),
                    new(TechnicalLine.Edges, Some(ColorTranslator.FromHtml("#b3d3e3")), 1),
                    new(TechnicalLine.Creases, Some(blueprintDetail), 1),
                    new(TechnicalLine.Intersections, Some(blueprintDetail), 1),
                ], Some((blueprintDetail, 1)))
                .Styled(new([ViewportAppearance.Section(Some((blueprintInk, 2)), Some(ColorTranslator.FromHtml("#375771")))], [])),
            Mode("Section Poché", DisplayModeDescription.ShadedId, ViewportAppearance.Background(paper),
                ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#eee8dc")),
                ViewportAppearance.Edges(fineInk, meshEdges: false),
                ViewportAppearance.Section(fill: Some(ink)),
                ViewportAppearance.Shadows(18, quality: 6, blur: 5d)),
            solar,
            PaperDrawing("Construction Axon", DisplayModeDescription.TechId, coolPaper, Some(coolPaper),
                drafting.Add(new(TechnicalLine.Hidden, Some(ColorTranslator.FromHtml("#a5bac4")), 1)), Some((marine, 1))),
            Mode("Ink Elevation", DisplayModeDescription.PenId, ViewportAppearance.Background(paper),
                ViewportAppearance.Section(Some((ink, 2))))
                .Styled(TechnicalDrawing(paper, drafting, Some((fineInk, 1)))),
            Mode("Etched Plate", DisplayModeDescription.MonochromeId, ViewportAppearance.Background(paper),
                ViewportAppearance.Shadows(0, quality: 0, blur: 0d), ViewportAppearance.ShadowGround(visible: false))
                .Styled(TechnicalDrawing(ColorTranslator.FromHtml("#efe4d0"), drafting, Some((fineInk, 1)),
                    DisplayPipelineAttributes.LightingSchema.DefaultLighting)
                    + new ParallelLineShading(WidthInPixels: 1, SeparationInLines: 5, RotationInDegrees: 23).Appearance),
            PaperDrawing("Contour Drawing", DisplayModeDescription.PenId, paper, Some(paper), [new(TechnicalLine.Silhouettes, Some(ink), 3)]),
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
            ShadedStudy("Glazed Ceramic", DisplayModeDescription.ShadedId,
                new ViewportMaterial(ColorTranslator.FromHtml("#477d79")) {
                    Shine = Material.MaxShine * 0.44d, ShineIntensity = Some(62), Reflectivity = 0.16d,
                }, ColorTranslator.FromHtml("#c9d6d7"), Some(ColorTranslator.FromHtml("#7f9ca2")),
                ViewportAppearance.Lighting(DisplayPipelineAttributes.LightingSchema.CustomLighting,
                    ambient: Some(ColorTranslator.FromHtml("#566567")), perPixel: Some(value: true)))
                .Styled(DisplayModes.CustomLighting(ceramicLights)),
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
                ViewportAppearance.Lighting(scheme: DisplayPipelineAttributes.LightingSchema.DefaultLighting, lightColors: Some(value: false))),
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
                DisplayModes.Attributes(static attributes => attributes.ShadeVertexColors = true),
                new ViewportEdges {
                    Mesh = new ViewportStroke(fineInk, 1),
                    MeshWires = new ViewportStroke(topologyInk, 1),
                    NakedMesh = new ViewportStroke(ColorTranslator.FromHtml("#327381"), 2),
                    NonmanifoldMesh = new ViewportStroke(defectInk, 3),
                }.Appearance),
            Mode("Surface Flow", DisplayModeDescription.ShadedId, ViewportAppearance.Background(coolPaper),
                ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#dde5e4")),
                ViewportAppearance.Edges(marine, meshEdges: false),
                ViewportAppearance.Isocurves(ColorTranslator.FromHtml("#59769a"), ColorTranslator.FromHtml("#b66c47")),
                DisplayModes.Attributes(static attributes => attributes.ShowTangentSeams = true)),
            Mode("SubD Topology", DisplayModeDescription.ShadedId, ViewportAppearance.Background(coolPaper),
                ViewportAppearance.SurfaceColor(ColorTranslator.FromHtml("#d5e0e2")),
                new ViewportEdges {
                    SmoothSubD = new ViewportStroke(topologyInk, 1),
                    CreaseSubD = new ViewportStroke(marine, 2),
                    BoundarySubD = new ViewportStroke(ink, 2),
                    NonmanifoldSubD = new ViewportStroke(defectInk, 3),
                }.Appearance),
            PaperDrawing("Assembly Ink", DisplayModeDescription.MonochromeId, paper, Some(paper),
                drafting.Map(static line => line with { Thickness = 1 }), authoredCurves: true),
            solar with {
                Name = "Daylight Section",
                Steps = solar.Steps + Seq(ViewportAppearance.SectionStyles(fills: false),
                    DisplayModes.Attributes(static attributes => attributes.ShadowsIgnoreUserDefinedClippingPlanes = true)),
            },
            ShadedStudy("Charcoal Relief", DisplayModeDescription.AmbientOcclusionId,
                new ViewportMaterial(ColorTranslator.FromHtml("#62676a")) { ShineIntensity = Some(0) },
                ColorTranslator.FromHtml("#1e2024"), Some(ColorTranslator.FromHtml("#40434a")),
                ViewportAppearance.Shadows(43, quality: 9, blur: 9d, color: Some(ColorTranslator.FromHtml("#171920"))),
                ViewportAppearance.ShadowGround(visible: true),
                ViewportAppearance.Section(Some((ColorTranslator.FromHtml("#e5cdb1"), 2)), Some(ColorTranslator.FromHtml("#996c53")))),
        ];
    }

    /// <summary>Builds a smooth or faceted material study with additional lighting, edge or section treatments.</summary>
    public static DisplayModeDefinition ShadedStudy(string name, Guid basis, ViewportMaterial material, Color top, Option<Color> bottom = default,
        params Seq<Step<DisplayModeDescription>> treatments)
        => Mode(name, basis, [ViewportAppearance.Background(top, bottom), material.Override, .. treatments]);

    /// <summary>Builds a technical drawing on a solid field with separately styled lines and face color.</summary>
    public static DisplayModeDefinition PaperDrawing(string name, Guid basis, Color paper, Option<Color> face, Seq<TechnicalStyle> lines,
        Option<(Color Color, int Thickness)> curves = default, bool authoredCurves = false)
        => Mode(name, basis, ViewportAppearance.Background(paper)).Styled(TechnicalDrawing(face, lines, curves, authoredCurves: authoredCurves));

    /// <summary>Composes occluding faces and independently styled Rhino technical line families.</summary>
    public static DisplayModeAppearance TechnicalDrawing(Option<Color> surfaceColor, Seq<TechnicalStyle> lines, Option<(Color Color, int Thickness)> curves = default,
        DisplayPipelineAttributes.LightingSchema lighting = DisplayPipelineAttributes.LightingSchema.None, bool authoredCurves = false) {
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
            .. curves.Match(Some: static stroke => Seq(ViewportAppearance.Curves(Some(stroke))),
                None: () => authoredCurves ? Seq(ViewportAppearance.Curves()) : []),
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
