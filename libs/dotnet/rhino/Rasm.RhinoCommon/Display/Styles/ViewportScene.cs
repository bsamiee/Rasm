using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportBackground(Color TopLeft, Color BottomLeft, Color TopRight, Color BottomRight) {
    public Option<DisplayPipelineAttributes.FrameBufferFillMode> Source { get; init; }

    public ViewportBackground(Color color) : this(color, color, color, color) { }
    public ViewportBackground(Color top, Color bottom) : this(top, bottom, top, bottom) { }

    public static ViewportBackground Read(DisplayPipelineAttributes attributes) {
        attributes.GetFill(out Color topLeft, out Color bottomLeft, out Color topRight, out Color bottomRight);
        return attributes.FillMode switch {
            DisplayPipelineAttributes.FrameBufferFillMode.SolidColor => new ViewportBackground(topLeft) { Source = attributes.FillMode },
            DisplayPipelineAttributes.FrameBufferFillMode.Gradient2Color => new ViewportBackground(topLeft, bottomLeft) { Source = attributes.FillMode },
            _ => new ViewportBackground(topLeft, bottomLeft, topRight, bottomRight) { Source = attributes.FillMode },
        };
    }

    internal void Apply(DisplayPipelineAttributes attributes) {
        switch (TopLeft == TopRight && BottomLeft == BottomRight, TopLeft == BottomLeft) {
            case (true, true):
                attributes.SetFill(TopLeft);
                break;
            case (true, false):
                attributes.SetFill(TopLeft, BottomLeft);
                break;
            default:
                attributes.SetFill(TopLeft, BottomLeft, TopRight, BottomRight);
                break;
        }

        Source.Iter(value => attributes.FillMode = value);
    }
}

public sealed record ViewportWorkflow {
    public Option<DisplayPipelineAttributes.LinearWorkflowUsages> Source { get; init; }
    public Option<bool> Colors { get; init; }
    public Option<bool> Textures { get; init; }
    public Option<float> InputGamma { get; init; }
    public Option<bool> FrameBuffer { get; init; }
    public Option<float> OutputGamma { get; init; }

    public static ViewportWorkflow Read(DisplayPipelineAttributes attributes) => new() {
        Source = attributes.LinearWorkflowUsage,
        Colors = attributes.PreProcessColors,
        Textures = attributes.PreProcessTextures,
        InputGamma = attributes.PreProcessGamma,
        FrameBuffer = attributes.PostProcessFrameBuffer,
        OutputGamma = attributes.PostProcessGamma,
    };

    internal void Apply(DisplayPipelineAttributes attributes) {
        attributes.LinearWorkflowUsage = Source.IfNone(DisplayPipelineAttributes.LinearWorkflowUsages.Custom);
        Colors.Iter(value => attributes.PreProcessColors = value);
        Textures.Iter(value => attributes.PreProcessTextures = value);
        InputGamma.Iter(value => attributes.PreProcessGamma = value);
        FrameBuffer.Iter(value => attributes.PostProcessFrameBuffer = value);
        OutputGamma.Iter(value => attributes.PostProcessGamma = value);
    }
}

public sealed record ViewportLighting {
    public Option<DisplayPipelineAttributes.LightingSchema> Scheme { get; init; }
    public Option<Color> Ambient { get; init; }
    public Option<bool> Enabled { get; init; }
    public Option<bool> LightColors { get; init; }
    public Option<bool> PerPixel { get; init; }

    public static ViewportLighting Read(DisplayPipelineAttributes attributes) => new() {
        Scheme = attributes.LightingScheme,
        Ambient = attributes.AmbientLightingColor,
        Enabled = attributes.ShowLighting,
        LightColors = attributes.UseLightColor,
        PerPixel = attributes.PerPixelLighting,
    };

    internal void Apply(DisplayPipelineAttributes attributes) {
        Scheme.Iter(value => attributes.LightingScheme = value);
        (Enabled || Scheme.Map(static value => value is not DisplayPipelineAttributes.LightingSchema.None))
            .Iter(value => attributes.ShowLighting = value);
        Ambient.Iter(value => attributes.AmbientLightingColor = value);
        LightColors.Iter(value => attributes.UseLightColor = value);
        PerPixel.Iter(value => attributes.PerPixelLighting = value);
    }
}

public sealed record ViewportShadows {
    public Option<bool> Visible { get; init; }
    public Option<bool> Casting { get; init; }
    public Option<int> Intensity { get; init; }
    public Option<int> SoftEdgeQuality { get; init; }
    public Option<int> SkylightQuality { get; init; }
    public Option<double> Blur { get; init; }
    public Option<Color> Color { get; init; }
    public Option<bool> ClippedGeometryCasts { get; init; }
    public Option<int> TransparencyTolerance { get; init; }
    public Option<int> ShadowMapSize { get; init; }
    public Option<double> Bias { get; init; }
    public Option<float> ClippingRadius { get; init; }

