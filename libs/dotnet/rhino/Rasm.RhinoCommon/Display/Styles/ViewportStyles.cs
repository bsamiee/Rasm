using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Styles;

// --- [PRESETS] -------------------------------------------------------------------------

public static class ViewportStyles {
    public static DisplayModeDefinition PaleGum
        => Mode("Pale Gum", DisplayModeDescription.RenderedId, Paper("#f7edef", "#ede3e6"),
            Pigment("#f2cbd2", shine: 0.05d), WithoutEdges, GroundShadows, Shadows(36, quality: 8, blur: 8d),
            DisplayModes.Attributes(static attributes => {
                attributes.UseCustomObjectColor = false;
                attributes.UseCustomObjectMaterial = true;
                attributes.LightingScheme = DisplayPipelineAttributes.LightingSchema.AmbientOcclusion;
                attributes.AmbientLightingColor = Color.DimGray;
                attributes.BackfaceDisplayStyle = DisplayPipelineAttributes.BackfaceStyle.UseFrontFaceSettings;
                MaterialEffects(attributes.FrontMaterial, transparency: 0.35d, refraction: 1d, reflectivity: 0.05d);
                attributes.ShadowColor = ColorTranslator.FromHtml("#866d77");
                SurfaceEdges(attributes, ColorTranslator.FromHtml("#8e727b"));
            }));

