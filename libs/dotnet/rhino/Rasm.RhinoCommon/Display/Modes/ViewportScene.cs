using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportBackground {
    public Option<Color> TopLeft { get; init => field = value.Unnamed(); }
    public Option<Color> TopRight { get; init => field = value.Unnamed(); }
    public Option<Color> BottomLeft { get; init => field = value.Unnamed(); }
    public Option<Color> BottomRight { get; init => field = value.Unnamed(); }
    public Option<DisplayPipelineAttributes.FrameBufferFillMode> Source { get; init; }

    private Option<(Color TopLeft, Color BottomLeft, Color TopRight, Color BottomRight)> Corners
        => from topLeft in TopLeft
           from bottomLeft in BottomLeft
           from topRight in TopRight
           from bottomRight in BottomRight
           select (topLeft, bottomLeft, topRight, bottomRight);

    public static ViewportBackground Of(Color top, Option<Color> bottom = default)
        => new() { TopLeft = top, TopRight = top, BottomLeft = bottom.IfNone(top), BottomRight = bottom.IfNone(top) };

    internal static ViewportBackground Read(DisplayPipelineAttributes attributes) {
        attributes.GetFill(out Color topLeft, out Color bottomLeft, out Color topRight, out Color bottomRight);
        return attributes.FillMode switch {
            DisplayPipelineAttributes.FrameBufferFillMode.SolidColor => Of(topLeft) with { Source = attributes.FillMode },
            DisplayPipelineAttributes.FrameBufferFillMode.Gradient2Color => Of(topLeft, bottomLeft) with { Source = attributes.FillMode },
            _ => new() { TopLeft = topLeft, TopRight = topRight, BottomLeft = bottomLeft, BottomRight = bottomRight, Source = attributes.FillMode },
        };
    }

    internal ViewportBackground Implied()
        => this with {
            Source = Source || Corners.Map(static fill => (fill.TopLeft == fill.TopRight && fill.BottomLeft == fill.BottomRight, fill.TopLeft == fill.BottomLeft) switch {
                (true, true) => DisplayPipelineAttributes.FrameBufferFillMode.SolidColor,
                (true, false) => DisplayPipelineAttributes.FrameBufferFillMode.Gradient2Color,
                _ => DisplayPipelineAttributes.FrameBufferFillMode.Gradient4Color,
            }),
        };

    internal void Apply(DisplayPipelineAttributes attributes) {
        ViewportBackground held = Read(attributes);
        (this with {
            TopLeft = TopLeft || held.TopLeft,
            TopRight = TopRight || held.TopRight,
            BottomLeft = BottomLeft || held.BottomLeft,
            BottomRight = BottomRight || held.BottomRight,
        }).Corners.Filter(fill => held.Corners != Some(fill)).Iter(fill => attributes.SetFill(fill.TopLeft, fill.BottomLeft, fill.TopRight, fill.BottomRight));
        attributes.FillMode = Source.IfNone(attributes.FillMode);
    }
}

public sealed record ViewportLight(Vector3d Direction, Color Diffuse, Color Specular) {
    public Color Diffuse { get; init; } = Diffuse.Unnamed();
    public Color Specular { get; init; } = Specular.Unnamed();
    public Guid Id { get; init; }
    public double Intensity { get; init; } = 1d;

    internal static Option<Seq<ViewportLight>> Read(Seq<(Guid Id, Light Light)> lights)
        => Conversions.Present(lights.ForAll(static row => row.Light.LightStyle is LightStyle.CameraDirectional), lights.Map(static row =>
            new ViewportLight(row.Light.Direction, row.Light.Diffuse, row.Light.Specular) { Id = row.Id, Intensity = row.Light.Intensity }).Strict());

    internal Light Geometry() {
        Vector3d direction = Direction;
        _ = direction.Unitize();
        return new Light {
            Id = Id,
            LightStyle = LightStyle.CameraDirectional,
            Direction = direction,
            Diffuse = Diffuse,
            Specular = Specular,
            Intensity = Intensity,
        };
    }
}

public sealed record ViewportLighting {
    public Option<DisplayPipelineAttributes.LightingSchema> Scheme { get; init; }
    public Option<Seq<ViewportLight>> Lights { get; init; }
    public Option<Color> Ambient { get; init => field = value.Unnamed(); }
    public Option<bool> Enabled { get; init; }
    public Option<bool> LightColors { get; init; }
    public Option<bool> PerPixel { get; init; }