    public static ViewportShadows Read(DisplayPipelineAttributes attributes) => new() {
        Visible = attributes.ShadowsOn,
        Casting = attributes.CastShadows,
        Intensity = attributes.ShadowIntensity,
        SoftEdgeQuality = attributes.ShadowSoftEdgeQuality,
        SkylightQuality = attributes.SkylightShadowQuality,
        Blur = attributes.ShadowEdgeBlur,
        Color = attributes.ShadowColor,
        ClippedGeometryCasts = attributes.ShadowsIgnoreUserDefinedClippingPlanes,
        TransparencyTolerance = attributes.ShadowTransparencyTolerance,
        ShadowMapSize = attributes.ShadowMemoryUsage,
        Bias = attributes.ShadowBiasX,
        ClippingRadius = attributes.ShadowClippingRadius,
    };

    internal void Apply(DisplayPipelineAttributes attributes) {
        Option<bool> lit = Intensity.Map(static value => value > 0);
        (Visible || lit).Iter(value => attributes.ShadowsOn = value);
        (Casting || lit).Iter(value => attributes.CastShadows = value);
        Intensity.Iter(value => attributes.ShadowIntensity = value);
        SoftEdgeQuality.Iter(value => attributes.ShadowSoftEdgeQuality = value);
        SkylightQuality.Iter(value => attributes.SkylightShadowQuality = value);
        Blur.Iter(value => attributes.ShadowEdgeBlur = value);
        Color.Iter(value => attributes.ShadowColor = value);
        ClippedGeometryCasts.Iter(value => attributes.ShadowsIgnoreUserDefinedClippingPlanes = value);
        TransparencyTolerance.Iter(value => attributes.ShadowTransparencyTolerance = value);
        ShadowMapSize.Iter(value => attributes.ShadowMemoryUsage = value);
        Bias.Iter(value => attributes.ShadowBiasX = value);
        ClippingRadius.Iter(value => attributes.ShadowClippingRadius = value);
    }
}

public sealed record ViewportGround {
    public Option<DisplayPipelineAttributes.GroundPlaneUsages> Source { get; init; }
    public Option<bool> Visible { get; init; }
    public Option<bool> ShadowOnly { get; init; }
    public Option<bool> AutomaticAltitude { get; init; }
    public Option<double> Altitude { get; init; }

    public static ViewportGround Read(DisplayPipelineAttributes attributes) => new() {
        Source = attributes.GroundPlaneUsage,
        Visible = attributes.CustomGroundPlaneOn,
        ShadowOnly = attributes.CustomGroundPlaneShadowOnly,
        AutomaticAltitude = attributes.CustomGroundPlaneAutomaticAltitude,
        Altitude = attributes.CustomGroundPlaneAltitude,
    };

    internal void Apply(DisplayPipelineAttributes attributes) {
        (Source || (Visible.IsSome || ShadowOnly.IsSome || AutomaticAltitude.IsSome || Altitude.IsSome
            ? Some(DisplayPipelineAttributes.GroundPlaneUsages.Custom) : None)).Iter(value => attributes.GroundPlaneUsage = value);
        Visible.Iter(value => attributes.CustomGroundPlaneOn = value);
        ShadowOnly.Iter(value => attributes.CustomGroundPlaneShadowOnly = value);
        (AutomaticAltitude || Altitude.Map(static _ => false)).Iter(value => attributes.CustomGroundPlaneAutomaticAltitude = value);
        Altitude.Iter(value => attributes.CustomGroundPlaneAltitude = value);
    }
}

public sealed record ViewportGrid {
    public Option<bool> UseDocumentGrid { get; init; }
    public Option<bool> DrawGrid { get; init; }
    public Option<bool> DrawAxes { get; init; }
    public Option<bool> DrawZAxis { get; init; }
    public Option<bool> DrawWorldAxes { get; init; }
    public Option<bool> OnTop { get; init; }
    public Option<bool> Transparent { get; init; }
    public Option<bool> DrawPlane { get; init; }
    public Option<float> Fade { get; init; }
    public Option<float> CornerRadius { get; init; }
    public Option<float> BoundaryThickness { get; init; }

