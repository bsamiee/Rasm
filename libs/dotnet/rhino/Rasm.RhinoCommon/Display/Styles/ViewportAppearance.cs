using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Styles;

public sealed record ViewportMaterial(Color Diffuse) {
    public double Shine { get; init; }
    public Option<int> ShineIntensity { get; init; }
    public double Reflectivity { get; init; }
    public double Transparency { get; init; }
    public double IndexOfRefraction { get; init; } = 1d;
    public bool FlatShaded { get; init; }

    public Step<DisplayModeDescription> Override => Step.Write<DisplayModeDescription>(mode =>
        IO.lift(() => Fault.Unless(Diffuse is { IsEmpty: false, A: byte.MaxValue } && Shine >= 0d && Shine <= Material.MaxShine
            && ShineIntensity.ForAll(static intensity => intensity is >= 0 and <= 100)
            && Transparency is >= 0d and <= 1d && Reflectivity is >= 0d and <= 1d && IndexOfRefraction is > 0d and < double.PositiveInfinity,
            RhinoReason.OutOfRange, this)).Bind(_ => IO.lift(() => {
                DisplayPipelineAttributes attributes = mode.DisplayAttributes;
                attributes.ShadingEnabled = true;
                attributes.UseAssignedObjectMaterial = false;
                attributes.UseCustomObjectColor = false;
                attributes.UseCustomObjectMaterial = true;
                attributes.DisableTransparency = Transparency is 0d;
                attributes.ShadeVertexColors = false;
                attributes.BackfaceDisplayStyle = DisplayPipelineAttributes.BackfaceStyle.UseFrontFaceSettings;

                DisplayAttributeMaterial material = attributes.FrontMaterial;
                material.OverrideObjectColor = false;
                material.OverrideObjectTransparency = false;
                material.OverrideObjectReflectivity = false;
                material.Diffuse = Diffuse;
                material.Emission = Color.Black;
                material.Shine = Shine;
                ShineIntensity.Iter(intensity => material.ShineIntensity = intensity);
                material.Transparency = Transparency;
                material.IndexOfRefraction = IndexOfRefraction;
                material.Reflectivity = Reflectivity;
                material.FlatShaded = FlatShaded;
            })));
}

public sealed record ViewportStroke(Color Color, int Pixels) {
    internal bool IsValid => Color is { IsEmpty: false, A: byte.MaxValue } && Pixels > 0;
}

/// <summary>Fixed strokes for independent geometry edge families. An omitted family is hidden.</summary>
public sealed record ViewportEdges {
    public Option<ViewportStroke> Surface { get; init; }
    public Option<ViewportStroke> NakedSurface { get; init; }
    public Option<ViewportStroke> Mesh { get; init; }
    public Option<ViewportStroke> NakedMesh { get; init; }
    public Option<ViewportStroke> NonmanifoldMesh { get; init; }
    public Option<ViewportStroke> MeshWires { get; init; }
    public Option<ViewportStroke> SmoothSubD { get; init; }
    public Option<ViewportStroke> CreaseSubD { get; init; }
    public Option<ViewportStroke> BoundarySubD { get; init; }
    public Option<ViewportStroke> NonmanifoldSubD { get; init; }

    public Step<DisplayModeDescription> Appearance
        => Step.Write<DisplayModeDescription>(mode => IO.lift(() => Fault.Unless(
            Seq(Surface, NakedSurface, Mesh, NakedMesh, NonmanifoldMesh, MeshWires, SmoothSubD, CreaseSubD, BoundarySubD, NonmanifoldSubD)
                .Somes().ForAll(static stroke => stroke.IsValid), RhinoReason.OutOfRange, this)).Bind(_ => IO.lift(() => Apply(mode.DisplayAttributes))));