    internal static ViewportLighting Read(DisplayPipelineAttributes attributes)
        => new() {
            Scheme = attributes.LightingScheme, Ambient = attributes.AmbientLightingColor, Enabled = attributes.ShowLighting,
            LightColors = attributes.UseLightColor, PerPixel = attributes.PerPixelLighting,
        };

    internal ViewportLighting Implied() {
        Option<DisplayPipelineAttributes.LightingSchema> scheme = Scheme || Lights.Map(static _ => DisplayPipelineAttributes.LightingSchema.CustomLighting);
        return this with { Scheme = scheme, Enabled = Enabled || scheme.Map(static held => held is not DisplayPipelineAttributes.LightingSchema.None) };
    }

    internal void Apply(DisplayPipelineAttributes attributes) {
        Scheme.Iter(value => attributes.LightingScheme = value);
        Enabled.Iter(value => attributes.ShowLighting = value);
        Ambient.Iter(value => attributes.AmbientLightingColor = value);
        LightColors.Iter(value => attributes.UseLightColor = value);
        PerPixel.Iter(value => attributes.PerPixelLighting = value);
    }
}

public sealed record ViewportShadows {
    private const int SoftestEdge = 12;

    public Option<bool> Visible { get; init; }
    public Option<bool> Casting { get; init; }
    [Range(0, 100)] public Option<int> Intensity { get; init; }
    [Range(0, SoftestEdge)] public Option<int> SoftEdgeQuality { get; init; }
    [Range(0, 10)] public Option<int> SkylightQuality { get; init; }
    [Range(0d, 16d)] public Option<double> Blur { get; init; }
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    public Option<bool> ClippedGeometryCasts { get; init; }
    public Option<int> TransparencyTolerance { get; init; }
    public Option<int> ShadowMapSize { get; init; }
    public Option<double> Bias { get; init; }
    public Option<float> ClippingRadius { get; init; }

    public ViewportShadows Softened(double blur)
        => this with {
            Blur = blur,
            SoftEdgeQuality = SoftEdgeQuality.Map(quality =>
                int.Clamp(quality + (int)double.Round(blur - Blur.IfNone(0d), MidpointRounding.AwayFromZero), 0, SoftestEdge)),
        };

    internal static ViewportShadows Read(DisplayPipelineAttributes attributes)
        => new() {
            Visible = attributes.ShadowsOn, Casting = attributes.CastShadows, Intensity = attributes.ShadowIntensity,
            SoftEdgeQuality = attributes.ShadowSoftEdgeQuality, SkylightQuality = attributes.SkylightShadowQuality, Blur = attributes.ShadowEdgeBlur,
            Color = attributes.ShadowColor, ClippedGeometryCasts = attributes.ShadowsIgnoreUserDefinedClippingPlanes,
            TransparencyTolerance = attributes.ShadowTransparencyTolerance, ShadowMapSize = attributes.ShadowMemoryUsage, Bias = attributes.ShadowBiasX,
            ClippingRadius = attributes.ShadowClippingRadius,
        };

    internal ViewportShadows Implied() {
        Option<bool> lit = Intensity.Map(static value => value > 0);
        return this with { Visible = Visible || lit, Casting = Casting || lit };
    }

    internal void Apply(DisplayPipelineAttributes attributes) {
        Visible.Iter(value => attributes.ShadowsOn = value);
        Casting.Iter(value => attributes.CastShadows = value);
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

    internal static ViewportGround Read(DisplayPipelineAttributes attributes)
        => new() {
            Source = attributes.GroundPlaneUsage, Visible = attributes.CustomGroundPlaneOn, ShadowOnly = attributes.CustomGroundPlaneShadowOnly,
            AutomaticAltitude = attributes.CustomGroundPlaneAutomaticAltitude, Altitude = attributes.CustomGroundPlaneAltitude,
        };

    internal ViewportGround Implied()
        => this with {
            Source = Source || Conversions.Present(this != new ViewportGround(), DisplayPipelineAttributes.GroundPlaneUsages.Custom),
            AutomaticAltitude = AutomaticAltitude || Altitude.Map(static _ => false),
        };

    internal void Apply(DisplayPipelineAttributes attributes) {
        Source.Iter(value => attributes.GroundPlaneUsage = value);
        Visible.Iter(value => attributes.CustomGroundPlaneOn = value);
        ShadowOnly.Iter(value => attributes.CustomGroundPlaneShadowOnly = value);
        AutomaticAltitude.Iter(value => attributes.CustomGroundPlaneAutomaticAltitude = value);
        Altitude.Iter(value => attributes.CustomGroundPlaneAltitude = value);
    }
}

public sealed record ViewportWorkflow {
    public Option<DisplayPipelineAttributes.LinearWorkflowUsages> Source { get; init; }
    public Option<bool> Colors { get; init; }
    public Option<bool> Textures { get; init; }
    [Range(1d, 2.6d)] public Option<float> InputGamma { get; init; }
    public Option<bool> FrameBuffer { get; init; }
    [Range(1d, 2.6d)] public Option<float> OutputGamma { get; init; }