    public static ViewportGrid Read(DisplayPipelineAttributes attributes) => new() {
        UseDocumentGrid = attributes.ViewSpecificAttributes.UseDocumentGrid,
        DrawGrid = attributes.ViewSpecificAttributes.DrawGrid,
        DrawAxes = attributes.ViewSpecificAttributes.DrawGridAxes,
        DrawZAxis = attributes.ViewSpecificAttributes.DrawZAxis,
        DrawWorldAxes = attributes.ViewSpecificAttributes.DrawWorldAxes,
        OnTop = attributes.ViewSpecificAttributes.ShowGridOnTop,
        Transparent = attributes.ViewSpecificAttributes.ShowTransparentGrid,
        DrawPlane = attributes.ViewSpecificAttributes.DrawTransparentGridPlane,
        Fade = attributes.ViewSpecificAttributes.GridFade,
        CornerRadius = attributes.ViewSpecificAttributes.GridCornerRadius,
        BoundaryThickness = attributes.ViewSpecificAttributes.GridBoundaryThickness,
    };

    internal void Apply(DisplayPipelineAttributes attributes) {
        DisplayPipelineAttributes.ViewDisplayAttributes view = attributes.ViewSpecificAttributes;
        UseDocumentGrid.Iter(value => view.UseDocumentGrid = value);
        DrawGrid.Iter(value => view.DrawGrid = value);
        DrawAxes.Iter(value => view.DrawGridAxes = value);
        DrawZAxis.Iter(value => view.DrawZAxis = value);
        DrawWorldAxes.Iter(value => view.DrawWorldAxes = value);
        OnTop.Iter(value => view.ShowGridOnTop = value);
        Transparent.Iter(value => view.ShowTransparentGrid = value);
        DrawPlane.Iter(value => view.DrawTransparentGridPlane = value);
        Fade.Iter(value => view.GridFade = value);
        CornerRadius.Iter(value => view.GridCornerRadius = value);
        BoundaryThickness.Iter(value => view.GridBoundaryThickness = value);
    }
}

public sealed record ViewportLocked {
    public Option<DisplayPipelineAttributes.LockedObjectUse> Source { get; init; }
    public Option<Color> Color { get; init; }
    public Option<bool> Ghost { get; init; }
    public Option<int> Transparency { get; init; }
    public Option<bool> Behind { get; init; }
    public Option<bool> IncludeLayers { get; init; }

    public static ViewportLocked Read(DisplayPipelineAttributes attributes) => new() {
        Source = attributes.LockedObjectUsage,
        Color = attributes.LockedColor,
        Ghost = attributes.GhostLockedObjects,
        Transparency = attributes.LockedObjectTransparency,
        Behind = attributes.LockedObjectsDrawBehindOthers,
        IncludeLayers = attributes.LayersFollowLockUsage,
    };

    internal void Apply(DisplayPipelineAttributes attributes) {
        (Source || Color.Map(static _ => DisplayPipelineAttributes.LockedObjectUse.SpecifyColor)).Iter(value => attributes.LockedObjectUsage = value);
        Color.Iter(value => attributes.LockedColor = value);
        (Ghost || Transparency.Map(static value => value > 0)).Iter(value => attributes.GhostLockedObjects = value);
        Transparency.Iter(value => attributes.LockedObjectTransparency = value);
        Behind.Iter(value => attributes.LockedObjectsDrawBehindOthers = value);
        IncludeLayers.Iter(value => attributes.LayersFollowLockUsage = value);
    }
}

public sealed record ViewportScene {
    public Option<bool> HonorDrawOrder { get; init; }
    public Option<PointStyle> PointCloudStyle { get; init; }
    public Option<float> PointCloudRadius { get; init; }
    public Option<bool> Transparent { get; init; }
    public Option<bool> Xray { get; init; }
    public Option<bool> VertexColors { get; init; }
    public Option<bool> ClippingPlanes { get; init; }
    public Option<bool> Lights { get; init; }
    public Option<bool> Points { get; init; }
    public Option<bool> PointClouds { get; init; }
    public Option<bool> Text { get; init; }
    public Option<bool> Annotations { get; init; }
    public Option<bool> BakeTextures { get; init; }
    public Option<bool> TangentEdges { get; init; }
    public Option<bool> TangentSeams { get; init; }
    public Option<bool> MeshVertices { get; init; }

    public static ViewportScene Read(DisplayPipelineAttributes attributes) => new() {
        Transparent = !attributes.DisableTransparency,
        Xray = attributes.XrayAllObjects,
        VertexColors = attributes.ShadeVertexColors,
        ClippingPlanes = attributes.ShowClippingPlanes,
        Lights = attributes.ShowLights,
        Points = attributes.ShowPoints,
        HonorDrawOrder = attributes.HonorDrawOrder,
        PointClouds = attributes.ShowPointClouds,
        PointCloudStyle = attributes.PointCloudStyle,
        PointCloudRadius = attributes.PointCloudRadius,
        Text = attributes.ShowText,
        Annotations = attributes.ShowAnnotations,
        BakeTextures = attributes.BakeTextures,
        TangentEdges = attributes.ShowTangentEdges,
        TangentSeams = attributes.ShowTangentSeams,
        MeshVertices = attributes.MeshSpecificAttributes.ShowMeshVertices,
    };

