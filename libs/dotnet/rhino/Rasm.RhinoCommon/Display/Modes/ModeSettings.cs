using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Linq.Expressions;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ModeSetting(
    Key Field,
    Func<ViewportStyle, DisplayPipelineAttributes, ModeTable, ViewportStyle> Read,
    Func<ViewportStyle, DisplayPipelineAttributes, Fin<HashMap<ModeKey, ModeValue>>> Write) {
    internal bool Constant { get; init; }
    internal Option<DomainRule<ViewportStyle>> Choices { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModeSettings {
    private const string View = "View settings";
    private const string Shading = "Shading";
    private const string Lighting = "Lighting";
    private const string Objects = "Objects";

    private static readonly HashMap<ModeKey, ModeValue> s_emptyRows = HashMap<ModeKey, ModeValue>();

    private static readonly Seq<(PointStyle Style, int Stored)> s_gripStyles = [
        (PointStyle.ControlPoint, 100), (PointStyle.ActivePoint, 101), (PointStyle.RoundControlPoint, 102), (PointStyle.RoundActivePoint, 103), (PointStyle.DiamondControlPoint, 104),
        (PointStyle.VariableDot, 50), (PointStyle.RoundDot, 51), (PointStyle.Diamond, 52), (PointStyle.Triangle, 2), (PointStyle.Heart, 3), (PointStyle.Chevron, 4),
        (PointStyle.Clover, 5), (PointStyle.Tag, 6), (PointStyle.X, 7), (PointStyle.Asterisk, 8), (PointStyle.Pin, 9), (PointStyle.ArrowTail, 10), (PointStyle.ArrowTip, 11),
    ];

    private static readonly Seq<(Property<ViewportPainting> Field, PaintingMedium Medium, string Entry)> s_media = Property.Derived<ViewportPainting>().Choose(static field =>
        toSeq(Enum.GetValues<PaintingMedium>()).Find(medium => field.Key.Identifier.StartsWith($"{medium}", StringComparison.Ordinal))
            .Map(medium => (field, medium, medium is PaintingMedium.Watercolor ? $"WC{field.Key.Identifier[$"{medium}".Length..]}" : field.Key.Identifier))).Strict();

    // --- [TABLE]

    private static readonly Seq<ModeSetting> s_stated = [
        // --- [VIEWPORT]

        new(new Key.Named(nameof(ViewportStyle.Background)),
            static (style, attributes, _) => style with { Background = ViewportBackground.Read(attributes) with { Renderer = style.Background.Renderer } },
            static (change, attributes) => {
                change.Background.Apply(attributes);
                return s_emptyRows;
            }),
        Row(static style => style.Background.Picture, new ModeKey(View, "BackgroundBitmap"), static text => Optional(text).Filter(static path => path.Length > 0),
            static path => new ModeValue.Packaged(path)),
        Member(static style => style.GroundPlane.Source, static host => host.GroundPlaneUsage),
        Member(static style => style.GroundPlane.Visible, static host => host.CustomGroundPlaneOn),
        Member(static style => style.GroundPlane.ShadowOnly, static host => host.CustomGroundPlaneShadowOnly),
        Member(static style => style.GroundPlane.AutomaticAltitude, static host => host.CustomGroundPlaneAutomaticAltitude),
        Member(static style => style.GroundPlane.Altitude, static host => host.CustomGroundPlaneAltitude),
        Member(static style => style.LinearWorkflow.Source, static host => host.LinearWorkflowUsage),
        Member(static style => style.LinearWorkflow.InputColors, static host => host.PreProcessColors),
        Member(static style => style.LinearWorkflow.InputTextures, static host => host.PreProcessTextures),
        Member(static style => style.LinearWorkflow.InputGamma, static host => host.PreProcessGamma),
        Member(static style => style.LinearWorkflow.OutputImage, static host => host.PostProcessFrameBuffer),
        Member(static style => style.LinearWorkflow.OutputGamma, static host => host.PostProcessGamma),

        // --- [SURFACES]

        Member(static style => style.Shading.Enabled, static host => host.ShadingEnabled),
        Member(static style => style.Shading.VertexColors, static host => host.ShadeVertexColors),
        Flag(static style => style.Shading.Decals, new ModeKey(Shading, "ShowDecals")),
        Member(static style => style.Shading.BakeTextures, static host => host.BakeTextures),
        Flag(static style => style.Shading.SurfaceColor, new ModeKey(Shading, "SurfaceColorWriting")),
        Inverse(static style => style.Shading.Transparent, static host => host.DisableTransparency),
        Member(static style => style.Shading.Xray, static host => host.XrayAllObjects),
        Host(static style => style.Shading.FadeColor, static host => Fade(host).Color, static (host, value) => Fade(host, (value, Fade(host).Amount))),
        Host(static style => style.Shading.Fade, static host => Fade(host).Amount, static (host, value) => Fade(host, (Fade(host).Color, value))),
        Host(static style => style.Shading.Dither, static host => host.GetDitherTransparencyEffect(), static (host, value) => host.SetDitherTransparencyEffect(in value)),
        Host(static style => style.Shading.HatchStrength, static host => Hatch(host).Strength, static (host, value) => Hatch(host, (value, Hatch(host).Pixels))),
        Host(static style => style.Shading.HatchPixels, static host => Hatch(host).Pixels, static (host, value) => Hatch(host, (Hatch(host).Strength, value))),
        Row(static style => style.Shading.ParallelLines, new ModeKey(Shading, "ShadingEffect"), static text => ModeValue.Number<int>(text).Map(static effect => effect is 1),
            static on => on ? 1 : 0),
        Row(static style => style.Shading.ParallelLinePixels, new ModeKey(Shading, "ParallelLineWidth"), ModeValue.Number<byte>, static value => value),
        Row(static style => style.Shading.ParallelLineSeparation, new ModeKey(Shading, "ParallelLineSeparation"), ModeValue.Number<byte>, static value => value),
        Row(static style => style.Shading.ParallelLineRotation, new ModeKey(Shading, "ParallelLineRotation"), ModeValue.Number<int>, static value => value),
        Limited(static style => style.Front.Source, [ViewportFaceSource.Object, ViewportFaceSource.RenderMaterial, ViewportFaceSource.SingleColor, ViewportFaceSource.CustomMaterial], static field => Host(field,
            static host => (host.UseAssignedObjectMaterial, host.UseCustomObjectMaterial, host.UseCustomObjectColor) switch {
                (true, _, _) => ViewportFaceSource.RenderMaterial,
                (_, true, _) => ViewportFaceSource.CustomMaterial,
                (_, _, true) => ViewportFaceSource.SingleColor,
                _ => ViewportFaceSource.Object,
            },
            static (host, source) => (host.UseAssignedObjectMaterial, host.UseCustomObjectMaterial, host.UseCustomObjectColor) =
                (source is ViewportFaceSource.RenderMaterial, source is ViewportFaceSource.CustomMaterial, source is ViewportFaceSource.SingleColor))),
        Member(static style => style.Front.Color, static host => host.ObjectColor),
        .. Material(static style => style.Front, static host => host.FrontMaterial),
        Pairs(static style => style.Back.Source, static host => host.BackfaceDisplayStyle,
            (ViewportFaceSource.FrontFace, DisplayPipelineAttributes.BackfaceStyle.UseFrontFaceSettings), (ViewportFaceSource.Culled, DisplayPipelineAttributes.BackfaceStyle.CullBackfaces),
            (ViewportFaceSource.Object, DisplayPipelineAttributes.BackfaceStyle.UseObjectColor), (ViewportFaceSource.SingleColor, DisplayPipelineAttributes.BackfaceStyle.SingleColorAllBackfaces),
            (ViewportFaceSource.RenderMaterial, DisplayPipelineAttributes.BackfaceStyle.UseRenderMaterial),
            (ViewportFaceSource.CustomMaterial, DisplayPipelineAttributes.BackfaceStyle.CustomMaterialAllBackfaces)),
        Member(static style => style.Back.Color, static host => host.BackMaterialDiffuseColor),
        .. Material(static style => style.Back, static host => host.BackMaterial),
        Member(static style => style.Visibility.TangentEdges, static host => host.ShowTangentEdges),
        Member(static style => style.Visibility.TangentSeams, static host => host.ShowTangentSeams),
        Member(static style => style.Visibility.FlatFaceIsocurves, static host => host.SurfaceIsoShowForFlatFaces),
        Member(static style => style.Visibility.Lights, static host => host.ShowLights),
        Member(static style => style.Visibility.ClippingPlanes, static host => host.ShowClippingPlanes),
        Member(static style => style.Visibility.Text, static host => host.ShowText),
        Member(static style => style.Visibility.Annotations, static host => host.ShowAnnotations),
        Inverse(static style => style.Visibility.Conduits, static host => host.DisableConduits),
        Inverse(static style => style.Visibility.Highlights, static host => host.IgnoreHighlights),
        Member(static style => style.Visibility.HighlightSurfaces, static host => host.HighlightSurfaces),
        Member(static style => style.Visibility.HighlightMeshes, static host => host.MeshSpecificAttributes.HighlightMeshes),
        Member(static style => style.Visibility.BoundingBoxes, static host => host.BoundingBoxMode),
        Member(static style => style.Visibility.HonorDrawOrder, static host => host.HonorDrawOrder),
        Member(static style => style.Visibility.HorizontalScale, static host => host.ViewSpecificAttributes.HorizontalViewportScale),
        Member(static style => style.Visibility.VerticalScale, static host => host.ViewSpecificAttributes.VerticalViewportScale),

        // --- [LIGHT]

        Member(static style => style.Lighting.Scheme, static host => host.LightingScheme),
        Member(static style => style.Lighting.Enabled, static host => host.ShowLighting),
        Member(static style => style.Lighting.Ambient, static host => host.AmbientLightingColor),
        Member(static style => style.Lighting.LightColors, static host => host.UseLightColor),
        Member(static style => style.Lighting.PerPixel, static host => host.PerPixelLighting),
        Flag(static style => style.Lighting.HiddenLights, new ModeKey(Lighting, "UseHiddenLights")),
        Member(static style => style.Shadows.Visible, static host => host.ShadowsOn),
        Member(static style => style.Shadows.Casting, static host => host.CastShadows),
        Member(static style => style.Shadows.Intensity, static host => host.ShadowIntensity),
        Member(static style => style.Shadows.Color, static host => host.ShadowColor),
        Member(static style => style.Shadows.SoftEdgeQuality, static host => host.ShadowSoftEdgeQuality),
        Member(static style => style.Shadows.SkylightQuality, static host => host.SkylightShadowQuality),
        Member(static style => style.Shadows.Blur, static host => host.ShadowEdgeBlur),
        Member(static style => style.Shadows.ShadowMapSize, static host => host.ShadowMemoryUsage),
        Member(static style => style.Shadows.Bias, static host => host.ShadowBiasX),
        Member(static style => style.Shadows.TransparencyTolerance, static host => host.ShadowTransparencyTolerance),
        Member(static style => style.Shadows.ClippingRadius, static host => host.ShadowClippingRadius),
        Member(static style => style.Shadows.IgnoreClippingPlanes, static host => host.ShadowsIgnoreUserDefinedClippingPlanes),

        // --- [GRID]

        Member(static style => style.Grid.UseDocumentGrid, static host => host.ViewSpecificAttributes.UseDocumentGrid),
        Member(static style => style.Grid.DrawGrid, static host => host.ViewSpecificAttributes.DrawGrid),
        Member(static style => style.Grid.DrawAxes, static host => host.ViewSpecificAttributes.DrawGridAxes),
        Member(static style => style.Grid.DrawZAxis, static host => host.ViewSpecificAttributes.DrawZAxis),
        Member(static style => style.Grid.OnTop, static host => host.ViewSpecificAttributes.ShowGridOnTop),
        Member(static style => style.Grid.Transparent, static host => host.ViewSpecificAttributes.ShowTransparentGrid),
        Member(static style => style.Grid.Transparency, static host => host.GridTransparency),
        Member(static style => style.Grid.Blend, static host => host.ViewSpecificAttributes.BlendGrid),
        Member(static style => style.Grid.Fade, static host => host.ViewSpecificAttributes.GridFade),
        Member(static style => style.Grid.CornerRadius, static host => host.ViewSpecificAttributes.GridCornerRadius),
        Member(static style => style.Grid.BoundaryThickness, static host => host.ViewSpecificAttributes.GridBoundaryThickness),
        Member(static style => style.Grid.DrawPlane, static host => host.ViewSpecificAttributes.DrawTransparentGridPlane),
        Member(static style => style.Grid.PlaneVisibility, static host => host.GridPlaneVisibility),
        Member(static style => style.Grid.PlaneUsesGridColor, static host => host.PlaneUsesGridColor),
        Member(static style => style.Grid.PlaneColor, static host => host.GridPlaneColor),
        Member(static style => style.Grid.PlaneTransparency, static host => host.GridPlaneTransparency),
        Member(static style => style.Grid.DrawWorldAxes, static host => host.ViewSpecificAttributes.DrawWorldAxes),
        Member(static style => style.Grid.WorldAxesSize, static host => host.AxesSizePercentage),
        Member(static style => style.Grid.WorldAxesSource, static host => host.WorldAxesIconColorUsage),
        Member(static style => style.Grid.WorldAxisX, static host => host.ViewSpecificAttributes.WorldAxisColorX),
        Member(static style => style.Grid.WorldAxisY, static host => host.ViewSpecificAttributes.WorldAxisColorY),
        Member(static style => style.Grid.WorldAxisZ, static host => host.ViewSpecificAttributes.WorldAxisColorZ),
        Member(static style => style.Points.Visible, static host => host.ShowPoints),
        Member(static style => style.Points.Style, static host => host.PointStyle),
        Member(static style => style.Points.WeightedStyle, static host => host.WeightedPointStyle),
        Member(static style => style.Points.Radius, static host => host.PointRadius),
        Member(static style => style.Points.ShowClouds, static host => host.ShowPointClouds),
        Member(static style => style.Points.CloudStyle, static host => host.PointCloudStyle),
        Member(static style => style.Points.CloudRadius, static host => host.PointCloudRadius),
        GripStyle(static style => style.Points.CloudGripStyle, new ModeKey(@"Objects\Points", "PCGripStyle")),
        Row(static style => style.Points.CloudGripPixels, new ModeKey(@"Objects\Points", "PCGripSize"), ModeValue.Number<int>, static value => value),
        Member(static style => style.Points.ShowMeshVertices, static host => host.MeshSpecificAttributes.ShowMeshVertices),
        Member(static style => style.Points.MeshVertexPixels, static host => host.MeshVertexSize),
        Member(static style => style.Points.ShowControlPoints, static host => host.ControlPolygonShowPoints),
        GripStyle(static style => style.Points.ControlPointStyle, new ModeKey(Objects, "eCVStyle")),
        Member(static style => style.Points.ControlPointPixels, static host => host.ControlPolygonGripSize),
        Member(static style => style.Points.ShowObjectsWithControlPoints, static host => host.ControlPolygonShowSurface),
        Member(static style => style.Points.HighlightControlPolygon, static host => host.ControlPolygonHighlight),

        // --- [LINES]

        .. Technical(static style => style.Lines.Silhouettes, "TSi", 4, static host => host.ShowSilhouttes),
        .. Technical(static style => style.Lines.TechnicalEdges, "TE", 2, static host => host.ShowEdges),
        .. Technical(static style => style.Lines.Creases, "TC", 8, static host => host.ShowCreases),
        .. Technical(static style => style.Lines.Intersections, "TI", 32, static host => host.ShowIntersections),
        .. Technical(static style => style.Lines.Seams, "TS", 16, static host => host.ShowSeams),
        .. Technical(static style => style.Lines.HiddenLines, "TH", 1, static host => host.ShowHiddenLines),
        Host(static style => style.Lines.SurfaceEdges.Visible, static host => host.ShowSurfaceEdges && host.ShowSurfaceEdge,
            static (host, on) => Edges(host, on, host.ShowSurfaceEdges && host.ShowSurfaceNakedEdge)),
        Pairs(static style => style.Lines.SurfaceEdges.ColorSource, static host => host.SurfaceEdgeColorUsage,
            (ViewportLineSource.Object, DisplayPipelineAttributes.SurfaceEdgeColorUse.ObjectColor), (ViewportLineSource.Isocurve, DisplayPipelineAttributes.SurfaceEdgeColorUse.IsocurveColor),
            (ViewportLineSource.Fixed, DisplayPipelineAttributes.SurfaceEdgeColorUse.SingleColorForAll)),
        Member(static style => style.Lines.SurfaceEdges.Color, static host => host.SurfaceEdgeColor),
        Member(static style => style.Lines.SurfaceEdges.Darkening, static host => host.SurfaceEdgeColorReductionPercent),
        Pairs(static style => style.Lines.SurfaceEdges.WidthSource, static host => host.GetSurfaceEdgeThicknessUsage(), static (host, value) => host.SetSurfaceEdgeThicknessUsage(value),
            [(ViewportLineSource.Object, DisplayPipelineAttributes.SurfaceThicknessUse.ObjectWidth), (ViewportLineSource.Fixed, DisplayPipelineAttributes.SurfaceThicknessUse.Pixels)]),
        Pixels(static style => style.Lines.SurfaceEdges.Pixels, static host => host.SurfaceEdgeThickness),
        Member(static style => style.Lines.SurfaceEdges.ObjectScale, static host => host.SurfaceEdgeThicknessScale),
        Member(static style => style.Lines.SurfaceEdges.ApplyPattern, static host => host.SurfaceEdgeApplyPattern),
        Host(static style => style.Lines.NakedEdges.Visible, static host => host.ShowSurfaceEdges && host.ShowSurfaceNakedEdge,
            static (host, on) => Edges(host, host.ShowSurfaceEdges && host.ShowSurfaceEdge, on)),
        Pairs(static style => style.Lines.NakedEdges.ColorSource, static host => host.SurfaceNakedEdgeColorUsage,
            (ViewportLineSource.SurfaceEdge, DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.UseSurfaceEdgeSettings),
            (ViewportLineSource.Object, DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.ObjectColor),
            (ViewportLineSource.Isocurve, DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.IsoCurveColor),
            (ViewportLineSource.Fixed, DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.SingleColorForAll)),
        Member(static style => style.Lines.NakedEdges.Color, static host => host.SurfaceNakedEdgeColor),
        Member(static style => style.Lines.NakedEdges.Darkening, static host => host.SurfaceNakedEdgeColorReductionPercent),
        Pairs(static style => style.Lines.NakedEdges.WidthSource, static host => host.GetSurfaceNakedEdgeThicknessUsage(), static (host, value) => host.SetSurfaceNakedEdgeThicknessUsage(value), [
            (ViewportLineSource.SurfaceEdge, DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.UseSurfaceEdgeSettings),
            (ViewportLineSource.Object, DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.ObjectWidth),
            (ViewportLineSource.Fixed, DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.Pixels)]),
        Pixels(static style => style.Lines.NakedEdges.Pixels, static host => host.SurfaceNakedEdgeThickness),
        Member(static style => style.Lines.NakedEdges.ObjectScale, static host => host.SurfaceNakedEdgeThicknessScale),
        Member(static style => style.Lines.NakedEdges.ApplyPattern, static host => host.SurfaceNakedEdgeApplyPattern),
        .. Mesh(static style => style.Lines.MeshEdges, static host => host.ShowMeshEdges, static host => host.MeshEdgeColor, static host => host.MeshEdgeColorReduction,
            static host => host.MeshEdgeThickness),
        .. Mesh(static style => style.Lines.NakedMeshEdges, static host => host.ShowMeshNakedEdges, static host => host.MeshNakedEdgeColor, static host => host.MeshNakedEdgeColorReduction,
            static host => host.MeshNakedEdgeThickness),
        .. Mesh(static style => style.Lines.NonmanifoldMeshEdges, static host => host.ShowMeshNonmanifoldEdges, static host => host.MeshNonmanifoldEdgeColor,
            static host => host.MeshNonmanifoldEdgeColorReduction, static host => host.MeshNonmanifoldEdgeThickness),
        Member(static style => style.Lines.MeshWires.Visible, static host => host.MeshSpecificAttributes.ShowMeshWires),
        Limited(static style => style.Lines.MeshWires.ColorSource, [ViewportLineSource.Object, ViewportLineSource.Fixed], static field => Row(field,
            new ModeKey(@"Objects\Meshes", "SingleMeshWireColor"),
            static text => ModeValue.ReadFlag(text).Map(static single => single ? ViewportLineSource.Fixed : ViewportLineSource.Object),
            static source => source is ViewportLineSource.Fixed)),
        Row(static style => style.Lines.MeshWires.Color, new ModeKey(@"Objects\Meshes", "MeshWireColor"), ModeValue.ReadColor, static value => value),
        Pixels(static style => style.Lines.MeshWires.Pixels, static host => host.MeshSpecificAttributes.MeshWireThickness),
        .. SubD(static style => style.Lines.SubDEdges, static host => host.ShowSubDEdges, static host => host.SubDSmoothInteriorEdgeColorUsage, static host => host.SubDSmoothInteriorEdgeColor,
            static host => host.SubDSmoothInteriorColorReduction, static host => host.SubDSmoothInteriorThicknessUsage, static host => host.SubDSmoothInteriorEdgeThickness,
            static host => host.SubDSmoothInteriorThicknessScale, static host => host.SubDSmoothInteriorApplyPattern),
        .. SubD(static style => style.Lines.SubDCreases, static host => host.ShowSubDCreases, static host => host.SubDCreaseInteriorEdgeColorUsage,
            static host => host.SubDCreaseInteriorEdgeColor, static host => host.SubDCreaseInteriorColorReduction, static host => host.SubDCreaseInteriorThicknessUsage,
            static host => host.SubDCreaseInteriorEdgeThickness, static host => host.SubDCreaseInteriorThicknessScale, static host => host.SubDCreaseInteriorApplyPattern),
        .. SubD(static style => style.Lines.SubDBoundaries, static host => host.ShowSubDBoundary, static host => host.SubDBoundaryEdgeColorUsage, static host => host.SubDBoundaryEdgeColor,
            static host => host.SubDBoundaryColorReduction, static host => host.SubDBoundaryThicknessUsage, static host => host.SubDBoundaryEdgeThickness,
            static host => host.SubDBoundaryThicknessScale, static host => host.SubDBoundaryApplyPattern),
        .. SubD(static style => style.Lines.NonmanifoldSubDEdges, static host => host.ShowSubDNonmanifoldEdges, static host => host.SubDNonManifoldEdgeColorUsage,
            static host => host.SubDNonManifoldEdgeColor, static host => host.SubDNonManifoldColorReduction, static host => host.SubDNonManifoldThicknessUsage,
            static host => host.SubDNonManifoldEdgeThickness, static host => host.SubDNonManifoldThicknessScale, static host => host.SubDNonManifoldApplyPattern),
        Member(static style => style.Lines.Curves.Visible, static host => host.ShowCurves),
        Pairs(static style => style.Lines.Curves.ColorSource, static host => host.UseSingleCurveColor, (ViewportLineSource.Object, false), (ViewportLineSource.Fixed, true)),
        Member(static style => style.Lines.Curves.Color, static host => host.CurveColor),
        Pairs(static style => style.Lines.Curves.WidthSource, static host => host.CurveThicknessUsage,
            (ViewportLineSource.Object, DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth), (ViewportLineSource.Fixed, DisplayPipelineAttributes.CurveThicknessUse.Pixels)),
        Pixels(static style => style.Lines.Curves.Pixels, static host => host.CurveThickness),
        Member(static style => style.Lines.Curves.ObjectScale, static host => host.CurveThicknessScale),
        Member(static style => style.Lines.Isocurves.Visible, static host => host.ShowIsoCurves),
        Pairs(static style => style.Lines.Isocurves.ColorSource, static host => host.GetSurfaceIsoColorUsage(), static (host, value) => host.SetSurfaceIsoColorUsage(value), [
            (ViewportLineSource.Object, DisplayPipelineAttributes.SurfaceIsoColorUse.ObjectColor), (ViewportLineSource.Fixed, DisplayPipelineAttributes.SurfaceIsoColorUse.SingleColorForAll),
            (ViewportLineSource.Directions, DisplayPipelineAttributes.SurfaceIsoColorUse.SpecifiedUV)]),
        Member(static style => style.Lines.Isocurves.Color, static host => host.SurfaceIsoUVColor),
        Pairs(static style => style.Lines.Isocurves.WidthSource, static host => host.GetSurfaceIsoThicknessUsage(), static (host, value) => host.SetSurfaceIsoThicknessUsage(value), [
            (ViewportLineSource.Object, DisplayPipelineAttributes.SurfaceIsoThicknessUse.ObjectWidth), (ViewportLineSource.Fixed, DisplayPipelineAttributes.SurfaceIsoThicknessUse.SingleWidthForAllCurves),
            (ViewportLineSource.Directions, DisplayPipelineAttributes.SurfaceIsoThicknessUse.PixelsUV)]),
        Pixels(static style => style.Lines.Isocurves.Pixels, static host => host.SurfaceIsoThickness),
        Member(static style => style.Lines.IsocurvesU.Color, static host => host.SurfaceIsoUColor),
        Pixels(static style => style.Lines.IsocurvesU.Pixels, static host => host.SurfaceIsoUThickness),
        .. Direction(static style => style.Lines.IsocurvesU, static host => host.SurfaceIsoThicknessUScale, static held => held.U, static (held, on) => held with { U = on }),
        Member(static style => style.Lines.IsocurvesV.Color, static host => host.SurfaceIsoVColor),
        Pixels(static style => style.Lines.IsocurvesV.Pixels, static host => host.SurfaceIsoVThickness),
        .. Direction(static style => style.Lines.IsocurvesV, static host => host.SurfaceIsoThicknessVScale, static held => held.V, static (held, on) => held with { V = on }),
        .. Direction(static style => style.Lines.IsocurvesW, static host => host.SurfaceIsoThicknessWScale, static held => held.W, static (held, on) => held with { W = on }),
        Member(static style => style.Lines.ClippingEdges.Visible, static host => host.ShowClippingEdges),
        Pairs(static style => style.Lines.ClippingEdges.ColorSource, static host => host.ClippingEdgeColorUsage,
            (ViewportLineSource.ClippingPlane, DisplayPipelineAttributes.ClippingEdgeColorUse.PlaneColor), (ViewportLineSource.Fixed, DisplayPipelineAttributes.ClippingEdgeColorUse.SolidColor),
            (ViewportLineSource.Object, DisplayPipelineAttributes.ClippingEdgeColorUse.ObjectColor)),
        Member(static style => style.Lines.ClippingEdges.Color, static host => host.ClippingEdgeColor),
        Pixels(static style => style.Lines.ClippingEdges.Pixels, static host => host.ClippingEdgeThickness),
        Member(static style => style.Lines.SubDSymmetry.Visible, static host => host.ShowSubDReflectionPlanePreview),
        Pairs(static style => style.Lines.SubDSymmetry.ColorSource, static host => host.SubDReflectionPlaneColorUsage,
            (ViewportLineSource.Object, DisplayPipelineAttributes.SubDReflectionPlaneColorUse.ObjectColor), (ViewportLineSource.Fixed, DisplayPipelineAttributes.SubDReflectionPlaneColorUse.CustomColor),
            (ViewportLineSource.Fixed, DisplayPipelineAttributes.SubDReflectionPlaneColorUse.SingleColorForAll)),
        Member(static style => style.Lines.SubDSymmetry.Color, static host => host.SubDReflectionPlaneColor),
        Member(static style => style.Lines.SubDSymmetry.Darkening, static host => host.SubDReflectionPlaneColorReduction),
        Member(static style => style.Lines.SubDSymmetryAxis.Visible, static host => host.SubDReflectionPlaneAxisLineOn),
        Member(static style => style.Lines.SubDSymmetryAxis.Color, static host => host.SubDReflectionAxisLineColor),
        Member(static style => style.Lines.SubDSymmetryAxis.Pixels, static host => host.SubDReflectionAxisLineThickness),
        Member(static style => style.Lines.ControlPolygons.Visible, static host => host.ControlPolygonShow),
        Pairs(static style => style.Lines.ControlPolygons.ColorSource, static host => host.ControlPolygonUseFixedSingleColor, (ViewportLineSource.Object, false), (ViewportLineSource.Fixed, true)),
        Member(static style => style.Lines.ControlPolygons.Color, static host => host.ControlPolygonColor),
        Pixels(static style => style.Lines.ControlPolygons.Pixels, static host => host.ControlPolygonWireThickness),
        Inverse(static style => style.Lines.ControlPolygons.ApplyPattern, static host => host.ControlPolygonUseSolidLines),

        // --- [OBJECTS]

        Member(static style => style.ClippingPlanes.UseSectionStyles, static host => host.UseSectionStyles),
        Member(static style => style.ClippingPlanes.ShowFills, static host => host.ShowClippingFills),
        Member(static style => style.ClippingPlanes.FillSource, static host => host.ClippingPlaneFillColorUsage),
        Member(static style => style.ClippingPlanes.Fill, static host => host.ClippingFillColor),
        Member(static style => style.ClippingPlanes.ShadeSelectedPlane, static host => host.ClippingShadeSelectedPlane),
        Member(static style => style.ClippingPlanes.ShadeSource, static host => host.ClippingShadeColorUsage),
        Member(static style => style.ClippingPlanes.Shade, static host => host.ClippingShadeColor),
        Member(static style => style.ClippingPlanes.ShadeTransparency, static host => host.ClippingShadeTransparency),
        Member(static style => style.ClippingPlanes.ClipSelection, static host => host.ClipSelectionHighlight),
        Member(static style => style.LockedObjects.Source, static host => host.LockedObjectUsage),
        Member(static style => style.LockedObjects.Color, static host => host.LockedColor),
        Member(static style => style.LockedObjects.Ghosted, static host => host.GhostLockedObjects),
        Member(static style => style.LockedObjects.Transparency, static host => host.LockedObjectTransparency),
        Member(static style => style.LockedObjects.Behind, static host => host.LockedObjectsDrawBehindOthers),
        Member(static style => style.LockedObjects.IncludeLayers, static host => host.LayersFollowLockUsage),

        // --- [RENDERING]

        Row(static style => style.Rendering.Renderer, new ModeKey(None, "RealtimeDisplayId"), static text => parseGuid(text), static id => id),
        Member(static style => style.Rendering.Passes, static host => host.RealtimeRenderPasses),
        Member(static style => style.Rendering.ProgressBar, static host => host.ShowRealtimeRenderProgressBar),
        Choice(static style => style.Rendering.DynamicRange, new ModeKey(View, "DynamicRangeQuality")),

        // --- [PAINTING]

        Flag(static style => style.Painting.Enabled, new ModeKey(Objects, "StylizeEnabled")),
        Choice(static style => style.Painting.Medium, new ModeKey(Objects, "PaintMedium")),
        Choice(static style => style.Painting.Tone, new ModeKey(Objects, "StylizeTone")),
        Flag(static style => style.Painting.ToneBeforePaint, new ModeKey(Objects, "StylizeToneFirst")),
        Flag(static style => style.Painting.BurnOnly, new ModeKey(Objects, "StylizeBurnOnly")),
        Painted(static style => style.Painting.Details, 1),
        Painted(static style => style.Painting.Outlines, 1 << 1),
        Painted(static style => style.Painting.Coloring, 1 << 2),
        Painted(static style => style.Painting.Bands, 1 << 8),
        Painted(static style => style.Painting.Grayscale, 1 << 9),
        Painted(static style => style.Painting.Tinted, 1 << 10),
        Painted(static style => style.Painting.Paint, 1 << 12),
        Painted(static style => style.Painting.Ink, 1 << 13),
        Painted(static style => style.Painting.Burn, 1 << 14),
        Painted(static style => style.Painting.Comic, 1 << 15),
        .. Controls(static style => style.Painting),
    ];

    private static readonly Seq<Key> s_lines = ViewportLines.Members.Map(static line => line.Under(Property.Keyed(static (ViewportStyle style) => style.Lines))).Strict();

    private static readonly Seq<ModeSetting> s_settings = [
        .. s_stated,
        .. s_lines.Bind(static line => Seq(
                Constant(line, static held => held.Visible, value: true), Constant(line, static held => held.ColorSource, ViewportLineSource.Fixed),
                Constant(line, static held => held.Darkening, 0), Constant(line, static held => held.WidthSource, ViewportLineSource.Fixed)))
            .Filter(static constant => !s_stated.Exists(setting => setting.Field == constant.Field)),
    ];

    // --- [FIELDS]

    private static readonly Seq<Key> s_unstored = [
        Property.Keyed(static (ViewportStyle style) => style.Lighting.Lights), Property.Keyed(static (ViewportStyle style) => style.Background.Renderer),
        Property.Keyed(static (ViewportStyle style) => style.Rendering.SsaoRadiusMultiplier),
        Property.Keyed(static (ViewportStyle style) => style.Rendering.CustomRenderMeshes), Property.Keyed(static (ViewportStyle style) => style.Rendering.PostGamma),
        Property.Keyed(static (ViewportStyle style) => style.Contours),
    ];

    internal static Seq<Property<ViewportStyle>> Fields { get; } = Property.Derived<ViewportStyle>()
        .Filter(static field => s_settings.Exists(setting => !setting.Constant && field.Key.Within(setting.Field)) || s_unstored.Exists(field.Key.Within)).Strict();

    internal static Seq<DomainRule<ViewportStyle>> Domains { get; } = s_settings.Choose(static setting => setting.Choices).Strict();

    internal static Seq<(Key Group, Property<ViewportStyle, Option<bool>> Visible)> Switches { get; } = [
        (Property.Keyed(static (ViewportStyle style) => style.Shadows), Property.Of(static (ViewportStyle style) => style.Shadows.Visible)),
        (Property.Keyed(static (ViewportStyle style) => style.GroundPlane), Property.Of(static (ViewportStyle style) => style.GroundPlane.Visible)),
        .. Seq(Property.Keyed(static (ViewportStyle style) => style.Lines.IsocurvesU), Property.Keyed(static (ViewportStyle style) => style.Lines.IsocurvesV),
            Property.Keyed(static (ViewportStyle style) => style.Lines.IsocurvesW)).Map(static line => (line, Property.Of(static (ViewportStyle style) => style.Lines.Isocurves.Visible))),
        (Property.Keyed(static (ViewportStyle style) => style.Lines.SubDSymmetryAxis), Property.Of(static (ViewportStyle style) => style.Lines.SubDSymmetry.Visible)),
        .. s_lines.Map(static line => (line, Property.Of<ViewportStyle, Option<bool>>(line, Property.Keyed(static (ViewportLineStyle held) => held.Visible)))),
    ];

    internal static Option<PaintingMedium> MediumOf(ViewportPainting painting) {
        ViewportPainting plain = new();
        return painting == plain ? None : s_media.Find(row => !row.Field.Differences(plain, painting).IsEmpty).Map(static row => row.Medium);
    }

    internal static ViewportStyle Unstored(ViewportStyle style)
        => new() {
            Background = new() { Renderer = style.Background.Renderer },
            Lighting = new() { Lights = style.Lighting.Lights },
            Shading = new() {
                FadeColor = style.Shading.FadeColor, Fade = style.Shading.Fade, Dither = style.Shading.Dither, HatchStrength = style.Shading.HatchStrength, HatchPixels = style.Shading.HatchPixels,
            },
            Contours = style.Contours,
            Rendering = style.Rendering with { Renderer = None, DynamicRange = None },
        };

    // --- [MODES]

    internal static ViewportStyle Read(DisplayPipelineAttributes attributes, ModeTable rows, ViewportStyle onto, bool constants = false)
        => s_settings.Filter(setting => setting.Constant == constants).Fold(onto, (style, setting) => setting.Read(style, attributes, rows));

    internal static Fin<HashMap<ModeKey, ModeValue>> Write(DisplayPipelineAttributes attributes, ViewportStyle change)
        => Fault.Unless(change.Changes().Rows.ForAll(static row => s_settings.Exists(setting => row.Key.Within(setting.Field)) || s_unstored.Exists(row.Key.Within)),
                RhinoReason.Unsupported, change)
            .Bind(_ => s_settings.FoldM(s_emptyRows, (rows, setting) => setting.Write(change, attributes).Map(next => ModeValue.Overlaid(rows, next))).As());

    // --- [KINDS]

    private static Expression<Func<TRoot, T>> At<TRoot, TOwner, T>(Expression<Func<TRoot, TOwner>> owner, Expression<Func<TOwner, T>> member)
        => Expression.Lambda<Func<TRoot, T>>(Expression.MakeMemberAccess(owner.Body, ((MemberExpression)member.Body).Member), owner.Parameters);

    private static ModeSetting Of<T>(Property<ViewportStyle, Option<T>> field, Func<DisplayPipelineAttributes, ModeTable, Option<T>> read,
        Func<DisplayPipelineAttributes, T, Fin<HashMap<ModeKey, ModeValue>>> write) where T : notnull
        => new(field.Key,
            (style, attributes, rows) => field.Write.Map(set => set(style, read(attributes, rows)).ThrowIfFail()).IfNone(style),
            (change, attributes) => field.Read(change).Flatten().Map(value => write(attributes, value)).IfNone(s_emptyRows));

    private static ModeSetting Limited<T>(Property<ViewportStyle, Option<T>> field, Seq<T> values, ModeSetting setting) where T : notnull
        => setting with {
            Choices = DomainRule.Of<ViewportStyle, Option<T>>(field.Key, _ => new Domain<Option<T>>.Offered([None, .. values.Map(Some)])),
            Write = (change, attributes) => field.Read(change).Flatten().Filter(value => !values.Exists(allowed => EqualityComparer<T>.Default.Equals(allowed, value))).Match(
                Some: value => Fault.Of(RhinoReason.Unsupported, (field.Key, Value: value)),
                None: () => setting.Write(change, attributes)),
        };

    private static ModeSetting Limited<T>(Expression<Func<ViewportStyle, Option<T>>> field, Seq<T> values, Func<Expression<Func<ViewportStyle, Option<T>>>, ModeSetting> made) where T : notnull
        => Limited(Property.Of(field), values, made(field));

    private static ModeSetting Constant<T>(Key line, Expression<Func<ViewportLineStyle, Option<T>>> member, T value) where T : notnull {
        Property<ViewportStyle, Option<T>> field = Property.Of<ViewportStyle, Option<T>>(line, Property.Keyed(member));
        return Limited(field, [value], Of(field, (_, _) => Some(value), static (_, _) => s_emptyRows)) with { Constant = true };
    }

    // --- [HOST_MEMBERS]

    private static ModeSetting Host<T>(Expression<Func<ViewportStyle, Option<T>>> field, Func<DisplayPipelineAttributes, Option<T>> read, Action<DisplayPipelineAttributes, T> write) where T : notnull
        => Of(Property.Of(field), (attributes, _) => read(attributes), (attributes, value) => {
            write(attributes, value);
            return s_emptyRows;
        });

    private static (Func<DisplayPipelineAttributes, T> Read, Action<DisplayPipelineAttributes, T> Write) Opened<T>(Expression<Func<DisplayPipelineAttributes, T>> member) {
        ParameterExpression value = Expression.Parameter(typeof(T));
        return (member.Compile(preferInterpretation: true),
            Expression.Lambda<Action<DisplayPipelineAttributes, T>>(Expression.Assign(member.Body, value), member.Parameters[0], value).Compile(preferInterpretation: true));
    }

    private static ModeSetting Member<T>(Expression<Func<ViewportStyle, Option<T>>> field, Expression<Func<DisplayPipelineAttributes, T>> member) where T : notnull {
        (Func<DisplayPipelineAttributes, T> read, Action<DisplayPipelineAttributes, T> write) = Opened(member);
        return Host(field, attributes => read(attributes), write);
    }

    private static ModeSetting Inverse(Expression<Func<ViewportStyle, Option<bool>>> field, Expression<Func<DisplayPipelineAttributes, bool>> member) {
        (Func<DisplayPipelineAttributes, bool> read, Action<DisplayPipelineAttributes, bool> write) = Opened(member);
        return Host(field, attributes => !read(attributes), (attributes, value) => write(attributes, !value));
    }

    private static ModeSetting Pixels(Expression<Func<ViewportStyle, Option<float>>> field, Expression<Func<DisplayPipelineAttributes, int>> member) {
        (Func<DisplayPipelineAttributes, int> read, Action<DisplayPipelineAttributes, int> write) = Opened(member);
        return Host(field, attributes => read(attributes), (attributes, value) => write(attributes, PixelCount(value)));
    }

    private static int PixelCount(float width) => width > 0f ? int.Max(1, int.CreateSaturating(float.Round(width, MidpointRounding.AwayFromZero))) : 0;

    private static ModeSetting Pairs<T, THost>(Expression<Func<ViewportStyle, Option<T>>> field, Func<DisplayPipelineAttributes, THost> read, Action<DisplayPipelineAttributes, THost> write,
        Seq<(T Value, THost Host)> pairs) where T : notnull
        => Limited(field, pairs.Map(static pair => pair.Value).Distinct().Strict(), held => Host(held,
            attributes => {
                THost current = read(attributes);
                return pairs.Find(pair => EqualityComparer<THost>.Default.Equals(pair.Host, current)).Map(static pair => pair.Value);
            },
            (attributes, value) => pairs.Find(pair => EqualityComparer<T>.Default.Equals(pair.Value, value)).Iter(pair => write(attributes, pair.Host))));

    private static ModeSetting Pairs<T, THost>(Expression<Func<ViewportStyle, Option<T>>> field, Expression<Func<DisplayPipelineAttributes, THost>> member,
        params Seq<(T Value, THost Host)> pairs) where T : notnull {
        (Func<DisplayPipelineAttributes, THost> read, Action<DisplayPipelineAttributes, THost> write) = Opened(member);
        return Pairs(field, read, write, pairs);
    }

    // --- [ROWS]

    private static ModeSetting Row<T>(Expression<Func<ViewportStyle, Option<T>>> field, ModeKey key, Func<string, Option<T>> read, Func<T, ModeValue> write) where T : notnull
        => Row(Property.Of(field), key, read, write);

    private static ModeSetting Row<T>(Property<ViewportStyle, Option<T>> field, ModeKey key, Func<string, Option<T>> read, Func<T, ModeValue> write) where T : notnull
        => Of(field, (_, rows) => rows.Rows.Find(key).Bind(read), (_, value) => HashMap((key, write(value))));

    private static ModeSetting Flag(Expression<Func<ViewportStyle, Option<bool>>> field, ModeKey key) => Row(field, key, ModeValue.ReadFlag, static on => on);

    private static ModeSetting Choice<T>(Expression<Func<ViewportStyle, Option<T>>> field, ModeKey key) where T : struct, Enum
        => Row(field, key, ModeValue.Choice<T>, static value => Convert.ToInt32(value, CultureInfo.InvariantCulture));

    private static ModeSetting GripStyle(Expression<Func<ViewportStyle, Option<PointStyle>>> field, ModeKey key)
        => Limited(field, s_gripStyles.Map(static row => row.Style).Strict(), held => Row(held, key,
            static text => ModeValue.Number<int>(text).Bind(static stored => s_gripStyles.Find(row => row.Stored == stored)).Map(static row => row.Style),
            static style => s_gripStyles.Find(row => row.Style == style).Map(static row => row.Stored).IfNone(0)));

    private static ModeSetting Bit<T>(Expression<Func<ViewportStyle, Option<T>>> field, ModeKey key, int bit, T on, T off) where T : notnull
        => Row(field, key, text => ModeValue.Number<int>(text).Map(mask => (mask & bit) is 0 ? off : on),
            value => new ModeValue.Bits(EqualityComparer<T>.Default.Equals(value, on) ? bit : 0, bit));

    private static ModeSetting Painted(Expression<Func<ViewportStyle, Option<bool>>> field, int bit) => Bit(field, new ModeKey(Objects, "StylizeStyles"), bit, on: true, off: false);

    private static Seq<ModeSetting> Controls(Expression<Func<ViewportStyle, ViewportPainting>> painting) {
        Property<ViewportStyle, ViewportPainting> owner = Property.Of(painting);
        return Property.Derived<ViewportPainting>().Choose(field => {
            ModeKey key = new(Objects, s_media.Find(row => row.Field.Key == field.Key).Map(static row => row.Entry).IfNone($"Stylize{field.Key.Identifier}"));
            return field switch {
                Property<ViewportPainting, Option<float>> number => Some(Row(number.Under(owner), key, ModeValue.Number<float>, static value => value)),
                Property<ViewportPainting, Option<Color>> color => Some(Row(color.Under(owner), key, ModeValue.ReadColor, static value => value)),
                _ => Option<ModeSetting>.None,
            };
        }).Strict();
    }

    // --- [FACES]

    private static Seq<ModeSetting> Material(Expression<Func<ViewportStyle, ViewportFace>> face, Expression<Func<DisplayPipelineAttributes, DisplayAttributeMaterial>> slot) {
        Func<DisplayPipelineAttributes, DisplayAttributeMaterial> open = slot.Compile(preferInterpretation: true);
        return [
            Member(At(face, static held => held.Diffuse), At(slot, static held => held.Diffuse)),
            Member(At(face, static held => held.Emission), At(slot, static held => held.Emission)),
            Member(At(face, static held => held.Luminosity), At(slot, static held => held.Luminosity)),
            Member(At(face, static held => held.DisableLighting), At(slot, static held => held.DisableLighting)),
            Host(At(face, static held => held.Gloss), host => open(host).Shine / Rhino.DocObjects.Material.MaxShine, (host, value) => open(host).Shine = value * Rhino.DocObjects.Material.MaxShine),
            Member(At(face, static held => held.ShineIntensity), At(slot, static held => held.ShineIntensity)),
            Member(At(face, static held => held.Reflectivity), At(slot, static held => held.Reflectivity)),
            Member(At(face, static held => held.Transparency), At(slot, static held => held.Transparency)),
            Member(At(face, static held => held.IndexOfRefraction), At(slot, static held => held.IndexOfRefraction)),
            Member(At(face, static held => held.FlatShaded), At(slot, static held => held.FlatShaded)),
            Inverse(At(face, static held => held.UseObjectColor), At(slot, static held => held.OverrideObjectColor)),
            Inverse(At(face, static held => held.UseObjectTransparency), At(slot, static held => held.OverrideObjectTransparency)),
            Inverse(At(face, static held => held.UseObjectReflectivity), At(slot, static held => held.OverrideObjectReflectivity)),
        ];
    }

    private static (Color Color, float Amount) Fade(DisplayPipelineAttributes host) {
        host.GetColorFadeEffect(out Color color, out float amount);
        return (color, amount);
    }

    private static void Fade(DisplayPipelineAttributes host, (Color Color, float Amount) fade) => host.SetColorFadeEffect(in fade.Color, in fade.Amount);

    private static (float Strength, float Pixels) Hatch(DisplayPipelineAttributes host) {
        host.GetDiagonalHatchEffect(out float strength, out float pixels);
        return (strength, pixels);
    }

    private static void Hatch(DisplayPipelineAttributes host, (float Strength, float Pixels) hatch) => host.SetDiagonalHatchEffect(in hatch.Strength, in hatch.Pixels);

    // --- [LINES]

    private static Seq<ModeSetting> Technical(Expression<Func<ViewportStyle, ViewportLineStyle>> line, string prefix, int bit, Expression<Func<DisplayPipelineAttributes, bool>> visible) {
        const string Section = @"Objects\Technical";
        return [
            Member(At(line, static held => held.Visible), visible),
            Limited(At(line, static held => held.ColorSource), [ViewportLineSource.Object, ViewportLineSource.Fixed],
                field => Bit(field, new ModeKey(Section, "TechnicalUsageMask"), bit, on: ViewportLineSource.Fixed, off: ViewportLineSource.Object)),
            Row(At(line, static held => held.Color), new ModeKey(Section, $"{prefix}Color"), ModeValue.ReadColor, static value => value),
            Row(At(line, static held => held.Pixels), new ModeKey(Section, $"{prefix}Thickness"), ModeValue.Number<float>, static value => PixelCount(value)),
        ];
    }

    private static void Edges(DisplayPipelineAttributes host, bool edges, bool naked)
        => (host.ShowSurfaceEdge, host.ShowSurfaceNakedEdge, host.ShowSurfaceEdges) = (edges, naked, edges || naked);

    private static Seq<ModeSetting> Mesh(Expression<Func<ViewportStyle, ViewportLineStyle>> line, Expression<Func<DisplayPipelineAttributes, bool>> visible,
        Expression<Func<DisplayPipelineAttributes, Color>> color, Expression<Func<DisplayPipelineAttributes, int>> darkening, Expression<Func<DisplayPipelineAttributes, int>> pixels)
        => [
            Member(At(line, static held => held.Visible), visible),
            Member(At(line, static held => held.Color), color),
            Member(At(line, static held => held.Darkening), darkening),
            Pixels(At(line, static held => held.Pixels), pixels),
        ];

    private static Seq<ModeSetting> SubD(Expression<Func<ViewportStyle, ViewportLineStyle>> line, Expression<Func<DisplayPipelineAttributes, bool>> visible,
        Expression<Func<DisplayPipelineAttributes, DisplayPipelineAttributes.SubDEdgeColorUse>> colorSource, Expression<Func<DisplayPipelineAttributes, Color>> color,
        Expression<Func<DisplayPipelineAttributes, int>> darkening, Expression<Func<DisplayPipelineAttributes, DisplayPipelineAttributes.SubDThicknessUse>> widthSource,
        Expression<Func<DisplayPipelineAttributes, float>> pixels, Expression<Func<DisplayPipelineAttributes, float>> objectScale, Expression<Func<DisplayPipelineAttributes, bool>> pattern)
        => [
            Member(At(line, static held => held.Visible), visible),
            Pairs(At(line, static held => held.ColorSource), colorSource,
                (ViewportLineSource.Object, DisplayPipelineAttributes.SubDEdgeColorUse.ObjectColor), (ViewportLineSource.Fixed, DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll)),
            Member(At(line, static held => held.Color), color),
            Member(At(line, static held => held.Darkening), darkening),
            Pairs(At(line, static held => held.WidthSource), widthSource,
                (ViewportLineSource.Object, DisplayPipelineAttributes.SubDThicknessUse.ObjectWidth), (ViewportLineSource.Fixed, DisplayPipelineAttributes.SubDThicknessUse.Pixels)),
            Member(At(line, static held => held.Pixels), pixels),
            Member(At(line, static held => held.ObjectScale), objectScale),
            Member(At(line, static held => held.ApplyPattern), pattern),
        ];

    private static Seq<ModeSetting> Direction(Expression<Func<ViewportStyle, ViewportLineStyle>> line, Expression<Func<DisplayPipelineAttributes, float>> scale,
        Func<(bool U, bool V, bool W), bool> read, Func<(bool U, bool V, bool W), bool, (bool U, bool V, bool W)> write)
        => [
            Member(At(line, static held => held.ObjectScale), scale),
            Host(At(line, static held => held.ApplyPattern), host => read(IsocurvePatterns(host)), (host, on) => IsocurvePatterns(host, write(IsocurvePatterns(host), on))),
        ];

    private static (bool U, bool V, bool W) IsocurvePatterns(DisplayPipelineAttributes host) {
        host.GetSurfaceIsoApplyPattern(out bool u, out bool v, out bool w);
        return (u, v, w);
    }

    private static void IsocurvePatterns(DisplayPipelineAttributes host, (bool U, bool V, bool W) patterns) => host.SetSurfaceIsoApplyPattern(patterns.U, patterns.V, patterns.W);
}