    public static Seq<DisplayModeDefinition> Architectural {
        get {
            Color paper = ColorTranslator.FromHtml("#f7f5ef");
            Color ink = ColorTranslator.FromHtml("#282d34");
            Color fine = ColorTranslator.FromHtml("#777d83");
            Color hidden = ColorTranslator.FromHtml("#b1b7bd");
            Color coolPaper = ColorTranslator.FromHtml("#edf2f5");
            Color lineBlue = ColorTranslator.FromHtml("#c7dce6");
            DisplayModeDefinition etched = Drawing("Etched Plate", DisplayModeDescription.MonochromeId, Paper(paper),
                [new(TechnicalLine.Silhouettes, Some(ink), 2), new(TechnicalLine.Edges, Some(fine), 1)]);
            return [
                PaleGum,
                Mode("Chalk Maquette", DisplayModeDescription.AmbientOcclusionId, Paper("#eeefeb", "#f8f7f2"), Pigment("#f7f3e8"),
                    WithoutEdges, GroundShadows, Shadows(48, quality: 10, blur: 11d)),
                Mode("Faceted Card", DisplayModeDescription.ShadedId, Paper(paper), Pigment("#e5d9c5"), WithoutEdges,
                    DisplayModes.Attributes(static attributes => attributes.FrontMaterial.FlatShaded = true)),
                Mode("Glazed Ceramic", DisplayModeDescription.ShadedId, Paper("#e9eceb", "#adbac0"), Pigment("#dcddd3", shine: 0.44d), WithoutEdges,
                    DisplayModes.Attributes(static attributes => attributes.FrontMaterial.ShineIntensity = 68)),
                Mode("Layer Diagram", DisplayModeDescription.ShadedId, Paper(paper), Edges(ink),
                    DisplayModes.Attributes(static attributes => attributes.LightingScheme = DisplayPipelineAttributes.LightingSchema.None)),
                Mode("Project Materials", DisplayModeDescription.RenderedId, Paper("#e8e9e5", "#c0c8cd"), WithoutEdges,
                    DisplayModes.Attributes(static attributes => attributes.UseAssignedObjectMaterial = true)),
                Mode("Material Proof", DisplayModeDescription.RenderedId, Paper(coolPaper), Edges(fine), Shadows(0, quality: 0, blur: 0d),
                    DisplayModes.Attributes(static attributes => {
                        attributes.UseAssignedObjectMaterial = true;
                        attributes.LightingScheme = DisplayPipelineAttributes.LightingSchema.DefaultLighting;
                    })),
                Mode("Sun Shadows", DisplayModeDescription.RenderedId, Paper(paper), Pigment("#f0e8d9"), WithoutEdges, GroundShadows,
                    Shadows(68, quality: 2, blur: 1d), DisplayModes.Attributes(static attributes => {
                        attributes.LightingScheme = DisplayPipelineAttributes.LightingSchema.SceneLighting;
                        attributes.ShadowColor = ColorTranslator.FromHtml("#56687b");
                    })),
                Mode("Silhouette", DisplayModeDescription.ShadedId, Paper(paper), Pigment("#242b30"), WithoutEdges,
                    DisplayModes.Attributes(static attributes => {
                        attributes.LightingScheme = DisplayPipelineAttributes.LightingSchema.None;
                        attributes.ShowCurves = false;
                    })),
                Drawing("Ink Elevation", DisplayModeDescription.PenId, Paper(paper),
                    [new(TechnicalLine.Silhouettes, Some(ink), 2), new(TechnicalLine.Edges, Some(fine), 1)]),
                Drawing("Construction Axon", DisplayModeDescription.TechId, Paper(coolPaper), [
                    new(TechnicalLine.Silhouettes, Some(ink), 2), new(TechnicalLine.Edges, Some(fine), 1),
                    new(TechnicalLine.Hidden, Some(hidden), 1), new(TechnicalLine.Intersections, Some(ink), 1),
                ]),
                Drawing("Blueprint", DisplayModeDescription.TechId, Paper("#23384b", "#182738"), [
                    new(TechnicalLine.Silhouettes, Some(lineBlue), 2),
                    new(TechnicalLine.Edges, Some(ColorTranslator.FromHtml("#a0bece")), 1),
                    new(TechnicalLine.Creases, Some(ColorTranslator.FromHtml("#7896ad")), 1),
                ], DisplayModes.Attributes(static attributes => attributes.ShadingEnabled = false)),
                Drawing("Contour Drawing", DisplayModeDescription.PenId, Paper(paper),
                    [new(TechnicalLine.Silhouettes, Some(ink), 2)], DisplayModes.Attributes(static attributes => attributes.ShowCurves = false)),
                Drawing("Shaded Ink", DisplayModeDescription.MonochromeId, Paper("#f4efe8", "#dcdedb"), [
                    new(TechnicalLine.Silhouettes, Some(ink), 2), new(TechnicalLine.Edges, Some(fine), 1),
                    new(TechnicalLine.Intersections, Some(fine), 1),
                ], Shadows(32, quality: 7, blur: 6d)),
                etched with { Keys = etched.Keys.AddOrUpdateRange(Seq<(ModeKey, ModeValue)>(
                    (new ModeKey("Shading", "ShadingEffect"), new ModeValue.Whole(1)),
                    (new ModeKey("Shading", "ParallelLineWidth"), new ModeValue.Whole(1)),
                    (new ModeKey("Shading", "ParallelLineSeparation"), new ModeValue.Whole(4)),
                    (new ModeKey("Shading", "ParallelLineRotation"), new ModeValue.Whole(23)),
                )) },
                Mode("Drawing Underlay", DisplayModeDescription.GhostedId, Paper("#f9f8f4", "#e4e9ec"), Pigment("#dfe4e5"), WithoutEdges,
                    DisplayModes.Attributes(static attributes => {
                        attributes.FrontMaterial.Transparency = 0.6d;
                        attributes.BackMaterial.Transparency = 0.6d;
                        attributes.ShowCurves = true;
                        attributes.UseSingleCurveColor = false;
                        attributes.SetCurveThicknessUsage(DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth);
                    })),
                Mode("Section Poché", DisplayModeDescription.ShadedId, Paper(paper), Pigment("#eeeae3"), Edges(fine),
                    Section(caps: true, documentStyles: false), DisplayModes.Attributes(attributes => {
                        attributes.ClippingPlaneFillColorUsage = DisplayPipelineAttributes.ClippingPlaneFillColorUse.SolidColor;
                        attributes.ClippingFillColor = ink;
                        attributes.ClippingEdgeColorUsage = DisplayPipelineAttributes.ClippingEdgeColorUse.SolidColor;
                        attributes.ClippingEdgeColor = ink;
                        attributes.ClippingEdgeThickness = 2;
                    })),
                Mode("Section Materials", DisplayModeDescription.RenderedId, Paper(paper), WithoutEdges,
                    Section(caps: true, documentStyles: true)),
                Mode("Open Cutaway", DisplayModeDescription.ShadedId, Paper("#edf0ed", "#cfd9d9"), Pigment("#e6e5dd"), Edges(fine),
                    Section(caps: false, documentStyles: false)),
                Mode("Backface Review", DisplayModeDescription.ShadedId, Paper(coolPaper), Pigment("#cddadd"), Edges(fine),
                    DisplayModes.Attributes(static attributes => {
                        attributes.BackfaceDisplayStyle = DisplayPipelineAttributes.BackfaceStyle.SingleColorAllBackfaces;
                        attributes.BackMaterialDiffuseColor = ColorTranslator.FromHtml("#ae5552");
                    })),
                Mode("Ghosted Assembly", DisplayModeDescription.GhostedId, Paper(coolPaper), Edges(fine),
                    DisplayModes.Attributes(static attributes => {
                        attributes.FrontMaterial.Transparency = 0.67d;
                        attributes.BackMaterial.Transparency = 0.67d;
                    })),
                Mode("Dithered Massing", DisplayModeDescription.ShadedId, Paper(paper), Pigment("#7c9b9e"), Edges(ink),
                    DisplayModes.Attributes(static attributes => attributes.SetDitherTransparencyEffect(0.34f))),
                Mode("Glazing Study", DisplayModeDescription.RenderedId, Paper("#ecf0ed", "#b7c8cc"), Pigment("#c0d7d8", shine: 0.57d), WithoutEdges,
                    DisplayModes.Attributes(static attributes => {
                        attributes.UseCustomObjectColor = false;
                        attributes.UseAssignedObjectMaterial = false;
                        attributes.UseCustomObjectMaterial = true;
                        MaterialEffects(attributes.FrontMaterial, transparency: 0.83d, refraction: 1.44d, reflectivity: 0.13d);
                        attributes.ShadowTransparencyTolerance = 0;
                    })),
                Mode("Structure Through Cladding", DisplayModeDescription.XRayId, Paper(coolPaper), Pigment("#e0e7ea"), Edges(fine),
                    DisplayModes.Attributes(attributes => {
                        attributes.XrayAllObjects = true;
                        attributes.ShowCurves = true;
                        attributes.UseSingleCurveColor = true;
                        attributes.CurveColor = ink;
                        attributes.SetCurveThicknessUsage(DisplayPipelineAttributes.CurveThicknessUse.Pixels);
                        attributes.CurveThickness = 2;
                    })),
                Mode("Mesh Survey", DisplayModeDescription.ShadedId, Paper(coolPaper),
                    DisplayModes.Attributes(attributes => {
                        attributes.ShadeVertexColors = true;
                        attributes.ShowMeshEdges = true;
                        attributes.ShowMeshNakedEdges = true;
                        attributes.ShowMeshNonmanifoldEdges = true;
                        attributes.MeshEdgeColor = fine;
                        attributes.MeshNakedEdgeColor = ColorTranslator.FromHtml("#427e8b");
                        attributes.MeshNonmanifoldEdgeColor = ColorTranslator.FromHtml("#a95347");
                    })),
            ];
        }
    }