    internal void Apply(DisplayPipelineAttributes attributes) {
        Transparent.Iter(value => attributes.DisableTransparency = !value);
        Xray.Iter(value => attributes.XrayAllObjects = value);
        VertexColors.Iter(value => attributes.ShadeVertexColors = value);
        ClippingPlanes.Iter(value => attributes.ShowClippingPlanes = value);
        Lights.Iter(value => attributes.ShowLights = value);
        Points.Iter(value => attributes.ShowPoints = value);
        HonorDrawOrder.Iter(value => attributes.HonorDrawOrder = value);
        PointClouds.Iter(value => attributes.ShowPointClouds = value);
        PointCloudStyle.Iter(value => attributes.PointCloudStyle = value);
        PointCloudRadius.Iter(value => attributes.PointCloudRadius = value);
        Text.Iter(value => attributes.ShowText = value);
        Annotations.Iter(value => attributes.ShowAnnotations = value);
        BakeTextures.Iter(value => attributes.BakeTextures = value);
        TangentEdges.Iter(value => attributes.ShowTangentEdges = value);
        TangentSeams.Iter(value => attributes.ShowTangentSeams = value);
        MeshVertices.Iter(value => attributes.MeshSpecificAttributes.ShowMeshVertices = value);
    }
}

public sealed record ViewportSection {
    public Option<bool> FromObjects { get; init; }
    public Option<bool> DrawEdges { get; init; }
    public Option<bool> DrawFill { get; init; }
    public Option<bool> ClipSelection { get; init; }
    public Option<bool> ShadeSelectedPlane { get; init; }
    public Option<DisplayPipelineAttributes.ClippingEdgeColorUse> EdgeSource { get; init; }
    public Option<DisplayPipelineAttributes.ClippingPlaneFillColorUse> FillSource { get; init; }
    public Option<DisplayPipelineAttributes.ClippingShadeColorUse> ShadeSource { get; init; }
    public Option<ViewportStroke> Edge { get; init; }
    public Option<Color> Fill { get; init; }
    public Option<Color> Shade { get; init; }
    public Option<int> ShadeTransparency { get; init; }

    public static ViewportSection Read(DisplayPipelineAttributes attributes) => new() {
        FromObjects = attributes.UseSectionStyles,
        DrawEdges = attributes.ShowClippingEdges,
        DrawFill = attributes.ShowClippingFills,
        ClipSelection = attributes.ClipSelectionHighlight,
        ShadeSelectedPlane = attributes.ClippingShadeSelectedPlane,
        EdgeSource = attributes.ClippingEdgeColorUsage,
        FillSource = attributes.ClippingPlaneFillColorUsage,
        ShadeSource = attributes.ClippingShadeColorUsage,
        Fill = attributes.ClippingFillColor,
        Shade = attributes.ClippingShadeColor,
        ShadeTransparency = attributes.ClippingShadeTransparency,
        Edge = new ViewportStroke(attributes.ClippingEdgeColor, attributes.ClippingEdgeThickness),
    };

    internal void Apply(DisplayPipelineAttributes attributes) {
        (FromObjects || (Edge.IsSome || Fill.IsSome ? Some(value: false) : None)).Iter(value => attributes.UseSectionStyles = value);
        (DrawEdges || Edge.Map(static _ => true)).Iter(value => attributes.ShowClippingEdges = value);
        (DrawFill || Fill.Map(static _ => true)).Iter(value => attributes.ShowClippingFills = value);
        (EdgeSource || Edge.Map(static _ => DisplayPipelineAttributes.ClippingEdgeColorUse.SolidColor))
            .Iter(value => attributes.ClippingEdgeColorUsage = value);
        (FillSource || Fill.Map(static _ => DisplayPipelineAttributes.ClippingPlaneFillColorUse.SolidColor))
            .Iter(value => attributes.ClippingPlaneFillColorUsage = value);
        (ShadeSource || Shade.Map(static _ => DisplayPipelineAttributes.ClippingShadeColorUse.SolidColor))
            .Iter(value => attributes.ClippingShadeColorUsage = value);
        ClipSelection.Iter(value => attributes.ClipSelectionHighlight = value);
        ShadeSelectedPlane.Iter(value => attributes.ClippingShadeSelectedPlane = value);
        Edge.Iter(value => (attributes.ClippingEdgeColor, attributes.ClippingEdgeThickness) = (value.Color, value.Pixels));
        Fill.Iter(value => attributes.ClippingFillColor = value);
        Shade.Iter(value => attributes.ClippingShadeColor = value);
        ShadeTransparency.Iter(value => attributes.ClippingShadeTransparency = value);
    }
}