    internal static ViewportWorkflow Read(DisplayPipelineAttributes attributes)
        => new() {
            Source = attributes.LinearWorkflowUsage, Colors = attributes.PreProcessColors, Textures = attributes.PreProcessTextures,
            InputGamma = attributes.PreProcessGamma, FrameBuffer = attributes.PostProcessFrameBuffer, OutputGamma = attributes.PostProcessGamma,
        };

    internal ViewportWorkflow Implied()
        => this with {
            Source = Source || Conversions.Present(this != new ViewportWorkflow(), DisplayPipelineAttributes.LinearWorkflowUsages.Custom),
            InputGamma = InputGamma || OutputGamma,
        };

    internal void Apply(DisplayPipelineAttributes attributes) {
        Source.Iter(value => attributes.LinearWorkflowUsage = value);
        Colors.Iter(value => attributes.PreProcessColors = value);
        Textures.Iter(value => attributes.PreProcessTextures = value);
        InputGamma.Iter(value => attributes.PreProcessGamma = value);
        FrameBuffer.Iter(value => attributes.PostProcessFrameBuffer = value);
        OutputGamma.Iter(value => attributes.PostProcessGamma = value);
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
    [Range(0d, 1d)] public Option<float> Fade { get; init; }
    [Range(0d, 1d)] public Option<float> CornerRadius { get; init; }
    public Option<float> BoundaryThickness { get; init; }

    internal static ViewportGrid Read(DisplayPipelineAttributes attributes)
        => attributes.ViewSpecificAttributes switch {
            var view => new() {
                UseDocumentGrid = view.UseDocumentGrid, DrawGrid = view.DrawGrid, DrawAxes = view.DrawGridAxes, DrawZAxis = view.DrawZAxis,
                DrawWorldAxes = view.DrawWorldAxes, OnTop = view.ShowGridOnTop, Transparent = view.ShowTransparentGrid,
                DrawPlane = view.DrawTransparentGridPlane, Fade = view.GridFade, CornerRadius = view.GridCornerRadius,
                BoundaryThickness = view.GridBoundaryThickness,
            },
        };

    internal ViewportGrid Implied() => this with { UseDocumentGrid = UseDocumentGrid || Conversions.Present(this != new ViewportGrid(), value: false) };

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
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    public Option<bool> Ghost { get; init; }
    [Range(0, 100)] public Option<int> Transparency { get; init; }
    public Option<bool> Behind { get; init; }
    public Option<bool> IncludeLayers { get; init; }

    internal static ViewportLocked Read(DisplayPipelineAttributes attributes)
        => new() {
            Source = attributes.LockedObjectUsage, Color = attributes.LockedColor, Ghost = attributes.GhostLockedObjects,
            Transparency = attributes.LockedObjectTransparency, Behind = attributes.LockedObjectsDrawBehindOthers,
            IncludeLayers = attributes.LayersFollowLockUsage,
        };

    internal ViewportLocked Implied()
        => this with {
            Source = Source || Color.Map(static _ => DisplayPipelineAttributes.LockedObjectUse.SpecifyColor),
            Ghost = Ghost || Transparency.Map(static value => value > 0),
        };

    internal void Apply(DisplayPipelineAttributes attributes) {
        Source.Iter(value => attributes.LockedObjectUsage = value);
        Color.Iter(value => attributes.LockedColor = value);
        Ghost.Iter(value => attributes.GhostLockedObjects = value);
        Transparency.Iter(value => attributes.LockedObjectTransparency = value);
        Behind.Iter(value => attributes.LockedObjectsDrawBehindOthers = value);
        IncludeLayers.Iter(value => attributes.LayersFollowLockUsage = value);
    }
}

public sealed record ViewportScene {
    public Option<bool> HonorDrawOrder { get; init; }
    public Option<PointStyle> PointCloudStyle { get; init; }
    [Range(1d, 16d)] public Option<float> PointCloudRadius { get; init; }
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

