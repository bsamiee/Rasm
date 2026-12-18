using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Styles;

// --- [PRESETS] -------------------------------------------------------------------------

public static class ViewportStyles {
    public static DisplayModeDefinition PaleGum
        => Mode("Pale Gum", DisplayModeDescription.RenderedId, Paper("#f7edef", "#ede3e6"),
            Pigment(ColorTranslator.FromHtml("#f2cbd2"), shine: 0.05d), WithoutEdges, GroundShadows, Shadows(36, quality: 8, blur: 8d),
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
            Color hidden = ColorTranslator.FromHtml("#a6b0b9");
            Color coolPaper = ColorTranslator.FromHtml("#edf2f5");
            Color blueprintPaper = ColorTranslator.FromHtml("#193248");
            Color blueprintFill = ColorTranslator.FromHtml("#203b53");
            Color blueprintProfile = ColorTranslator.FromHtml("#deeff7");
            Color blueprintEdge = ColorTranslator.FromHtml("#9dbed1");
            Color blueprintDetail = ColorTranslator.FromHtml("#759bb1");
            Seq<TechnicalStyle> inkLines = [new(TechnicalLine.Silhouettes, Some(ink), 2), new(TechnicalLine.Edges, Some(fine), 1)];
            return [
                PaleGum,
                Mode("Chalk Maquette", DisplayModeDescription.AmbientOcclusionId, Paper("#eeefeb", "#f8f7f2"), Pigment(ColorTranslator.FromHtml("#f7f3e8")),
                    WithoutEdges, GroundShadows, Shadows(48, quality: 10, blur: 11d)),
                Mode("Faceted Card", DisplayModeDescription.ShadedId, Paper(paper), Pigment(ColorTranslator.FromHtml("#e5d9c5")), WithoutEdges,
                    DisplayModes.Attributes(static attributes => attributes.FrontMaterial.FlatShaded = true)),
                Mode("Glazed Ceramic", DisplayModeDescription.ShadedId, Paper("#e9eceb", "#adbac0"),
                    Pigment(ColorTranslator.FromHtml("#dcddd3"), shine: 0.44d), WithoutEdges,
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
                Mode("Sun Shadows", DisplayModeDescription.RenderedId, Paper(paper), Pigment(ColorTranslator.FromHtml("#f0e8d9")), WithoutEdges, GroundShadows,
                    Shadows(68, quality: 2, blur: 1d), DisplayModes.Attributes(static attributes => {
                        attributes.LightingScheme = DisplayPipelineAttributes.LightingSchema.SceneLighting;
                        attributes.ShadowColor = ColorTranslator.FromHtml("#56687b");
                    })),
                Mode("Silhouette", DisplayModeDescription.ShadedId, Paper(paper), Pigment(ink), WithoutEdges,
                    DrawingSurfaces(DisplayPipelineAttributes.LightingSchema.None), DrawingObjects(None)),
                Mode("Ink Elevation", DisplayModeDescription.PenId, Paper(paper))
                    .Styled(TechnicalDrawing(paper, inkLines, Some((fine, 1)))),
                Mode("Construction Axon", DisplayModeDescription.TechId, Paper(coolPaper))
                    .Styled(TechnicalDrawing(coolPaper, inkLines.Add(new(TechnicalLine.Hidden, Some(hidden), 1)), Some((fine, 1)))),
                Mode("Blueprint", DisplayModeDescription.TechId, Paper(blueprintPaper))
                    .Styled(TechnicalDrawing(blueprintFill, [
                        new(TechnicalLine.Silhouettes, Some(blueprintProfile), 2),
                        new(TechnicalLine.Edges, Some(blueprintEdge), 1),
                        new(TechnicalLine.Creases, Some(blueprintDetail), 1),
                    ], Some((blueprintDetail, 1)))),
                Mode("Contour Drawing", DisplayModeDescription.PenId, Paper(paper))
                    .Styled(TechnicalDrawing(paper, [new(TechnicalLine.Silhouettes, Some(ink), 2)])),
                Mode("Shaded Ink", DisplayModeDescription.MonochromeId, Paper("#f4efe8", "#dcdedb"))
                    .Styled(TechnicalDrawing(ColorTranslator.FromHtml("#e9e5dc"), inkLines.Add(new(TechnicalLine.Intersections, Some(fine), 1)),
                        Some((fine, 1)), DisplayPipelineAttributes.LightingSchema.DefaultLighting)
                        + new DisplayModeAppearance([Shadows(32, quality: 7, blur: 6d)], default)),
                Mode("Etched Plate", DisplayModeDescription.MonochromeId, Paper(paper))
                    .Styled(TechnicalDrawing(ColorTranslator.FromHtml("#eae4d7"), inkLines, Some((fine, 1)),
                        DisplayPipelineAttributes.LightingSchema.DefaultLighting)
                        + new DisplayModeAppearance([GroundShadows, Shadows(42, quality: 4, blur: 2d)], default)
                        + new ParallelLineShading(WidthInPixels: 1, SeparationInLines: 5, RotationInDegrees: 23).Appearance),
                Mode("Drawing Underlay", DisplayModeDescription.GhostedId, Paper("#f9f8f4", "#e4e9ec"), Pigment(ColorTranslator.FromHtml("#dfe4e5")), WithoutEdges,
                    DisplayModes.Attributes(static attributes => {
                        attributes.FrontMaterial.Transparency = 0.6d;
                        attributes.BackMaterial.Transparency = 0.6d;
                        attributes.ShowCurves = true;
                        attributes.UseSingleCurveColor = false;
                        attributes.SetCurveThicknessUsage(DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth);
                    })),
                Mode("Section Poché", DisplayModeDescription.ShadedId, Paper(paper), Pigment(ColorTranslator.FromHtml("#eeeae3")), Edges(fine),
                    Section(caps: true, documentStyles: false), DisplayModes.Attributes(attributes => {
                        attributes.ClippingPlaneFillColorUsage = DisplayPipelineAttributes.ClippingPlaneFillColorUse.SolidColor;
                        attributes.ClippingFillColor = ink;
                        attributes.ClippingEdgeColorUsage = DisplayPipelineAttributes.ClippingEdgeColorUse.SolidColor;
                        attributes.ClippingEdgeColor = ink;
                        attributes.ClippingEdgeThickness = 2;
                    })),
                Mode("Section Materials", DisplayModeDescription.RenderedId, Paper(paper), WithoutEdges,
                    Section(caps: true, documentStyles: true)),
                Mode("Open Cutaway", DisplayModeDescription.ShadedId, Paper("#edf0ed", "#cfd9d9"), Pigment(ColorTranslator.FromHtml("#e6e5dd")), Edges(fine),
                    Section(caps: false, documentStyles: false)),
                Mode("Backface Review", DisplayModeDescription.ShadedId, Paper(coolPaper), Pigment(ColorTranslator.FromHtml("#cddadd")), Edges(fine),
                    DisplayModes.Attributes(static attributes => {
                        attributes.BackfaceDisplayStyle = DisplayPipelineAttributes.BackfaceStyle.SingleColorAllBackfaces;
                        attributes.BackMaterialDiffuseColor = ColorTranslator.FromHtml("#ae5552");
                    })),
                Mode("Ghosted Assembly", DisplayModeDescription.GhostedId, Paper(coolPaper), Edges(fine),
                    DisplayModes.Attributes(static attributes => {
                        attributes.FrontMaterial.Transparency = 0.67d;
                        attributes.BackMaterial.Transparency = 0.67d;
                    })),
                Mode("Dithered Massing", DisplayModeDescription.ShadedId, Paper(paper), Pigment(ColorTranslator.FromHtml("#7c9b9e")), Edges(ink),
                    DisplayModes.Attributes(static attributes => attributes.SetDitherTransparencyEffect(0.34f))),
                Mode("Glazing Study", DisplayModeDescription.RenderedId, Paper("#ecf0ed", "#b7c8cc"),
                    Pigment(ColorTranslator.FromHtml("#c0d7d8"), shine: 0.57d), WithoutEdges,
                    DisplayModes.Attributes(static attributes => {
                        attributes.UseCustomObjectColor = false;
                        attributes.UseAssignedObjectMaterial = false;
                        attributes.UseCustomObjectMaterial = true;
                        MaterialEffects(attributes.FrontMaterial, transparency: 0.83d, refraction: 1.44d, reflectivity: 0.13d);
                        attributes.ShadowTransparencyTolerance = 0;
                    })),
                Mode("Structure Through Cladding", DisplayModeDescription.XRayId, Paper(coolPaper), Pigment(ColorTranslator.FromHtml("#e0e7ea")), Edges(fine),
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

    /// <summary>Composes opaque faces and technical strokes for a Rhino technical display mode.</summary>
    public static DisplayModeAppearance TechnicalDrawing(Color surfaceColor, Seq<TechnicalStyle> lines, Option<(Color Color, int Thickness)> curves = default,
        DisplayPipelineAttributes.LightingSchema lighting = DisplayPipelineAttributes.LightingSchema.None) {
        (Seq<Step<DisplayModeDescription>> strokes, HashMap<ModeKey, ModeValue> keys) = TechnicalStyle.Edits(lines);
        return new([WithoutEdges, Pigment(surfaceColor), DrawingSurfaces(lighting), DrawingObjects(curves), .. strokes], keys);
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
                    attributes.ShowIsoCurves = false;
                    attributes.ShowTangentSeams = false;
                    attributes.ShowTangentEdges = false;
                }),
                .. steps,
            ],
        };

    private static Step<DisplayModeDescription> Paper(Color color)
        => DisplayModes.Attributes(attributes => attributes.SetFill(color));

    private static Step<DisplayModeDescription> Paper(string top, string bottom)
        => DisplayModes.Attributes(attributes => attributes.SetFill(ColorTranslator.FromHtml(top), ColorTranslator.FromHtml(bottom)));

    private static Step<DisplayModeDescription> Pigment(Color color, double shine = 0d)
        => DisplayModes.Attributes(attributes => {
            attributes.UseAssignedObjectMaterial = false;
            attributes.UseCustomObjectMaterial = false;
            attributes.UseCustomObjectColor = true;
            attributes.ObjectColor = color;
            attributes.FrontMaterial.Diffuse = color;
            attributes.FrontMaterial.Shine = Rhino.DocObjects.Material.MaxShine * shine;
            attributes.FrontMaterial.Transparency = 0d;
            attributes.FrontMaterial.Reflectivity = 0d;
        });

    private static Step<DisplayModeDescription> DrawingSurfaces(DisplayPipelineAttributes.LightingSchema lighting)
        => DisplayModes.Attributes(attributes => {
            // Opaque faces give Rhino depth for occlusion even when their color matches the paper.
            attributes.ShadingEnabled = true;
            attributes.ShadeVertexColors = false;
            attributes.DisableTransparency = true;
            attributes.XrayAllObjects = false;
            attributes.BackfaceDisplayStyle = DisplayPipelineAttributes.BackfaceStyle.UseFrontFaceSettings;
            attributes.LightingScheme = lighting;
            attributes.GroundPlaneUsage = DisplayPipelineAttributes.GroundPlaneUsages.Custom;
            attributes.CustomGroundPlaneOn = false;
            attributes.ShadowsOn = false;
            attributes.CastShadows = false;
        });

    private static Step<DisplayModeDescription> DrawingObjects(Option<(Color Color, int Thickness)> curves)
        => DisplayModes.Attributes(attributes => {
            attributes.ShowCurves = curves.IsSome;
            curves.Iter(stroke => {
                attributes.UseSingleCurveColor = true;
                attributes.CurveColor = stroke.Color;
                attributes.SetCurveThicknessUsage(DisplayPipelineAttributes.CurveThicknessUse.Pixels);
                attributes.CurveThickness = stroke.Thickness;
            });
            attributes.ShowLights = false;
            attributes.ShowClippingPlanes = false;
            attributes.ShowPoints = false;
            attributes.ShowPointClouds = false;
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
            attributes.ShowIsoCurves = false;
            attributes.ShowSurfaceEdges = false;
            attributes.ShowSurfaceEdge = false;
            attributes.ShowSurfaceNakedEdge = false;
            attributes.ShowTangentEdges = false;
            attributes.ShowTangentSeams = false;
            attributes.ShowMeshEdges = false;
            attributes.ShowMeshNakedEdges = false;
            attributes.ShowMeshNonmanifoldEdges = false;
            attributes.MeshSpecificAttributes.ShowMeshWires = false;
            attributes.MeshSpecificAttributes.ShowMeshVertices = false;
            attributes.ShowSubDEdges = false;
            attributes.ShowSubDCreases = false;
            attributes.ShowSubDBoundary = false;
            attributes.ShowSubDNonmanifoldEdges = false;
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