    // --- [COMPOSITION]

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
                    attributes.ShowIsoCurves = false;
                    attributes.ShowTangentSeams = false;
                    attributes.ShowTangentEdges = false;
                }),
                .. steps,
            ],
        };

    private static DisplayModeDefinition Drawing(string name, Guid basis, Step<DisplayModeDescription> paper, Seq<TechnicalStyle> lines,
        params Seq<Step<DisplayModeDescription>> steps) {
        (Seq<Step<DisplayModeDescription>> strokes, HashMap<ModeKey, ModeValue> keys) = TechnicalStyle.Edits(lines);
        return Mode(name, basis, [paper, .. strokes, .. steps]) with { Keys = keys };
    }

    private static Step<DisplayModeDescription> Paper(Color color)
        => DisplayModes.Attributes(attributes => attributes.SetFill(color));

    private static Step<DisplayModeDescription> Paper(string top, string bottom)
        => DisplayModes.Attributes(attributes => attributes.SetFill(ColorTranslator.FromHtml(top), ColorTranslator.FromHtml(bottom)));

    private static Step<DisplayModeDescription> Pigment(string color, double shine = 0d)
        => DisplayModes.Attributes(attributes => {
            Color diffuse = ColorTranslator.FromHtml(color);
            attributes.UseAssignedObjectMaterial = false;
            attributes.UseCustomObjectMaterial = false;
            attributes.UseCustomObjectColor = true;
            attributes.ObjectColor = diffuse;
            attributes.FrontMaterial.Diffuse = diffuse;
            attributes.FrontMaterial.Shine = Rhino.DocObjects.Material.MaxShine * shine;
            attributes.FrontMaterial.Transparency = 0d;
            attributes.FrontMaterial.Reflectivity = 0d;
        });

    private static void MaterialEffects(DisplayAttributeMaterial material, double transparency, double refraction, double reflectivity) {
        material.OverrideObjectColor = false;
        material.OverrideObjectTransparency = false;
        material.OverrideObjectReflectivity = false;
        material.Transparency = transparency;
        material.IndexOfRefraction = refraction;
        material.Reflectivity = reflectivity;
    }

    private static Step<DisplayModeDescription> Shadows(int intensity, int quality, double blur)
        => DisplayModes.Attributes(attributes => {
            attributes.ShadowsOn = intensity is > 0;
            attributes.CastShadows = intensity is > 0;
            attributes.ShadowIntensity = intensity;
            attributes.ShadowSoftEdgeQuality = quality;
            attributes.ShadowEdgeBlur = blur;
        });

    private static Step<DisplayModeDescription> GroundShadows
        => DisplayModes.Attributes(static attributes => {
            attributes.GroundPlaneUsage = DisplayPipelineAttributes.GroundPlaneUsages.Custom;
            attributes.CustomGroundPlaneOn = true;
            attributes.CustomGroundPlaneShadowOnly = true;
            attributes.CustomGroundPlaneAutomaticAltitude = true;
        });

    private static Step<DisplayModeDescription> WithoutEdges
        => DisplayModes.Attributes(static attributes => {
            attributes.ShowSurfaceEdges = false;
            attributes.ShowSurfaceEdge = false;
            attributes.ShowSurfaceNakedEdge = false;
            attributes.ShowMeshEdges = false;
            attributes.ShowMeshNakedEdges = false;
            attributes.ShowMeshNonmanifoldEdges = false;
            attributes.ShowSubDEdges = false;
            attributes.ShowSubDCreases = false;
            attributes.ShowSubDBoundary = false;
        });

    private static Step<DisplayModeDescription> Edges(Color color)
        => DisplayModes.Attributes(attributes => {
            SurfaceEdges(attributes, color);
            attributes.ShowMeshEdges = true;
            attributes.MeshEdgeColor = color;
            attributes.ShowSubDCreases = true;
            attributes.SubDCreaseInteriorEdgeColorUsage = DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll;
            attributes.SubDCreaseInteriorEdgeColor = color;
        });

    private static void SurfaceEdges(DisplayPipelineAttributes attributes, Color color) {
        attributes.ShowSurfaceEdges = true;
        attributes.ShowSurfaceEdge = true;
        attributes.SurfaceEdgeColorUsage = DisplayPipelineAttributes.SurfaceEdgeColorUse.SingleColorForAll;
        attributes.SurfaceEdgeColor = color;
        attributes.SetSurfaceEdgeThicknessUsage(DisplayPipelineAttributes.SurfaceThicknessUse.Pixels);
        attributes.SurfaceEdgeThickness = 1;
    }

    private static Step<DisplayModeDescription> Section(bool caps, bool documentStyles)
        => DisplayModes.Attributes(attributes => {
            attributes.ShowClippingFills = caps;
            attributes.ShowClippingEdges = true;
            attributes.UseSectionStyles = documentStyles;
        });
}