    internal void Apply(DisplayPipelineAttributes attributes) {
        attributes.ShowSurfaceEdges = Surface.IsSome || NakedSurface.IsSome;
        attributes.ShowSurfaceEdge = Surface.IsSome;
        attributes.ShowSurfaceNakedEdge = NakedSurface.IsSome;
        Surface.Iter(stroke => {
            attributes.SurfaceEdgeColorUsage = DisplayPipelineAttributes.SurfaceEdgeColorUse.SingleColorForAll;
            attributes.SurfaceEdgeColor = stroke.Color;
            attributes.SurfaceEdgeColorReductionPercent = 0;
            attributes.SetSurfaceEdgeThicknessUsage(DisplayPipelineAttributes.SurfaceThicknessUse.Pixels);
            attributes.SurfaceEdgeThickness = stroke.Pixels;
        });
        NakedSurface.Iter(stroke => {
            attributes.SurfaceNakedEdgeColorUsage = DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.SingleColorForAll;
            attributes.SurfaceNakedEdgeColor = stroke.Color;
            attributes.SurfaceNakedEdgeColorReductionPercent = 0;
            attributes.SetSurfaceNakedEdgeThicknessUsage(DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.Pixels);
            attributes.SurfaceNakedEdgeThickness = stroke.Pixels;
        });

        DisplayPipelineAttributes.MeshDisplayAttributes mesh = attributes.MeshSpecificAttributes;
        attributes.ShowMeshEdges = Mesh.IsSome;
        attributes.ShowMeshNakedEdges = NakedMesh.IsSome;
        attributes.ShowMeshNonmanifoldEdges = NonmanifoldMesh.IsSome;
        mesh.ShowMeshWires = MeshWires.IsSome;
        Mesh.Iter(stroke => (attributes.MeshEdgeColor, attributes.MeshEdgeThickness, attributes.MeshEdgeColorReduction) = (stroke.Color, stroke.Pixels, 0));
        NakedMesh.Iter(stroke => (attributes.MeshNakedEdgeColor, attributes.MeshNakedEdgeThickness, attributes.MeshNakedEdgeColorReduction) = (stroke.Color, stroke.Pixels, 0));
        NonmanifoldMesh.Iter(stroke =>
            (attributes.MeshNonmanifoldEdgeColor, attributes.MeshNonmanifoldEdgeThickness, attributes.MeshNonmanifoldEdgeColorReduction) = (stroke.Color, stroke.Pixels, 0));
        MeshWires.Iter(stroke => (mesh.AllMeshWiresColor, mesh.MeshWireThickness) = (stroke.Color, stroke.Pixels));

        attributes.ShowSubDEdges = SmoothSubD.IsSome;
        attributes.ShowSubDCreases = CreaseSubD.IsSome;
        attributes.ShowSubDBoundary = BoundarySubD.IsSome;
        attributes.ShowSubDNonmanifoldEdges = NonmanifoldSubD.IsSome;
        SmoothSubD.Iter(stroke => {
            attributes.SubDSmoothInteriorEdgeColorUsage = DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll;
            attributes.SubDSmoothInteriorThicknessUsage = DisplayPipelineAttributes.SubDThicknessUse.Pixels;
            (attributes.SubDSmoothInteriorEdgeColor, attributes.SubDSmoothInteriorEdgeThickness) = (stroke.Color, stroke.Pixels);
        });
        CreaseSubD.Iter(stroke => {
            attributes.SubDCreaseInteriorEdgeColorUsage = DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll;
            attributes.SubDCreaseInteriorThicknessUsage = DisplayPipelineAttributes.SubDThicknessUse.Pixels;
            (attributes.SubDCreaseInteriorEdgeColor, attributes.SubDCreaseInteriorEdgeThickness) = (stroke.Color, stroke.Pixels);
        });
        BoundarySubD.Iter(stroke => {
            attributes.SubDBoundaryEdgeColorUsage = DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll;
            attributes.SubDBoundaryThicknessUsage = DisplayPipelineAttributes.SubDThicknessUse.Pixels;
            (attributes.SubDBoundaryEdgeColor, attributes.SubDBoundaryEdgeThickness) = (stroke.Color, stroke.Pixels);
        });
        NonmanifoldSubD.Iter(stroke => {
            attributes.SubDNonManifoldEdgeColorUsage = DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll;
            attributes.SubDNonManifoldThicknessUsage = DisplayPipelineAttributes.SubDThicknessUse.Pixels;
            (attributes.SubDNonManifoldEdgeColor, attributes.SubDNonManifoldEdgeThickness) = (stroke.Color, stroke.Pixels);
        });
    }
}

