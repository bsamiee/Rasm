using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Linq.Expressions;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rhino.Display;
using Rhino.DocObjects;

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
    private sealed record LineFields(Key Line) {
        internal Property<ViewportStyle, Option<bool>> Visible => At(static line => line.Visible);
        internal Property<ViewportStyle, Option<ViewportLineSource>> ColorSource => At(static line => line.ColorSource);
        internal Property<ViewportStyle, Option<Color>> Color => At(static line => line.Color);
        internal Property<ViewportStyle, Option<int>> Darkening => At(static line => line.Darkening);
        internal Property<ViewportStyle, Option<ViewportLineSource>> WidthSource => At(static line => line.WidthSource);
        internal Property<ViewportStyle, Option<float>> Pixels => At(static line => line.Pixels);
        internal Property<ViewportStyle, Option<float>> ObjectScale => At(static line => line.ObjectScale);
        internal Property<ViewportStyle, Option<bool>> ApplyPattern => At(static line => line.ApplyPattern);

        private Property<ViewportStyle, Option<T>> At<T>(Expression<Func<ViewportLineStyle, Option<T>>> member) where T : notnull
            => Property.Of<ViewportStyle, Option<T>>(new Key.Path([Line, Property.Keyed(member)]).Segments);
    }

    private const string View = "View settings";
    private const string Shading = "Shading";
    private const string Lighting = "Lighting";
    private const string Objects = "Objects";

    private static readonly HashMap<ModeKey, ModeValue> s_unrowed = HashMap<ModeKey, ModeValue>();

    private static readonly Seq<(PointStyle Style, int Stored)> s_gripStyles = [
        (PointStyle.ControlPoint, 100), (PointStyle.ActivePoint, 101), (PointStyle.RoundControlPoint, 102), (PointStyle.RoundActivePoint, 103), (PointStyle.DiamondControlPoint, 104),
        (PointStyle.VariableDot, 50), (PointStyle.RoundDot, 51), (PointStyle.Diamond, 52), (PointStyle.Triangle, 2), (PointStyle.Heart, 3), (PointStyle.Chevron, 4),
        (PointStyle.Clover, 5), (PointStyle.Tag, 6), (PointStyle.X, 7), (PointStyle.Asterisk, 8), (PointStyle.Pin, 9), (PointStyle.ArrowTail, 10), (PointStyle.ArrowTip, 11),
    ];

    // --- [TABLE]

    private static readonly Seq<ModeSetting> s_settings = [
        // --- [BACKGROUND]

        new(new Key.Named(nameof(ViewportStyle.Background)),
            static (style, attributes, _) => style with { Background = ViewportBackground.Read(attributes) },
            static (change, attributes) => {
                change.Background.Apply(attributes);
                return s_unrowed;
            }),
        Row(static style => style.Background.Picture, new ModeKey(View, "BackgroundBitmap"), static text => Optional(text).Filter(static path => path.Length > 0),
            static path => new ModeValue.Packaged(path)),

        // --- [FACES]

        Limited(Property.Of(static (ViewportStyle style) => style.Front.Source), [ViewportFaceSource.Object, ViewportFaceSource.Assigned, ViewportFaceSource.Solid, ViewportFaceSource.Material], static field => Host(field,
            static host => (host.UseAssignedObjectMaterial, host.UseCustomObjectMaterial, host.UseCustomObjectColor) switch {
                (true, _, _) => ViewportFaceSource.Assigned,
                (_, true, _) => ViewportFaceSource.Material,
                (_, _, true) => ViewportFaceSource.Solid,
                _ => ViewportFaceSource.Object,
            },
            static (host, source) => (host.UseAssignedObjectMaterial, host.UseCustomObjectMaterial, host.UseCustomObjectColor) =
                (source is ViewportFaceSource.Assigned, source is ViewportFaceSource.Material, source is ViewportFaceSource.Solid))),
        Member(static style => style.Front.Color, static host => host.ObjectColor),
        Pairs(static style => style.Back.Source, static host => host.BackfaceDisplayStyle,
            (ViewportFaceSource.MatchFront, DisplayPipelineAttributes.BackfaceStyle.UseFrontFaceSettings), (ViewportFaceSource.Culled, DisplayPipelineAttributes.BackfaceStyle.CullBackfaces),
            (ViewportFaceSource.Object, DisplayPipelineAttributes.BackfaceStyle.UseObjectColor), (ViewportFaceSource.Solid, DisplayPipelineAttributes.BackfaceStyle.SingleColorAllBackfaces),
            (ViewportFaceSource.Assigned, DisplayPipelineAttributes.BackfaceStyle.UseRenderMaterial),
            (ViewportFaceSource.Material, DisplayPipelineAttributes.BackfaceStyle.CustomMaterialAllBackfaces)),
        Member(static style => style.Back.Color, static host => host.BackMaterialDiffuseColor),
        .. Material(static style => style.Front.Material, static host => host.FrontMaterial),
        .. Material(static style => style.Back.Material, static host => host.BackMaterial),

        // --- [LIGHTING]

        Member(static style => style.Lighting.Scheme, static host => host.LightingScheme),
        Member(static style => style.Lighting.Enabled, static host => host.ShowLighting),
        Member(static style => style.Lighting.Ambient, static host => host.AmbientLightingColor),
        Member(static style => style.Lighting.LightColors, static host => host.UseLightColor),
        Member(static style => style.Lighting.PerPixel, static host => host.PerPixelLighting),
        Flag(static style => style.Lighting.HiddenLights, new ModeKey(Lighting, "UseHiddenLights")),
        Member(static style => style.Shadows.Visible, static host => host.ShadowsOn),
        Member(static style => style.Shadows.Casting, static host => host.CastShadows),
        Member(static style => style.Shadows.Intensity, static host => host.ShadowIntensity),
        Member(static style => style.Shadows.SoftEdgeQuality, static host => host.ShadowSoftEdgeQuality),
        Member(static style => style.Shadows.SkylightQuality, static host => host.SkylightShadowQuality),
        Member(static style => style.Shadows.Blur, static host => host.ShadowEdgeBlur),
        Member(static style => style.Shadows.Color, static host => host.ShadowColor),
        Member(static style => style.Shadows.ClippedGeometryCasts, static host => host.ShadowsIgnoreUserDefinedClippingPlanes),
        Member(static style => style.Shadows.TransparencyTolerance, static host => host.ShadowTransparencyTolerance),
        Member(static style => style.Shadows.ShadowMapSize, static host => host.ShadowMemoryUsage),
        Member(static style => style.Shadows.Bias, static host => host.ShadowBiasX),
        Member(static style => style.Shadows.ClippingRadius, static host => host.ShadowClippingRadius),
        Member(static style => style.Ground.Source, static host => host.GroundPlaneUsage),
        Member(static style => style.Ground.Visible, static host => host.CustomGroundPlaneOn),
        Member(static style => style.Ground.ShadowOnly, static host => host.CustomGroundPlaneShadowOnly),
        Member(static style => style.Ground.AutomaticAltitude, static host => host.CustomGroundPlaneAutomaticAltitude),
        Member(static style => style.Ground.Altitude, static host => host.CustomGroundPlaneAltitude),

        // --- [COLOR]

        Member(static style => style.Workflow.Source, static host => host.LinearWorkflowUsage),
        Member(static style => style.Workflow.Colors, static host => host.PreProcessColors),
        Member(static style => style.Workflow.Textures, static host => host.PreProcessTextures),
        Member(static style => style.Workflow.InputGamma, static host => host.PreProcessGamma),
        Member(static style => style.Workflow.FrameBuffer, static host => host.PostProcessFrameBuffer),
        Member(static style => style.Workflow.OutputGamma, static host => host.PostProcessGamma),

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
        Pairs(Property.Of(static (ViewportStyle style) => style.Lines.SurfaceEdges.WidthSource), static host => host.GetSurfaceEdgeThicknessUsage(),
            static (host, value) => host.SetSurfaceEdgeThicknessUsage(value),
            [(ViewportLineSource.Object, DisplayPipelineAttributes.SurfaceThicknessUse.ObjectWidth), (ViewportLineSource.Fixed, DisplayPipelineAttributes.SurfaceThicknessUse.Pixels)]),
        Pixels(Property.Of(static (ViewportStyle style) => style.Lines.SurfaceEdges.Pixels), static host => host.SurfaceEdgeThickness),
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
        Pairs(Property.Of(static (ViewportStyle style) => style.Lines.NakedEdges.WidthSource), static host => host.GetSurfaceNakedEdgeThicknessUsage(),
            static (host, value) => host.SetSurfaceNakedEdgeThicknessUsage(value), [
                (ViewportLineSource.SurfaceEdge, DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.UseSurfaceEdgeSettings),
                (ViewportLineSource.Object, DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.ObjectWidth),
                (ViewportLineSource.Fixed, DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.Pixels)]),
        Pixels(Property.Of(static (ViewportStyle style) => style.Lines.NakedEdges.Pixels), static host => host.SurfaceNakedEdgeThickness),
        Member(static style => style.Lines.NakedEdges.ObjectScale, static host => host.SurfaceNakedEdgeThicknessScale),
        Member(static style => style.Lines.NakedEdges.ApplyPattern, static host => host.SurfaceNakedEdgeApplyPattern),
        .. Mesh(static style => style.Lines.MeshEdges, static host => host.ShowMeshEdges, static host => host.MeshEdgeColor, static host => host.MeshEdgeColorReduction,
            static host => host.MeshEdgeThickness),
        .. Mesh(static style => style.Lines.NakedMeshEdges, static host => host.ShowMeshNakedEdges, static host => host.MeshNakedEdgeColor, static host => host.MeshNakedEdgeColorReduction,
            static host => host.MeshNakedEdgeThickness),
        .. Mesh(static style => style.Lines.NonmanifoldMeshEdges, static host => host.ShowMeshNonmanifoldEdges, static host => host.MeshNonmanifoldEdgeColor,
            static host => host.MeshNonmanifoldEdgeColorReduction, static host => host.MeshNonmanifoldEdgeThickness),
        Member(static style => style.Lines.MeshWires.Visible, static host => host.MeshSpecificAttributes.ShowMeshWires),
        Limited(Property.Of(static (ViewportStyle style) => style.Lines.MeshWires.ColorSource), [ViewportLineSource.Object, ViewportLineSource.Fixed], static field => Row(field,
            new ModeKey(@"Objects\Meshes", "SingleMeshWireColor"),
            static text => ModeValue.ReadFlag(text).Map(static single => single ? ViewportLineSource.Fixed : ViewportLineSource.Object),
            static source => source is ViewportLineSource.Fixed)),
        Row(static style => style.Lines.MeshWires.Color, new ModeKey(@"Objects\Meshes", "MeshWireColor"), ModeValue.ReadColor, static value => value),
        Pixels(Property.Of(static (ViewportStyle style) => style.Lines.MeshWires.Pixels), static host => host.MeshSpecificAttributes.MeshWireThickness),
        Only(Property.Of(static (ViewportStyle style) => style.Lines.MeshWires.Darkening), 0),
        Only(Property.Of(static (ViewportStyle style) => style.Lines.MeshWires.WidthSource), ViewportLineSource.Fixed),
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
        Pixels(Property.Of(static (ViewportStyle style) => style.Lines.Curves.Pixels), static host => host.CurveThickness),
        Member(static style => style.Lines.Curves.ObjectScale, static host => host.CurveThicknessScale),
        Only(Property.Of(static (ViewportStyle style) => style.Lines.Curves.Darkening), 0),

        // --- [SURFACES]

        Member(static style => style.Isocurves.Visible, static host => host.ShowIsoCurves),
        Member(static style => style.Isocurves.Planar, static host => host.SurfaceIsoShowForFlatFaces),
        Host(static style => style.Isocurves.ColorSource, static host => host.GetSurfaceIsoColorUsage(), static (host, value) => host.SetSurfaceIsoColorUsage(value)),
        Member(static style => style.Isocurves.Color, static host => host.SurfaceIsoUVColor),
        Member(static style => style.Isocurves.ColorU, static host => host.SurfaceIsoUColor),
        Member(static style => style.Isocurves.ColorV, static host => host.SurfaceIsoVColor),
        Host(static style => style.Isocurves.WidthSource, static host => host.GetSurfaceIsoThicknessUsage(), static (host, value) => host.SetSurfaceIsoThicknessUsage(value)),
        Member(static style => style.Isocurves.Pixels, static host => host.SurfaceIsoThickness),
        Member(static style => style.Isocurves.PixelsU, static host => host.SurfaceIsoUThickness),
        Member(static style => style.Isocurves.PixelsV, static host => host.SurfaceIsoVThickness),
        Member(static style => style.Isocurves.ScaleU, static host => host.SurfaceIsoThicknessUScale),
        Member(static style => style.Isocurves.ScaleV, static host => host.SurfaceIsoThicknessVScale),
        Member(static style => style.Isocurves.ScaleW, static host => host.SurfaceIsoThicknessWScale),
        Host(static style => style.Isocurves.PatternU, static host => IsocurvePatterns(host).U, static (host, on) => IsocurvePatterns(host, IsocurvePatterns(host) with { U = on })),
        Host(static style => style.Isocurves.PatternV, static host => IsocurvePatterns(host).V, static (host, on) => IsocurvePatterns(host, IsocurvePatterns(host) with { V = on })),
        Host(static style => style.Isocurves.PatternW, static host => IsocurvePatterns(host).W, static (host, on) => IsocurvePatterns(host, IsocurvePatterns(host) with { W = on })),
        Member(static style => style.SubDReflection.Visible, static host => host.ShowSubDReflectionPlanePreview),
        Member(static style => style.SubDReflection.ColorSource, static host => host.SubDReflectionPlaneColorUsage),
        Member(static style => style.SubDReflection.Color, static host => host.SubDReflectionPlaneColor),
        Member(static style => style.SubDReflection.Darkening, static host => host.SubDReflectionPlaneColorReduction),
        Member(static style => style.SubDReflection.DrawAxis, static host => host.SubDReflectionPlaneAxisLineOn),
        Member(static style => style.SubDReflection.AxisColor, static host => host.SubDReflectionAxisLineColor),
        Member(static style => style.SubDReflection.AxisPixels, static host => host.SubDReflectionAxisLineThickness),

        // --- [POINTS]

        Member(static style => style.Points.Visible, static host => host.ShowPoints),
        Member(static style => style.Points.Style, static host => host.PointStyle),
        Member(static style => style.Points.WeightedStyle, static host => host.WeightedPointStyle),
        Member(static style => style.Points.Radius, static host => host.PointRadius),
        Member(static style => style.Points.ShowClouds, static host => host.ShowPointClouds),
        Member(static style => style.Points.CloudStyle, static host => host.PointCloudStyle),
        Member(static style => style.Points.CloudRadius, static host => host.PointCloudRadius),
        GripStyle(static style => style.Points.CloudGripStyle, new ModeKey(@"Objects\Points", "PCGripStyle")),
        Whole(static style => style.Points.CloudGripPixels, new ModeKey(@"Objects\Points", "PCGripSize")),
        Member(static style => style.Points.ShowMeshVertices, static host => host.MeshSpecificAttributes.ShowMeshVertices),
        Member(static style => style.Points.MeshVertexPixels, static host => host.MeshVertexSize),
        Member(static style => style.ControlPolygons.Visible, static host => host.ControlPolygonShow),
        Member(static style => style.ControlPolygons.Highlight, static host => host.ControlPolygonHighlight),
        Member(static style => style.ControlPolygons.SolidLines, static host => host.ControlPolygonUseSolidLines),
        Member(static style => style.ControlPolygons.Pixels, static host => host.ControlPolygonWireThickness),
        Member(static style => style.ControlPolygons.SingleColor, static host => host.ControlPolygonUseFixedSingleColor),
        Member(static style => style.ControlPolygons.Color, static host => host.ControlPolygonColor),
        Member(static style => style.ControlPolygons.ShowPoints, static host => host.ControlPolygonShowPoints),
        GripStyle(static style => style.ControlPolygons.PointStyle, new ModeKey(Objects, "eCVStyle")),
        Member(static style => style.ControlPolygons.PointPixels, static host => host.ControlPolygonGripSize),
        Member(static style => style.ControlPolygons.ShowObjects, static host => host.ControlPolygonShowSurface),

        // --- [SECTIONS]

        Member(static style => style.Section.FromObjects, static host => host.UseSectionStyles),
        Member(static style => style.Section.DrawEdges, static host => host.ShowClippingEdges),
        Member(static style => style.Section.DrawFill, static host => host.ShowClippingFills),
        Member(static style => style.Section.ClipSelection, static host => host.ClipSelectionHighlight),
        Member(static style => style.Section.ShadeSelectedPlane, static host => host.ClippingShadeSelectedPlane),
        Member(static style => style.Section.EdgeSource, static host => host.ClippingEdgeColorUsage),
        Member(static style => style.Section.FillSource, static host => host.ClippingPlaneFillColorUsage),
        Member(static style => style.Section.ShadeSource, static host => host.ClippingShadeColorUsage),
        Member(static style => style.Section.EdgeColor, static host => host.ClippingEdgeColor),
        Member(static style => style.Section.EdgePixels, static host => host.ClippingEdgeThickness),
        Member(static style => style.Section.Fill, static host => host.ClippingFillColor),
        Member(static style => style.Section.Shade, static host => host.ClippingShadeColor),
        Member(static style => style.Section.ShadeTransparency, static host => host.ClippingShadeTransparency),

        // --- [OBJECTS]

        Member(static style => style.Locked.Source, static host => host.LockedObjectUsage),
        Member(static style => style.Locked.Color, static host => host.LockedColor),
        Member(static style => style.Locked.Ghost, static host => host.GhostLockedObjects),
        Member(static style => style.Locked.Transparency, static host => host.LockedObjectTransparency),
        Member(static style => style.Locked.Behind, static host => host.LockedObjectsDrawBehindOthers),
        Member(static style => style.Locked.IncludeLayers, static host => host.LayersFollowLockUsage),
        Member(static style => style.Scene.Shaded, static host => host.ShadingEnabled),
        Member(static style => style.Scene.VertexColors, static host => host.ShadeVertexColors),
        Flag(static style => style.Scene.Decals, new ModeKey(Shading, "ShowDecals")),
        Member(static style => style.Scene.BakeTextures, static host => host.BakeTextures),
        Host(static style => style.Scene.Transparent, static host => !host.DisableTransparency, static (host, on) => host.DisableTransparency = !on),
        Member(static style => style.Scene.Xray, static host => host.XrayAllObjects),
        Member(static style => style.Scene.HonorDrawOrder, static host => host.HonorDrawOrder),
        Member(static style => style.Scene.TangentEdges, static host => host.ShowTangentEdges),
        Member(static style => style.Scene.TangentSeams, static host => host.ShowTangentSeams),
        Member(static style => style.Scene.Lights, static host => host.ShowLights),
        Member(static style => style.Scene.ClippingPlanes, static host => host.ShowClippingPlanes),
        Member(static style => style.Scene.Text, static host => host.ShowText),
        Member(static style => style.Scene.Annotations, static host => host.ShowAnnotations),
        Host(static style => style.Scene.Conduits, static host => !host.DisableConduits, static (host, on) => host.DisableConduits = !on),
        Host(static style => style.Scene.Highlights, static host => !host.IgnoreHighlights, static (host, on) => host.IgnoreHighlights = !on),
        Member(static style => style.Scene.HighlightSurfaces, static host => host.HighlightSurfaces),
        Member(static style => style.Scene.HighlightMeshes, static host => host.MeshSpecificAttributes.HighlightMeshes),
        Member(static style => style.Scene.BoundingBoxes, static host => host.BoundingBoxMode),
        Member(static style => style.Scene.HorizontalScale, static host => host.ViewSpecificAttributes.HorizontalViewportScale),
        Member(static style => style.Scene.VerticalScale, static host => host.ViewSpecificAttributes.VerticalViewportScale),

        // --- [RENDERING]

        Row(static style => style.Rendering.Renderer, new ModeKey(None, "RealtimeDisplayId"), static text => parseGuid(text), static id => id),
        Member(static style => style.Rendering.Passes, static host => host.RealtimeRenderPasses),
        Member(static style => style.Rendering.ProgressBar, static host => host.ShowRealtimeRenderProgressBar),
        Choice(static style => style.Rendering.DynamicRange, new ModeKey(View, "DynamicRangeQuality")),
        Flag(static style => style.Rendering.SurfaceColor, new ModeKey(Shading, "SurfaceColorWriting")),
        new(new Key.Named(nameof(ViewportStyle.Effects)),
            static (style, attributes, _) => style with { Effects = ViewportEffects.Read(attributes) },
            static (change, attributes) => {
                change.Effects.Apply(attributes);
                return s_unrowed;
            }),
        Row(static style => style.ParallelLines.Enabled, new ModeKey(Shading, "ShadingEffect"), static text => ModeValue.Number<int>(text).Map(static effect => effect is 1),
            static on => on ? 1 : 0),
        Row(static style => style.ParallelLines.Pixels, new ModeKey(Shading, "ParallelLineWidth"), ModeValue.Number<byte>, static value => (int)value),
        Row(static style => style.ParallelLines.Separation, new ModeKey(Shading, "ParallelLineSeparation"), ModeValue.Number<byte>, static value => (int)value),
        Whole(static style => style.ParallelLines.RotationDegrees, new ModeKey(Shading, "ParallelLineRotation")),

        // --- [PAINTING]

        Flag(static style => style.Painting.Enabled, new ModeKey(Objects, "StylizeEnabled")),
        Choice(static style => style.Painting.Medium, new ModeKey(Objects, "PaintMedium")),
        Choice(static style => style.Painting.Tone, new ModeKey(Objects, "StylizeTone")),
        Flag(static style => style.Painting.ToneBeforePaint, new ModeKey(Objects, "StylizeToneFirst")),
        Flag(static style => style.Painting.BurnOnly, new ModeKey(Objects, "StylizeBurnOnly")),
        Painted(static style => style.Painting.Details, 1),
        Painted(static style => style.Painting.Outlines, 1 << 1),
        Painted(static style => style.Painting.Color, 1 << 2),
        Painted(static style => style.Painting.Bands, 1 << 8),
        Painted(static style => style.Painting.Grayscale, 1 << 9),
        Painted(static style => style.Painting.Tinted, 1 << 10),
        Painted(static style => style.Painting.Paint, 1 << 12),
        Painted(static style => style.Painting.Ink, 1 << 13),
        Painted(static style => style.Painting.Burn, 1 << 14),
        Painted(static style => style.Painting.Comic, 1 << 15),
        .. Controls(static style => style.Painting.Treatment, "Stylize"),
        .. Controls(static style => style.Painting.Watercolor, "WC"),
        .. Controls(static style => style.Painting.Oil, nameof(ViewportPainting.Oil)),
        .. Controls(static style => style.Painting.Charcoal, nameof(ViewportPainting.Charcoal)),
        .. Controls(static style => style.Painting.Pastel, nameof(ViewportPainting.Pastel)),
    ];

    // --- [FIELDS]

    private static readonly Seq<Key> s_unstored = [
        Property.Keyed(static (ViewportStyle style) => style.Lighting.Lights), Property.Keyed(static (ViewportStyle style) => style.Rendering.SsaoRadiusMultiplier),
        Property.Keyed(static (ViewportStyle style) => style.Rendering.CustomRenderMeshes), Property.Keyed(static (ViewportStyle style) => style.Rendering.PostGamma),
        Property.Keyed(static (ViewportStyle style) => style.Contours),
    ];

    internal static Seq<Property<ViewportStyle>> Fields { get; } = Property.Derived<ViewportStyle>()
        .Filter(static field => s_settings.Exists(setting => !setting.Constant && field.Key.Within(setting.Field)) || s_unstored.Exists(field.Key.Within)).Strict();

    internal static Seq<DomainRule<ViewportStyle>> Domains { get; } = s_settings.Choose(static setting => setting.Choices).Strict();

    internal static Seq<(Key Group, Property<ViewportStyle, Option<bool>> Visible)> Switches { get; } = [
        (Property.Keyed(static (ViewportStyle style) => style.Shadows), Property.Of(static (ViewportStyle style) => style.Shadows.Visible)),
        (Property.Keyed(static (ViewportStyle style) => style.Ground), Property.Of(static (ViewportStyle style) => style.Ground.Visible)),
        (Property.Keyed(static (ViewportStyle style) => style.Isocurves), Property.Of(static (ViewportStyle style) => style.Isocurves.Visible)),
        (Property.Keyed(static (ViewportStyle style) => style.SubDReflection), Property.Of(static (ViewportStyle style) => style.SubDReflection.Visible)),
        (Property.Keyed(static (ViewportStyle style) => style.ControlPolygons), Property.Of(static (ViewportStyle style) => style.ControlPolygons.Visible)),
        .. ViewportLines.Members.Map(static line => line.Under(Property.Keyed(static (ViewportStyle style) => style.Lines))).Map(static line => (line, new LineFields(line).Visible)),
    ];

    internal static ViewportStyle Unstored(ViewportStyle style)
        => new() {
            Lighting = new() { Lights = style.Lighting.Lights },
            Effects = style.Effects,
            Contours = style.Contours,
            Rendering = new() {
                Passes = style.Rendering.Passes, ProgressBar = style.Rendering.ProgressBar, SsaoRadiusMultiplier = style.Rendering.SsaoRadiusMultiplier,
                CustomRenderMeshes = style.Rendering.CustomRenderMeshes, PostGamma = style.Rendering.PostGamma,
            },
        };

    // --- [MODES]

    internal static ViewportStyle Read(DisplayPipelineAttributes attributes, ModeTable rows, ViewportStyle onto, bool constants = false)
        => s_settings.Filter(setting => setting.Constant == constants).Fold(onto, (style, setting) => setting.Read(style, attributes, rows));

    internal static Fin<HashMap<ModeKey, ModeValue>> Write(DisplayPipelineAttributes attributes, ViewportStyle change)
        => from placed in Fault.Unless(change.Changes().Rows.ForAll(static row => s_settings.Exists(setting => row.Key.Within(setting.Field)) || s_unstored.Exists(row.Key.Within)),
               RhinoReason.Unsupported, change)
           from rows in s_settings.FoldM(s_unrowed, (rows, setting) => setting.Write(change, attributes).Map(next => ModeValue.Overlaid(rows, next))).As()
           select rows;

    // --- [KINDS]

    private static ModeSetting Of<T>(Property<ViewportStyle, Option<T>> field, Func<DisplayPipelineAttributes, ModeTable, Option<T>> read,
        Func<DisplayPipelineAttributes, T, Fin<HashMap<ModeKey, ModeValue>>> write) where T : notnull
        => new(field.Key,
            (style, attributes, rows) => field.Write.Map(set => set(style, read(attributes, rows)).ThrowIfFail()).IfNone(style),
            (change, attributes) => field.Read(change).Flatten().Map(value => write(attributes, value)).IfNone(s_unrowed));

    private static ModeSetting Limited<T>(Property<ViewportStyle, Option<T>> field, Seq<T> values, Func<Property<ViewportStyle, Option<T>>, ModeSetting> made) where T : notnull {
        ModeSetting setting = made(field);
        return setting with {
            Choices = DomainRule.Of<ViewportStyle, Option<T>>(field.Key, _ => new Domain<Option<T>>.Offered([None, .. values.Map(Some)])),
            Write = (change, attributes) => field.Read(change).Flatten().Filter(value => !values.Exists(allowed => EqualityComparer<T>.Default.Equals(allowed, value))).Match<Fin<HashMap<ModeKey, ModeValue>>>(
                Some: value => Fault.Of(RhinoReason.Unsupported, (field.Key, Value: value)),
                None: () => setting.Write(change, attributes)),
        };
    }

    private static ModeSetting Only<T>(Property<ViewportStyle, Option<T>> field, T value) where T : notnull
        => Limited(field, [value], held => Of(held, (_, _) => Some(value), static (_, _) => s_unrowed)) with { Constant = true };

    // --- [HOST_MEMBERS]

    private static ModeSetting Host<T>(Property<ViewportStyle, Option<T>> field, Func<DisplayPipelineAttributes, Option<T>> read, Action<DisplayPipelineAttributes, T> write) where T : notnull
        => Of(field, (attributes, _) => read(attributes), (attributes, value) => {
            write(attributes, value);
            return s_unrowed;
        });

    private static ModeSetting Host<T>(Expression<Func<ViewportStyle, Option<T>>> field, Func<DisplayPipelineAttributes, Option<T>> read, Action<DisplayPipelineAttributes, T> write) where T : notnull
        => Host(Property.Of(field), read, write);

    private static (Func<DisplayPipelineAttributes, T> Read, Action<DisplayPipelineAttributes, T> Write) Opened<T>(Expression<Func<DisplayPipelineAttributes, T>> member) {
        ParameterExpression value = Expression.Parameter(typeof(T));
        return (member.Compile(preferInterpretation: true),
            Expression.Lambda<Action<DisplayPipelineAttributes, T>>(Expression.Assign(member.Body, value), member.Parameters[0], value).Compile(preferInterpretation: true));
    }

    private static ModeSetting Member<T>(Property<ViewportStyle, Option<T>> field, Expression<Func<DisplayPipelineAttributes, T>> member) where T : notnull {
        (Func<DisplayPipelineAttributes, T> read, Action<DisplayPipelineAttributes, T> write) = Opened(member);
        return Host(field, attributes => read(attributes), write);
    }

    private static ModeSetting Member<T>(Expression<Func<ViewportStyle, Option<T>>> field, Expression<Func<DisplayPipelineAttributes, T>> member) where T : notnull
        => Member(Property.Of(field), member);

    private static ModeSetting Pairs<T, THost>(Property<ViewportStyle, Option<T>> field, Func<DisplayPipelineAttributes, THost> read, Action<DisplayPipelineAttributes, THost> write,
        Seq<(T Value, THost Host)> pairs) where T : notnull
        => Limited(field, pairs.Map(static pair => pair.Value).Strict(), held => Host(held,
            attributes => pairs.Find(pair => EqualityComparer<THost>.Default.Equals(pair.Host, read(attributes))).Map(static pair => pair.Value),
            (attributes, value) => pairs.Find(pair => EqualityComparer<T>.Default.Equals(pair.Value, value)).Iter(pair => write(attributes, pair.Host))));

    private static ModeSetting Pairs<T, THost>(Property<ViewportStyle, Option<T>> field, Expression<Func<DisplayPipelineAttributes, THost>> member,
        params Seq<(T Value, THost Host)> pairs) where T : notnull {
        (Func<DisplayPipelineAttributes, THost> read, Action<DisplayPipelineAttributes, THost> write) = Opened(member);
        return Pairs(field, read, write, pairs);
    }

    private static ModeSetting Pairs<T, THost>(Expression<Func<ViewportStyle, Option<T>>> field, Expression<Func<DisplayPipelineAttributes, THost>> member,
        params Seq<(T Value, THost Host)> pairs) where T : notnull
        => Pairs(Property.Of(field), member, pairs);

    // --- [ROWS]

    private static ModeSetting Row<T>(Property<ViewportStyle, Option<T>> field, ModeKey key, Func<string, Option<T>> read, Func<T, ModeValue> write) where T : notnull
        => Of(field, (_, rows) => rows.Rows.Find(key).Bind(read), (_, value) => HashMap((key, write(value))));

    private static ModeSetting Row<T>(Expression<Func<ViewportStyle, Option<T>>> field, ModeKey key, Func<string, Option<T>> read, Func<T, ModeValue> write) where T : notnull
        => Row(Property.Of(field), key, read, write);

    private static ModeSetting Flag(Expression<Func<ViewportStyle, Option<bool>>> field, ModeKey key) => Row(field, key, ModeValue.ReadFlag, static on => on);

    private static ModeSetting Whole(Expression<Func<ViewportStyle, Option<int>>> field, ModeKey key) => Row(field, key, ModeValue.Number<int>, static value => value);

    private static ModeSetting Choice<T>(Expression<Func<ViewportStyle, Option<T>>> field, ModeKey key) where T : struct, Enum
        => Row(field, key, ModeValue.Choice<T>, static value => Convert.ToInt32(value, CultureInfo.InvariantCulture));

    private static ModeSetting GripStyle(Expression<Func<ViewportStyle, Option<PointStyle>>> field, ModeKey key)
        => Limited(Property.Of(field), s_gripStyles.Map(static row => row.Style).Strict(), held => Row(held, key,
            static text => ModeValue.Number<int>(text).Bind(static stored => s_gripStyles.Find(row => row.Stored == stored)).Map(static row => row.Style),
            static style => s_gripStyles.Find(row => row.Style == style).Map(static row => row.Stored).IfNone(0)));

    private static ModeSetting Bit<T>(Property<ViewportStyle, Option<T>> field, ModeKey key, int bit, T on, T off) where T : notnull
        => Row(field, key, text => ModeValue.Number<int>(text).Map(mask => (mask & bit) is 0 ? off : on),
            value => new ModeValue.Bits(EqualityComparer<T>.Default.Equals(value, on) ? bit : 0, bit));

    private static ModeSetting Painted(Expression<Func<ViewportStyle, Option<bool>>> field, int bit) => Bit(Property.Of(field), new ModeKey(Objects, "StylizeStyles"), bit, on: true, off: false);

    private static Seq<ModeSetting> Controls<T>(Expression<Func<ViewportStyle, T>> group, string prefix) where T : notnull {
        Key owner = Property.Keyed(group);
        return Property.Derived<T>().Choose(field => {
            (Seq<Key> path, ModeKey key) = (new Key.Path([owner, field.Key]).Segments, new ModeKey(Objects, $"{prefix}{field.Key.Identifier}"));
            return field switch {
                Property<T, Option<float>> => Some(Row(Property.Of<ViewportStyle, Option<float>>(path), key, ModeValue.Number<float>, static value => value)),
                Property<T, Option<Color>> => Some(Row(Property.Of<ViewportStyle, Option<Color>>(path), key, ModeValue.ReadColor, static value => value)),
                _ => Option<ModeSetting>.None,
            };
        }).Strict();
    }

    // --- [MATERIALS]

    private static Seq<ModeSetting> Material(Expression<Func<ViewportStyle, ViewportMaterial>> face, Func<DisplayPipelineAttributes, DisplayAttributeMaterial> slot) {
        Key owner = Property.Keyed(face);
        return [
            At(static material => material.Diffuse, static held => held.Diffuse, static (held, value) => held.Diffuse = value),
            At(static material => material.Emission, static held => held.Emission, static (held, value) => held.Emission = value),
            At(static material => material.Luminosity, static held => held.Luminosity, static (held, value) => held.Luminosity = value),
            At(static material => material.DisableLighting, static held => held.DisableLighting, static (held, value) => held.DisableLighting = value),
            At(static material => material.Gloss, static held => held.Shine / Rhino.DocObjects.Material.MaxShine, static (held, value) => held.Shine = value * Rhino.DocObjects.Material.MaxShine),
            At(static material => material.ShineIntensity, static held => held.ShineIntensity, static (held, value) => held.ShineIntensity = value),
            At(static material => material.Reflectivity, static held => held.Reflectivity, static (held, value) => held.Reflectivity = value),
            At(static material => material.Transparency, static held => held.Transparency, static (held, value) => held.Transparency = value),
            At(static material => material.IndexOfRefraction, static held => held.IndexOfRefraction, static (held, value) => held.IndexOfRefraction = value),
            At(static material => material.FlatShaded, static held => held.FlatShaded, static (held, value) => held.FlatShaded = value),
            At(static material => material.UseObjectColor, static held => !held.OverrideObjectColor, static (held, value) => held.OverrideObjectColor = !value),
            At(static material => material.UseObjectTransparency, static held => !held.OverrideObjectTransparency, static (held, value) => held.OverrideObjectTransparency = !value),
            At(static material => material.UseObjectReflectivity, static held => !held.OverrideObjectReflectivity, static (held, value) => held.OverrideObjectReflectivity = !value),
        ];

        ModeSetting At<T>(Expression<Func<ViewportMaterial, Option<T>>> member, Func<DisplayAttributeMaterial, T> read, Action<DisplayAttributeMaterial, T> write) where T : notnull
            => Host(Property.Of<ViewportStyle, Option<T>>(new Key.Path([owner, Property.Keyed(member)]).Segments), attributes => read(slot(attributes)),
                (attributes, value) => write(slot(attributes), value));
    }

    // --- [LINES]

    private static int PixelCount(float width) => width > 0f ? int.Max(1, int.CreateSaturating(float.Round(width, MidpointRounding.AwayFromZero))) : 0;

    private static ModeSetting Pixels(Property<ViewportStyle, Option<float>> field, Expression<Func<DisplayPipelineAttributes, int>> member) {
        (Func<DisplayPipelineAttributes, int> read, Action<DisplayPipelineAttributes, int> write) = Opened(member);
        return Host(field, attributes => (float)read(attributes), (attributes, value) => write(attributes, PixelCount(value)));
    }

    private static Seq<ModeSetting> Technical(Expression<Func<ViewportStyle, ViewportLineStyle>> line, string prefix, int bit, Expression<Func<DisplayPipelineAttributes, bool>> visible) {
        const string Section = @"Objects\Technical";
        LineFields fields = new(Property.Keyed(line));
        return [
            Member(fields.Visible, visible),
            Limited(fields.ColorSource, [ViewportLineSource.Object, ViewportLineSource.Fixed],
                field => Bit(field, new ModeKey(Section, "TechnicalUsageMask"), bit, on: ViewportLineSource.Fixed, off: ViewportLineSource.Object)),
            Row(fields.Color, new ModeKey(Section, $"{prefix}Color"), ModeValue.ReadColor, static value => value),
            Row(fields.Pixels, new ModeKey(Section, $"{prefix}Thickness"), ModeValue.Number<float>, static value => PixelCount(value)),
            Only(fields.Darkening, 0),
            Only(fields.WidthSource, ViewportLineSource.Fixed),
        ];
    }

    private static void Edges(DisplayPipelineAttributes host, bool edges, bool naked)
        => (host.ShowSurfaceEdge, host.ShowSurfaceNakedEdge, host.ShowSurfaceEdges) = (edges, naked, edges || naked);

    private static Seq<ModeSetting> Mesh(Expression<Func<ViewportStyle, ViewportLineStyle>> line, Expression<Func<DisplayPipelineAttributes, bool>> visible,
        Expression<Func<DisplayPipelineAttributes, Color>> color, Expression<Func<DisplayPipelineAttributes, int>> darkening, Expression<Func<DisplayPipelineAttributes, int>> pixels) {
        LineFields fields = new(Property.Keyed(line));
        return [
            Member(fields.Visible, visible), Member(fields.Color, color), Member(fields.Darkening, darkening), Pixels(fields.Pixels, pixels),
            Only(fields.ColorSource, ViewportLineSource.Fixed), Only(fields.WidthSource, ViewportLineSource.Fixed),
        ];
    }

    private static Seq<ModeSetting> SubD(Expression<Func<ViewportStyle, ViewportLineStyle>> line, Expression<Func<DisplayPipelineAttributes, bool>> visible,
        Expression<Func<DisplayPipelineAttributes, DisplayPipelineAttributes.SubDEdgeColorUse>> colorSource, Expression<Func<DisplayPipelineAttributes, Color>> color,
        Expression<Func<DisplayPipelineAttributes, int>> darkening, Expression<Func<DisplayPipelineAttributes, DisplayPipelineAttributes.SubDThicknessUse>> widthSource,
        Expression<Func<DisplayPipelineAttributes, float>> pixels, Expression<Func<DisplayPipelineAttributes, float>> objectScale, Expression<Func<DisplayPipelineAttributes, bool>> pattern) {
        LineFields fields = new(Property.Keyed(line));
        return [
            Member(fields.Visible, visible),
            Pairs(fields.ColorSource, colorSource,
                (ViewportLineSource.Object, DisplayPipelineAttributes.SubDEdgeColorUse.ObjectColor), (ViewportLineSource.Fixed, DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll)),
            Member(fields.Color, color),
            Member(fields.Darkening, darkening),
            Pairs(fields.WidthSource, widthSource,
                (ViewportLineSource.Object, DisplayPipelineAttributes.SubDThicknessUse.ObjectWidth), (ViewportLineSource.Fixed, DisplayPipelineAttributes.SubDThicknessUse.Pixels)),
            Member(fields.Pixels, pixels),
            Member(fields.ObjectScale, objectScale),
            Member(fields.ApplyPattern, pattern),
        ];
    }

    private static (bool U, bool V, bool W) IsocurvePatterns(DisplayPipelineAttributes host) {
        host.GetSurfaceIsoApplyPattern(out bool u, out bool v, out bool w);
        return (u, v, w);
    }

    private static void IsocurvePatterns(DisplayPipelineAttributes host, (bool U, bool V, bool W) patterns) => host.SetSurfaceIsoApplyPattern(patterns.U, patterns.V, patterns.W);
}