    internal static ViewportScene Read(DisplayPipelineAttributes attributes)
        => new() {
            HonorDrawOrder = attributes.HonorDrawOrder, PointCloudStyle = attributes.PointCloudStyle, PointCloudRadius = attributes.PointCloudRadius,
            Transparent = !attributes.DisableTransparency, Xray = attributes.XrayAllObjects, VertexColors = attributes.ShadeVertexColors,
            ClippingPlanes = attributes.ShowClippingPlanes, Lights = attributes.ShowLights, Points = attributes.ShowPoints,
            PointClouds = attributes.ShowPointClouds, Text = attributes.ShowText, Annotations = attributes.ShowAnnotations,
            BakeTextures = attributes.BakeTextures, TangentEdges = attributes.ShowTangentEdges, TangentSeams = attributes.ShowTangentSeams,
            MeshVertices = attributes.MeshSpecificAttributes.ShowMeshVertices,
        };

    internal void Apply(DisplayPipelineAttributes attributes) {
        HonorDrawOrder.Iter(value => attributes.HonorDrawOrder = value);
        PointCloudStyle.Iter(value => attributes.PointCloudStyle = value);
        PointCloudRadius.Iter(value => attributes.PointCloudRadius = value);
        Transparent.Iter(value => attributes.DisableTransparency = !value);
        Xray.Iter(value => attributes.XrayAllObjects = value);
        VertexColors.Iter(value => attributes.ShadeVertexColors = value);
        ClippingPlanes.Iter(value => attributes.ShowClippingPlanes = value);
        Lights.Iter(value => attributes.ShowLights = value);
        Points.Iter(value => attributes.ShowPoints = value);
        PointClouds.Iter(value => attributes.ShowPointClouds = value);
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
    public Option<Color> EdgeColor { get; init => field = value.Unnamed(); }
    [Range(1, 8)] public Option<int> EdgePixels { get; init; }
    public Option<Color> Fill { get; init => field = value.Unnamed(); }
    public Option<Color> Shade { get; init => field = value.Unnamed(); }
    public Option<int> ShadeTransparency { get; init; }

    internal static ViewportSection Read(DisplayPipelineAttributes attributes)
        => new() {
            FromObjects = attributes.UseSectionStyles, DrawEdges = attributes.ShowClippingEdges, DrawFill = attributes.ShowClippingFills,
            ClipSelection = attributes.ClipSelectionHighlight, ShadeSelectedPlane = attributes.ClippingShadeSelectedPlane,
            EdgeSource = attributes.ClippingEdgeColorUsage, FillSource = attributes.ClippingPlaneFillColorUsage, ShadeSource = attributes.ClippingShadeColorUsage,
            EdgeColor = attributes.ClippingEdgeColor, EdgePixels = attributes.ClippingEdgeThickness, Fill = attributes.ClippingFillColor,
            Shade = attributes.ClippingShadeColor, ShadeTransparency = attributes.ClippingShadeTransparency,
        };

    internal ViewportSection Implied()
        => this with {
            FromObjects = FromObjects || Conversions.Present(EdgeColor.IsSome || Fill.IsSome, value: false),
            DrawEdges = DrawEdges || EdgeColor.Map(static _ => true),
            DrawFill = DrawFill || Fill.Map(static _ => true),
            EdgeSource = EdgeSource || EdgeColor.Map(static _ => DisplayPipelineAttributes.ClippingEdgeColorUse.SolidColor),
            FillSource = FillSource || Fill.Map(static _ => DisplayPipelineAttributes.ClippingPlaneFillColorUse.SolidColor),
            ShadeSource = ShadeSource || Shade.Map(static _ => DisplayPipelineAttributes.ClippingShadeColorUse.SolidColor),
        };

    internal void Apply(DisplayPipelineAttributes attributes) {
        FromObjects.Iter(value => attributes.UseSectionStyles = value);
        DrawEdges.Iter(value => attributes.ShowClippingEdges = value);
        DrawFill.Iter(value => attributes.ShowClippingFills = value);
        ClipSelection.Iter(value => attributes.ClipSelectionHighlight = value);
        ShadeSelectedPlane.Iter(value => attributes.ClippingShadeSelectedPlane = value);
        EdgeSource.Iter(value => attributes.ClippingEdgeColorUsage = value);
        FillSource.Iter(value => attributes.ClippingPlaneFillColorUsage = value);
        ShadeSource.Iter(value => attributes.ClippingShadeColorUsage = value);
        EdgeColor.Iter(value => attributes.ClippingEdgeColor = value);
        EdgePixels.Iter(value => attributes.ClippingEdgeThickness = value);
        Fill.Iter(value => attributes.ClippingFillColor = value);
        Shade.Iter(value => attributes.ClippingShadeColor = value);
        ShadeTransparency.Iter(value => attributes.ClippingShadeTransparency = value);
    }
}
