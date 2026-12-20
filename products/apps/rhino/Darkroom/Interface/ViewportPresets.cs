using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Display.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.Display;
using Rhino.DocObjects;
using static Rasm.RhinoCommon.Display.Modes.DisplayModes;
using static Rasm.RhinoCommon.Display.Styles.ViewportAppearance;
using static Rasm.RhinoCommon.Display.Styles.ViewportStyles;

namespace Darkroom.Interface;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewportPresets {
    internal static Seq<DisplayModeDefinition> Styles { get; } = Definitions().Map(static style => style with { InMenu = false }).Strict();

    private static Color Rgb(int channels) => Color.FromArgb(byte.MaxValue, Color.FromArgb(channels));

    private static DisplayModeDefinition Shaded(string name, Color paper, params Seq<Step<DisplayModeDescription>> treatments)
        => Mode(name, DisplayModeDescription.ShadedId, [Background(paper), .. treatments]);

    private static Seq<TechnicalStyle> Linework(Color silhouette, Color edges, Color intersections, params Seq<TechnicalStyle> details)
        => [new(TechnicalLine.Silhouettes, Some(silhouette), 2), new(TechnicalLine.Edges, Some(edges), 1), .. details, new(TechnicalLine.Intersections, Some(intersections), 1)];

    private static Seq<DisplayModeDefinition> Definitions() {
        Color paper = Rgb(0xf8f6f0);
        Color ink = Rgb(0x24282e);
        Color fineInk = Rgb(0x666b71);
        Color coolPaper = Rgb(0xedf3f4);
        Color blueprintInk = Rgb(0xe7f4f9);
        Color blueprintDetail = Rgb(0x87b4cc);
        Color marine = Rgb(0x254d5c);
        Color solarInk = Rgb(0x435e9c);
        Color topologyInk = Rgb(0x647984);
        Color defectInk = Rgb(0xb4523e);
        Step<DisplayModeDescription> unlit = Lighting(DisplayPipelineAttributes.LightingSchema.None);
        Step<DisplayModeDescription> materials = Attributes(static attributes => attributes.UseAssignedObjectMaterial = true);
        Seq<Step<DisplayModeDescription>> shadowless = [Shadows(0, quality: 0, blur: 0d), ShadowGround(visible: false)];
        Seq<ViewportLight> ceramicLights = [
            new(new(-0.53d, -0.58d, -0.62d), Rgb(0xfff0d6), Rgb(0xfff8ed)) { Intensity = 0.78d },
            new(new(0.72d, 0.25d, -0.64d), Rgb(0x93afb3), Color.Black) { Intensity = 0.38d },
            new(new(0.43d, -0.37d, 0.82d), Rgb(0x4f8c9e), Rgb(0xb2ebff)) { Intensity = 0.57d },
        ];
        Seq<TechnicalStyle> drafting = Linework(ink, fineInk, fineInk);
        DisplayModeDefinition solar = Shaded("Sun Shadows", Rgb(0xf3f5fb), SurfaceColor(Rgb(0xfffaf0)),
            Curves(Some((solarInk, 1))),
            Shadows(75, quality: 1, blur: 1d, color: Some(solarInk)), ShadowGround(visible: true),
            Lighting(DisplayPipelineAttributes.LightingSchema.SceneLighting, ambient: Some(Rgb(0x8199cb)), lightColors: Some(value: false)));
        return [
            ShadedStudy("Pale Gum", DisplayModeDescription.AmbientOcclusionId,
                new ViewportMaterial(Rgb(0xffbfbf)) {
                    Shine = Material.MaxShine * 0.05d, ShineIntensity = Some(5), Transparency = 0.28d,
                },
                Rgb(0xfff8f7), Some(Rgb(0xded0d5)),
                Edges(Rgb(0x987580), meshEdges: false),
                Shadows(33, quality: 8, blur: 7d, color: Some(Rgb(0x94717a))), ShadowGround(visible: true),
                Lighting(DisplayPipelineAttributes.LightingSchema.AmbientOcclusion, Some(Rgb(0x9a8990)))),
            ShadedStudy("Chalk Maquette", DisplayModeDescription.AmbientOcclusionId,
                new ViewportMaterial(Rgb(0xfbf3df)) { ShineIntensity = Some(0) },
                Rgb(0xd9d7ce), Some(paper),
                Shadows(47, quality: 10, blur: 10d, color: Some(Rgb(0x555758))), ShadowGround(visible: true)),
            Shaded("Layer Diagram", paper, Curves(), Edges(ink), ObjectColors(), unlit),
            PaperDrawing("Blueprint", DisplayModeDescription.TechId, Rgb(0x142e45), Some(Rgb(0x1d3a53)),
                Linework(blueprintInk, Rgb(0xb3d3e3), blueprintDetail, new TechnicalStyle(TechnicalLine.Creases, Some(blueprintDetail), 1)), Some((blueprintDetail, 1)))
                .Styled(new([Section(Some((blueprintInk, 2)), Some(Rgb(0x375771)))], [])),
            Shaded("Section Poché", paper, SurfaceColor(Rgb(0xeee8dc)),
                Edges(fineInk, meshEdges: false),
                Section(fill: Some(ink)),
                Shadows(18, quality: 6, blur: 5d)),
            solar,
            PaperDrawing("Construction Axon", DisplayModeDescription.TechId, coolPaper, Some(coolPaper),
                drafting.Add(new(TechnicalLine.Hidden, Some(Rgb(0xa5bac4)), 1)), Some((marine, 1))),
            Mode("Ink Elevation", DisplayModeDescription.PenId, Background(paper),
                Section(Some((ink, 2))))
                .Styled(TechnicalDrawing(paper, drafting, Some((fineInk, 1)))),
            Mode("Etched Plate", DisplayModeDescription.MonochromeId, [Background(paper), .. shadowless])
                .Styled(TechnicalDrawing(Rgb(0xefe4d0), drafting, Some((fineInk, 1)),
                    DisplayPipelineAttributes.LightingSchema.DefaultLighting)
                    + new ParallelLineShading(WidthInPixels: 1, SeparationInLines: 5, RotationInDegrees: 23).Appearance),
            PaperDrawing("Contour Drawing", DisplayModeDescription.PenId, paper, Some(paper), [new(TechnicalLine.Silhouettes, Some(ink), 3)]),
            Mode("Shaded Ink", DisplayModeDescription.MonochromeId,
                Background(Rgb(0xe7e9e6), Some(Rgb(0xc2c8c7))),
                Shadows(50, quality: 4, blur: 3d, color: Some(ink)), ShadowGround(visible: true))
                .Styled(TechnicalDrawing(Rgb(0xd2d7ce), [
                    new(TechnicalLine.Silhouettes, Some(ink), 3),
                    new(TechnicalLine.Creases, Some(ink), 2),
                ], lighting: DisplayPipelineAttributes.LightingSchema.DefaultLighting)),
            Shaded("Silhouette", paper, SurfaceColor(ink), Section(fill: Some(ink)), unlit),
            Mode("Drawing Underlay", DisplayModeDescription.GhostedId,
                Background(Rgb(0xf7faf9)),
                new ViewportMaterial(Rgb(0xaebfc2)) { Transparency = 0.78d }.Override,
                Curves(), unlit),
            Mode("Structure Through Cladding", DisplayModeDescription.XRayId, Background(coolPaper),
                new ViewportMaterial(Rgb(0xc0d4d8)) { Transparency = 0.64d }.Override,
                Edges(marine), Curves(Some((marine, 2))),
                Attributes(static attributes => attributes.XrayAllObjects = true)),
            Mode("Ghosted Assembly", DisplayModeDescription.GhostedId,
                Background(Rgb(0xe4eaed), Some(Rgb(0xb4c3ce))),
                Edges(fineInk, meshEdges: false), ObjectColors(transparent: true),
                Attributes(static attributes => attributes.FrontMaterial.Transparency = attributes.BackMaterial.Transparency = 0.52d)),
            Shaded("Dithered Massing", paper, SurfaceColor(Rgb(0x496c66)), Edges(marine, meshEdges: false),
                Attributes(static attributes => {
                    attributes.DisableTransparency = false;
                    attributes.SetDitherTransparencyEffect(0.57f);
                })),
            Shaded("Faceted Card", Rgb(0xe3eaf0),
                new ViewportMaterial(Rgb(0xe9c79e)) { FlatShaded = true }.Override),
            ShadedStudy("Glazed Ceramic", DisplayModeDescription.ShadedId,
                new ViewportMaterial(Rgb(0x477d79)) {
                    Shine = Material.MaxShine * 0.44d, ShineIntensity = Some(62), Reflectivity = 0.16d,
                }, Rgb(0xc9d6d7), Some(Rgb(0x7f9ca2)),
                Lighting(DisplayPipelineAttributes.LightingSchema.CustomLighting,
                    ambient: Some(Rgb(0x566567)), perPixel: Some(value: true)))
                .Styled(CustomLighting(ceramicLights)),
            Mode("Glazing Study", DisplayModeDescription.ShadedId,
                Background(Rgb(0xeef2f2), Some(Rgb(0xaac3ce))),
                new ViewportMaterial(Rgb(0xb3d3dc)) {
                    Shine = Material.MaxShine * 0.57d, ShineIntensity = Some(55), Transparency = 0.83d, IndexOfRefraction = 1.44d, Reflectivity = 0.13d,
                }.Override,
                Edges(Rgb(0x638f9d), meshEdges: false),
                Attributes(static attributes => attributes.ShadowTransparencyTolerance = 0)),
            Mode("Project Materials", DisplayModeDescription.RenderedId, materials),
            Mode("Material Proof", DisplayModeDescription.RenderedId,
                [Background(Rgb(0xd7d9d9)), .. shadowless, materials,
                Lighting(scheme: DisplayPipelineAttributes.LightingSchema.DefaultLighting, lightColors: Some(value: false))]),
            Shaded("Section Materials", Rgb(0xf9f5ed), SurfaceColor(Rgb(0xe2d8c7)),
                Edges(Rgb(0x938471), meshEdges: false),
                SectionStyles()),
            Mode("Open Cutaway", DisplayModeDescription.ShadedId,
                Background(Rgb(0xeaf0ee), Some(Rgb(0xc7d5d2))),
                SurfaceColor(Rgb(0xeeeee3)),
                Edges(Rgb(0x797e71), meshEdges: false),
                Section(Some((marine, 2))),
                Shadows(27, quality: 7, blur: 6d), ShadowGround(visible: true)),
            Shaded("Backface Review", coolPaper, SurfaceColor(Rgb(0xc0cdd0)), Edges(fineInk),
                Attributes(static attributes => {
                    attributes.BackfaceDisplayStyle = DisplayPipelineAttributes.BackfaceStyle.SingleColorAllBackfaces;
                    attributes.BackMaterialDiffuseColor = Rgb(0xbe4f47);
                })),
            Shaded("Mesh Survey", coolPaper,
                Attributes(static attributes => attributes.ShadeVertexColors = true),
                new ViewportEdges {
                    Mesh = new ViewportStroke(fineInk, 1),
                    MeshWires = new ViewportStroke(topologyInk, 1),
                    NakedMesh = new ViewportStroke(Rgb(0x327381), 2),
                    NonmanifoldMesh = new ViewportStroke(defectInk, 3),
                }.Appearance),
            Shaded("Surface Flow", coolPaper, SurfaceColor(Rgb(0xdde5e4)),
                Edges(marine, meshEdges: false),
                Isocurves(Rgb(0x59769a), Rgb(0xb66c47)),
                Attributes(static attributes => attributes.ShowTangentSeams = true)),
            Shaded("SubD Topology", coolPaper, SurfaceColor(Rgb(0xd5e0e2)),
                new ViewportEdges {
                    SmoothSubD = new ViewportStroke(topologyInk, 1),
                    CreaseSubD = new ViewportStroke(marine, 2),
                    BoundarySubD = new ViewportStroke(ink, 2),
                    NonmanifoldSubD = new ViewportStroke(defectInk, 3),
                }.Appearance),
            PaperDrawing("Assembly Ink", DisplayModeDescription.MonochromeId, paper, Some(paper),
                drafting.Map(static line => line with { Thickness = 1 }), authoredCurves: true),
            (solar with { Name = "Daylight Section" }).Styled(new([SectionStyles(fills: false),
                Attributes(static attributes => attributes.ShadowsIgnoreUserDefinedClippingPlanes = true)], [])),
            ShadedStudy("Charcoal Relief", DisplayModeDescription.AmbientOcclusionId,
                new ViewportMaterial(Rgb(0x62676a)) { ShineIntensity = Some(0) },
                Rgb(0x1e2024), Some(Rgb(0x40434a)),
                Shadows(43, quality: 9, blur: 9d, color: Some(Rgb(0x171920))), ShadowGround(visible: true),
                Section(Some((Rgb(0xe5cdb1), 2)), Some(Rgb(0x996c53)))),
        ];
    }
}
