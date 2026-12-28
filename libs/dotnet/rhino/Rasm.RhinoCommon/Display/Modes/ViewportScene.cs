using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;
using UnitsNet.Units;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportBackground {
    public Option<Color> TopLeft { get; init => field = value.Unnamed(); }
    public Option<Color> TopRight { get; init => field = value.Unnamed(); }
    public Option<Color> BottomLeft { get; init => field = value.Unnamed(); }
    public Option<Color> BottomRight { get; init => field = value.Unnamed(); }
    public Option<string> Picture { get; init; }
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
            Source = Source || Picture.Map(static _ => DisplayPipelineAttributes.FrameBufferFillMode.Bitmap) || Corners.Map(static fill => (fill.TopLeft == fill.TopRight && fill.BottomLeft == fill.BottomRight, fill.TopLeft == fill.BottomLeft) switch {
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
    public Option<bool> HiddenLights { get; init; }
    public Option<bool> LightColors { get; init; }
    public Option<bool> PerPixel { get; init; }

    internal ViewportLighting Implied() {
        Option<DisplayPipelineAttributes.LightingSchema> scheme = Scheme || Lights.Map(static _ => DisplayPipelineAttributes.LightingSchema.CustomLighting);
        return this with { Scheme = scheme, Enabled = Enabled || scheme.Map(static held => held is not DisplayPipelineAttributes.LightingSchema.None) };
    }
}

public sealed record ViewportShadows {
    private const int SoftestEdge = 12;

    public Option<bool> Visible { get; init; }
    public Option<bool> Casting { get; init; }
    [Range(0, 100)] public Option<int> Intensity { get; init; }
    [Range(0, SoftestEdge)] public Option<int> SoftEdgeQuality { get; init; }
    [Range(0, 8)] public Option<int> SkylightQuality { get; init; }
    [Range(0d, 16d)] public Option<double> Blur { get; init; }
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    public Option<bool> ClippedGeometryCasts { get; init; }
    [Range(0, 100)] public Option<int> TransparencyTolerance { get; init; }
    [Range(1, 16_384)] public Option<int> ShadowMapSize { get; init; }
    [Range(0d, 50d)] public Option<double> Bias { get; init; }
    public Option<float> ClippingRadius { get; init; }

    public ViewportShadows Softened(double blur)
        => this with {
            Blur = blur,
            SoftEdgeQuality = SoftEdgeQuality.Map(quality =>
                int.Clamp(quality + (int)double.Round(blur - Blur.IfNone(0d), MidpointRounding.AwayFromZero), 0, SoftestEdge)),
        };

    internal ViewportShadows Implied() {
        Option<bool> lit = Intensity.Map(static value => value > 0);
        return this with { Visible = Visible || lit, Casting = Casting || lit };
    }
}

public sealed record ViewportGround {
    public Option<DisplayPipelineAttributes.GroundPlaneUsages> Source { get; init; }
    public Option<bool> Visible { get; init; }
    public Option<bool> ShadowOnly { get; init; }
    public Option<bool> AutomaticAltitude { get; init; }
    public Option<double> Altitude { get; init; }

    internal ViewportGround Implied()
        => this with {
            Source = Source || Conversions.Present(this != new ViewportGround(), DisplayPipelineAttributes.GroundPlaneUsages.Custom),
            AutomaticAltitude = AutomaticAltitude || Altitude.Map(static _ => false),
        };
}

public sealed record ViewportWorkflow {
    public Option<DisplayPipelineAttributes.LinearWorkflowUsages> Source { get; init; }
    public Option<bool> Colors { get; init; }
    public Option<bool> Textures { get; init; }
    [Range(1d, 2.6d)] public Option<float> InputGamma { get; init; }
    public Option<bool> FrameBuffer { get; init; }
    [Range(1d, 2.6d)] public Option<float> OutputGamma { get; init; }

    internal ViewportWorkflow Implied()
        => this with {
            Source = Source || Conversions.Present(this != new ViewportWorkflow(), DisplayPipelineAttributes.LinearWorkflowUsages.Custom),
            InputGamma = InputGamma || OutputGamma,
            FrameBuffer = FrameBuffer || OutputGamma.Map(static _ => true),
        };
}

public sealed record ViewportGrid {
    public Option<bool> UseDocumentGrid { get; init; }
    public Option<bool> DrawGrid { get; init; }
    public Option<bool> DrawAxes { get; init; }
    public Option<bool> DrawZAxis { get; init; }
    public Option<bool> OnTop { get; init; }
    public Option<bool> Transparent { get; init; }
    [Range(0, 100)] public Option<int> Transparency { get; init; }
    public Option<bool> Blend { get; init; }
    [Range(0d, 1d), Unit(RatioUnit.DecimalFraction)] public Option<float> Fade { get; init; }
    [Range(0d, 1d), Unit(RatioUnit.DecimalFraction)] public Option<float> CornerRadius { get; init; }
    public Option<float> BoundaryThickness { get; init; }
    public Option<bool> DrawPlane { get; init; }
    public Option<DisplayPipelineAttributes.GridPlaneVisibilityMode> PlaneVisibility { get; init; }
    public Option<bool> PlaneUsesGridColor { get; init; }
    public Option<Color> PlaneColor { get; init => field = value.Unnamed(); }
    [Range(0, 100)] public Option<int> PlaneTransparency { get; init; }
    public Option<bool> DrawWorldAxes { get; init; }
    [Range(0, 100)] public Option<int> WorldAxesSize { get; init; }
    public Option<DisplayPipelineAttributes.WorldAxesIconColorUse> WorldAxesSource { get; init; }
    public Option<Color> WorldAxisX { get; init => field = value.Unnamed(); }
    public Option<Color> WorldAxisY { get; init => field = value.Unnamed(); }
    public Option<Color> WorldAxisZ { get; init => field = value.Unnamed(); }

    internal ViewportGrid Implied()
        => this with {
            UseDocumentGrid = UseDocumentGrid || Conversions.Present(this != new ViewportGrid(), value: false),
            PlaneUsesGridColor = PlaneUsesGridColor || PlaneColor.Map(static _ => false),
            WorldAxesSource = WorldAxesSource || (WorldAxisX || WorldAxisY || WorldAxisZ).Map(static _ => DisplayPipelineAttributes.WorldAxesIconColorUse.Custom),
        };
}

public sealed record ViewportPoints {
    public Option<bool> Visible { get; init; }
    public Option<PointStyle> Style { get; init; }
    public Option<PointStyle> WeightedStyle { get; init; }
    [Range(1d, 16d)] public Option<float> Radius { get; init; }
    public Option<bool> ShowClouds { get; init; }
    public Option<PointStyle> CloudStyle { get; init; }
    [Range(1d, 16d)] public Option<float> CloudRadius { get; init; }
    public Option<PointStyle> CloudGripStyle { get; init; }
    [Range(1, 16)] public Option<int> CloudGripPixels { get; init; }
    public Option<bool> ShowMeshVertices { get; init; }
    [Range(1, 16)] public Option<int> MeshVertexPixels { get; init; }
}

public sealed record ViewportControlPolygons {
    public Option<bool> Visible { get; init; }
    public Option<bool> Highlight { get; init; }
    public Option<bool> SolidLines { get; init; }
    public Option<int> Pixels { get; init; }
    public Option<bool> SingleColor { get; init; }
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    public Option<bool> ShowPoints { get; init; }
    public Option<PointStyle> PointStyle { get; init; }
    [Range(1, 16)] public Option<int> PointPixels { get; init; }
    public Option<bool> ShowObjects { get; init; }

    internal ViewportControlPolygons Implied() => this with { SingleColor = SingleColor || Color.Map(static _ => true) };
}

public sealed record ViewportLocked {
    public Option<DisplayPipelineAttributes.LockedObjectUse> Source { get; init; }
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    public Option<bool> Ghost { get; init; }
    [Range(0, 100)] public Option<int> Transparency { get; init; }
    public Option<bool> Behind { get; init; }
    public Option<bool> IncludeLayers { get; init; }

    internal ViewportLocked Implied()
        => this with {
            Source = Source || Color.Map(static _ => DisplayPipelineAttributes.LockedObjectUse.SpecifyColor),
            Ghost = Ghost || Transparency.Map(static value => value > 0),
        };
}

public sealed record ViewportScene {
    public Option<bool> Shaded { get; init; }
    public Option<bool> VertexColors { get; init; }
    public Option<bool> Decals { get; init; }
    public Option<bool> BakeTextures { get; init; }
    public Option<bool> Transparent { get; init; }
    public Option<bool> Xray { get; init; }
    public Option<bool> HonorDrawOrder { get; init; }
    public Option<bool> TangentEdges { get; init; }
    public Option<bool> TangentSeams { get; init; }
    public Option<bool> Lights { get; init; }
    public Option<bool> ClippingPlanes { get; init; }
    public Option<bool> Text { get; init; }
    public Option<bool> Annotations { get; init; }
    public Option<bool> Conduits { get; init; }
    public Option<bool> Highlights { get; init; }
    public Option<bool> HighlightSurfaces { get; init; }
    public Option<bool> HighlightMeshes { get; init; }
    public Option<DisplayPipelineAttributes.BoundingBoxDisplayMode> BoundingBoxes { get; init; }
    public Option<double> HorizontalScale { get; init; }
    public Option<double> VerticalScale { get; init; }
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
    [Range(0, 100)] public Option<int> ShadeTransparency { get; init; }

    internal ViewportSection Implied()
        => this with {
            FromObjects = FromObjects || Conversions.Present(EdgeColor.IsSome || Fill.IsSome, value: false),
            DrawEdges = DrawEdges || EdgeColor.Map(static _ => true),
            DrawFill = DrawFill || Fill.Map(static _ => true),
            EdgeSource = EdgeSource || EdgeColor.Map(static _ => DisplayPipelineAttributes.ClippingEdgeColorUse.SolidColor),
            FillSource = FillSource || Fill.Map(static _ => DisplayPipelineAttributes.ClippingPlaneFillColorUse.SolidColor),
            ShadeSource = ShadeSource || Shade.Map(static _ => DisplayPipelineAttributes.ClippingShadeColorUse.SolidColor),
        };
}