public static class ViewportAppearance {
    public static Step<DisplayModeDescription> Background(Color top, Option<Color> bottom = default)
        => DisplayModes.Attributes(attributes => bottom.Match(
            Some: color => attributes.SetFill(top, color),
            None: () => attributes.SetFill(top)));

    public static Step<DisplayModeDescription> Lighting(DisplayPipelineAttributes.LightingSchema scheme, Option<Color> ambient = default,
        Option<bool> lightColors = default, Option<bool> perPixel = default)
        => DisplayModes.Attributes(attributes => {
            attributes.LightingScheme = scheme;
            attributes.ShowLighting = scheme is not DisplayPipelineAttributes.LightingSchema.None;
            ambient.Iter(color => attributes.AmbientLightingColor = color);
            lightColors.Iter(used => attributes.UseLightColor = used);
            perPixel.Iter(enabled => attributes.PerPixelLighting = enabled);
        });

    public static Step<DisplayModeDescription> Shadows(int intensity, int quality, double blur, Option<Color> color = default,
        Option<bool> clippedGeometryCasts = default, Option<int> transparencyTolerance = default)
        => Step.Write<DisplayModeDescription>(mode => IO.lift(() => Fault.Unless(intensity is >= 0 and <= 100 && quality is >= 0 and <= 12
            && blur is >= 0d and <= 16d && transparencyTolerance.ForAll(static tolerance => tolerance is >= 0 and <= 100),
            RhinoReason.OutOfRange, (intensity, quality, blur, transparencyTolerance))).Bind(_ => IO.lift(() => {
                DisplayPipelineAttributes attributes = mode.DisplayAttributes;
                attributes.ShadowsOn = intensity > 0;
                attributes.CastShadows = intensity > 0;
                attributes.ShadowIntensity = intensity;
                attributes.ShadowSoftEdgeQuality = quality;
                attributes.ShadowEdgeBlur = blur;
                color.Iter(shadow => attributes.ShadowColor = shadow);
                clippedGeometryCasts.Iter(casts => attributes.ShadowsIgnoreUserDefinedClippingPlanes = casts);
                transparencyTolerance.Iter(tolerance => attributes.ShadowTransparencyTolerance = tolerance);
            })));

    /// <summary>Sets a shadow-only ground at the scene minimum or an explicit elevation in document units.</summary>
    public static Step<DisplayModeDescription> ShadowGround(bool visible, Option<double> altitude = default)
        => DisplayModes.Attributes(attributes => {
            attributes.GroundPlaneUsage = DisplayPipelineAttributes.GroundPlaneUsages.Custom;
            attributes.CustomGroundPlaneOn = visible;
            attributes.CustomGroundPlaneShadowOnly = true;
            attributes.CustomGroundPlaneAutomaticAltitude = altitude.IsNone;
            altitude.Iter(elevation => attributes.CustomGroundPlaneAltitude = elevation);
        });

    public static Step<DisplayModeDescription> SurfaceColor(Color color)
        => DisplayModes.Attributes(attributes => {
            attributes.ShadingEnabled = true;
            attributes.UseAssignedObjectMaterial = false;
            attributes.UseCustomObjectMaterial = false;
            attributes.UseCustomObjectColor = true;
            attributes.ObjectColor = color;
            attributes.ShadeVertexColors = false;
            attributes.DisableTransparency = true;
            attributes.BackfaceDisplayStyle = DisplayPipelineAttributes.BackfaceStyle.UseFrontFaceSettings;
        });

    public static Step<DisplayModeDescription> ObjectColors(bool transparent = false)
        => DisplayModes.Attributes(attributes => {
            attributes.ShadingEnabled = true;
            attributes.UseAssignedObjectMaterial = false;
            attributes.UseCustomObjectMaterial = false;
            attributes.UseCustomObjectColor = false;
            attributes.ShadeVertexColors = false;
            attributes.DisableTransparency = !transparent;
            attributes.BackfaceDisplayStyle = DisplayPipelineAttributes.BackfaceStyle.UseFrontFaceSettings;
        });