public sealed partial record ViewportStyle {
    public static StyleSlot<ViewportBackground> Background { get; } = new(new ModeSetting<ViewportBackground>(ViewportBackground.Read, static (attributes, value) => value.Apply(attributes)));
    public static StyleSlot<ViewportFace> Front { get; } = new(static value => new([value.Shaded(back: false)], []), ViewportFace.FrontSettings.Reset);
    public static StyleSlot<ViewportFace> Back { get; } = new(static value => new([value.Shaded(back: true)], []), ViewportFace.BackSettings.Reset);
    public static StyleSlot<ViewportMaterial> FrontFinish { get; } = new(new ModeSetting<ViewportMaterial>(
        static attributes => ViewportMaterial.Read(attributes.FrontMaterial), static (attributes, value) => value.Apply(attributes.FrontMaterial)));
    public static StyleSlot<ViewportMaterial> BackFinish { get; } = new(new ModeSetting<ViewportMaterial>(
        static attributes => ViewportMaterial.Read(attributes.BackMaterial), static (attributes, value) => value.Apply(attributes.BackMaterial)));
    public static StyleSlot<Material> FrontMaterial { get; } = new(static value => new([DisplayModes.Faces(Some(value), None)], []), static () => ViewportFace.RestoreMaterial(back: false));
    public static StyleSlot<Material> BackMaterial { get; } = new(static value => new([DisplayModes.Faces(None, Some(value))], []), static () => ViewportFace.RestoreMaterial(back: true));
    public static StyleSlot<ViewportLighting> Lighting { get; } = new(new ModeSetting<ViewportLighting>(ViewportLighting.Read, static (attributes, value) => value.Apply(attributes)));
    public static StyleSlot<Seq<ViewportLight>> Lights { get; } = new(DisplayModes.LightRig, DisplayModes.RestoreLightRig);
    public static StyleSlot<Seq<Light>> LightRig { get; } = new(DisplayModes.LightRig, DisplayModes.RestoreLightRig);
    public static StyleSlot<ViewportRendering> Rendering { get; } = new(DisplayModes.Rendering);
    public static StyleSlot<ViewportShadows> Shadows { get; } = new(new ModeSetting<ViewportShadows>(ViewportShadows.Read, static (attributes, value) => value.Apply(attributes)));
    public static StyleSlot<ViewportGround> Ground { get; } = new(new ModeSetting<ViewportGround>(ViewportGround.Read, static (attributes, value) => value.Apply(attributes)));
    public static StyleSlot<ViewportGrid> Grid { get; } = new(new ModeSetting<ViewportGrid>(ViewportGrid.Read, static (attributes, value) => value.Apply(attributes)));
    public static StyleSlot<ViewportWorkflow> LinearWorkflow { get; } = new(new ModeSetting<ViewportWorkflow>(ViewportWorkflow.Read, static (attributes, value) => value.Apply(attributes)));
    public static StyleSlot<ViewportLocked> LockedObjects { get; } = new(new ModeSetting<ViewportLocked>(ViewportLocked.Read, static (attributes, value) => value.Apply(attributes)));
    public static StyleSlot<ViewportScene> Scene { get; } = new(new ModeSetting<ViewportScene>(ViewportScene.Read, static (attributes, value) => value.Apply(attributes)));
    public static StyleSlot<ViewportSection> Section { get; } = new(new ModeSetting<ViewportSection>(ViewportSection.Read, static (attributes, value) => value.Apply(attributes)));
    public static StyleSlot<DisplayModeAppearance> Effects { get; } = new(static value => value);
    public static StyleSlot<(Color Color, float Amount)> ColorFade { get; } = new(DisplayModes.ColorFade);
    public static StyleSlot<float> Dither { get; } = new(DisplayModes.DitherTransparency);
    public static StyleSlot<(float Strength, float WidthInPixels)> Hatch { get; } = new(DisplayModes.DiagonalHatch);
    public static StyleSlot<Option<IsoDrawEffect>> IsoContours { get; } = new(DisplayModes.IsoContours);
    public static StyleSlot<ParallelLineShading> ParallelLines { get; } = new(static value => value.Appearance, ParallelLineShading.Reset);
}