    /// <summary>Shows authored curves at their document widths, or with one fixed viewport stroke.</summary>
    public static Step<DisplayModeDescription> Curves(Option<(Color Color, int Width)> stroke = default)
        => DisplayModes.Attributes(attributes => {
            attributes.ShowCurves = true;
            attributes.UseSingleCurveColor = stroke.IsSome;
            attributes.SetCurveThicknessUsage(stroke.IsSome
                ? DisplayPipelineAttributes.CurveThicknessUse.Pixels : DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth);
            stroke.Iter(line => {
                attributes.CurveColor = line.Color;
                attributes.CurveThickness = line.Width;
            });
        });

    /// <summary>Shows model boundaries across surface, mesh and SubD geometry.</summary>
    public static Step<DisplayModeDescription> Edges(Color color, int width = 1, bool meshEdges = true) {
        ViewportStroke stroke = new(color, width);
        return new ViewportEdges {
            Surface = stroke,
            NakedSurface = stroke,
            Mesh = meshEdges ? Some(stroke) : None,
            CreaseSubD = stroke,
            BoundarySubD = stroke,
        }.Appearance;
    }

    /// <summary>Draws the document's isocurves with independently colored surface directions.</summary>
    public static Step<DisplayModeDescription> Isocurves(Color u, Color v, int width = 1, bool includePlanar = false)
        => DisplayModes.Attributes(attributes => {
            attributes.ShowIsoCurves = true;
            attributes.SurfaceIsoShowForFlatFaces = includePlanar;
            attributes.SetSurfaceIsoColorUsage(DisplayPipelineAttributes.SurfaceIsoColorUse.SpecifiedUV);
            attributes.SurfaceIsoUColor = u;
            attributes.SurfaceIsoVColor = v;
            attributes.SetSurfaceIsoThicknessUsage(DisplayPipelineAttributes.SurfaceIsoThicknessUse.PixelsUV);
            attributes.SurfaceIsoUThickness = width;
            attributes.SurfaceIsoVThickness = width;
        });

    /// <summary>Uses viewport colors for clipping edges and fills. Each can be shown independently.</summary>
    public static Step<DisplayModeDescription> Section(Option<(Color Color, int Pixels)> edge = default, Option<Color> fill = default)
        => Step.Write<DisplayModeDescription>(mode => IO.lift(() => Fault.Unless(edge.ForAll(static stroke => stroke.Pixels is > 0 and <= byte.MaxValue),
            RhinoReason.OutOfRange, edge)).Bind(_ => IO.lift(() => {
                DisplayPipelineAttributes attributes = mode.DisplayAttributes;
                attributes.UseSectionStyles = false;
                attributes.ShowClippingEdges = edge.IsSome;
                attributes.ShowClippingFills = fill.IsSome;
                edge.Iter(stroke => {
                    attributes.ClippingEdgeColorUsage = DisplayPipelineAttributes.ClippingEdgeColorUse.SolidColor;
                    attributes.ClippingEdgeColor = stroke.Color;
                    attributes.ClippingEdgeThickness = stroke.Pixels;
                });
                fill.Iter(color => {
                    attributes.ClippingPlaneFillColorUsage = DisplayPipelineAttributes.ClippingPlaneFillColorUse.SolidColor;
                    attributes.ClippingFillColor = color;
                });
            })));

    public static Step<DisplayModeDescription> SectionStyles(bool edges = true, bool fills = true)
        => DisplayModes.Attributes(attributes => {
            attributes.UseSectionStyles = true;
            attributes.ShowClippingEdges = edges;
            attributes.ShowClippingFills = fills;
        });

    internal static Step<DisplayModeDescription> WithoutEdges { get; } = DisplayModes.Attributes(static attributes => {
        new ViewportEdges().Apply(attributes);
        attributes.ShowIsoCurves = false;
        attributes.ShowTangentEdges = false;
        attributes.ShowTangentSeams = false;
        attributes.MeshSpecificAttributes.ShowMeshVertices = false;
    });
}
