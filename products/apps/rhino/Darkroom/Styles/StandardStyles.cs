using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Display.Styles;
using Rasm.RhinoCommon.Documents;
using Rhino.Display;

namespace Darkroom.Styles;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StandardStyles {
    private static readonly ViewportStyle s_presentation = new ViewportStyle()
        .With(ViewportStyle.Grid, new ViewportGrid { UseDocumentGrid = false, DrawGrid = false, DrawAxes = false, DrawZAxis = false, DrawWorldAxes = false })
        .With(ViewportStyle.Scene, new ViewportScene { ClippingPlanes = false, Lights = false, TangentEdges = false, TangentSeams = false, MeshVertices = false })
        .With(ViewportStyle.Lines, new ViewportEdges())
        .With(ViewportStyle.Isocurves, new ViewportIsocurves { Visible = false })
        .With(ViewportStyle.Shadows, new ViewportShadows { ClippedGeometryCasts = false });

    private static readonly ViewportStyle s_flatGamma = new ViewportStyle().With(ViewportStyle.LinearWorkflow, new ViewportWorkflow {
        Source = DisplayPipelineAttributes.LinearWorkflowUsages.Custom,
        Colors = false,
        Textures = false,
        InputGamma = 1f,
        FrameBuffer = false,
        OutputGamma = 1f,
    });

    private static readonly ViewportStyle s_ghostedContext = new ViewportStyle().With(ViewportStyle.LockedObjects, new ViewportLocked {
        Source = DisplayPipelineAttributes.LockedObjectUse.UseObjectAttributes,
        Ghost = true,
        Transparency = 65,
        Behind = true,
        IncludeLayers = true,
    });

    private static readonly ViewportStyle s_honorOrder = Scene(static scene => scene with { HonorDrawOrder = true });

    internal static IO<Seq<VisualStyle>> Read
        => (DisplayModes.Concept.Map(Some)
            | @catch(static error => error.Only(RhinoReason.Missing) || error.Only(RhinoReason.Unsupported),
                static _ => IO.pure(Option<Guid>.None)))
            .Map(static concept => Definitions(concept).Map(static preset => preset.Linked()).Strict());

    private static Color Rgb(int channels) => Color.FromArgb(byte.MaxValue, Color.FromArgb(channels));

    private static VisualStyle Shaded(string name, Color paper, params Seq<ViewportStyle> treatments)
        => Mode(name, DisplayModeDescription.ShadedId, [Background(paper), .. treatments]);

    private static Seq<TechnicalStyle> Linework(Color silhouette, Color edges, Color intersections, params Seq<TechnicalStyle> details)
        => [new(TechnicalLine.Silhouettes, Some(silhouette), 2), new(TechnicalLine.Edges, Some(edges), 1), .. details, new(TechnicalLine.Intersections, Some(intersections), 1)];

    private static Seq<VisualStyle> Definitions(Option<Guid> concept) {
        Color paper = Rgb(0xf8f6f0);
        Color ink = Rgb(0x24282e);
        Color fineInk = Rgb(0x666b71);
        Color coolPaper = Rgb(0xedf3f4);
        Color blueprintInk = Rgb(0xf0f8fc);
        Color blueprintDetail = Rgb(0x9ac5db);
        Color marine = Rgb(0x254d5c);
        Color solarInk = Rgb(0x435e9c);
        Color topologyInk = Rgb(0x647984);
        Color defectInk = Rgb(0xb4523e);
        Color risoBlue = Rgb(0x0000ff);
        Color blushInk = Rgb(0x3b2e2e);
        Color gumEdge = Rgb(0x3a383a);
        ViewportStyle unlit = Lighting(DisplayPipelineAttributes.LightingSchema.None);
        ViewportStyle materials = new ViewportStyle().With(ViewportStyle.Front, new ViewportFace.Assigned());
        Seq<ViewportStyle> shadowless = [Shadows(0, quality: 0, blur: 0d), ShadowGround(visible: false)];
        Seq<ViewportLight> ceramicLights = [
            new(new(-0.53d, -0.58d, -0.62d), Rgb(0xfff0d6), Rgb(0xfff8ed)) { Intensity = 0.78d },
            new(new(0.72d, 0.25d, -0.64d), Rgb(0x93afb3), Color.Black) { Intensity = 0.38d },
            new(new(0.43d, -0.37d, 0.82d), Rgb(0x4f8c9e), Rgb(0xb2ebff)) { Intensity = 0.57d },
        ];
        Seq<TechnicalStyle> drafting = Linework(ink, fineInk, fineInk);
        VisualStyle solar = Shaded("Sun Shadows", Rgb(0xf3f5fb), SurfaceColor(Rgb(0xfffaf0)),
            Curves(Some((solarInk, 1))),
            Shadows(75, quality: 1, blur: 1d, color: Some(solarInk)), ShadowGround(visible: true),
            Lighting(DisplayPipelineAttributes.LightingSchema.SceneLighting, ambient: Some(Rgb(0x8199cb)), lightColors: Some(value: false))) with {
            LinkAmbient = true,
        };
        ViewportStyle conceptLines = concept.IsSome
            ? Lines([
                new(TechnicalLine.Silhouettes, Some(Rgb(0x1e2228)), 2),
                new(TechnicalLine.Creases, Some(Rgb(0x2b3038)), 1),
                new(TechnicalLine.Intersections, Some(Rgb(0x2b3038)), 1),
            ])
            : Edges(Rgb(0x2b3038), width: 1, meshEdges: false);
        ViewportPainting watercolor = new ViewportPainting {
            Enabled = true,
            Medium = PaintingMedium.Watercolor,
        }
            .With(PaintingFeatures.Details, active: true)
            .With(PaintingFeatures.Outlines, active: true)
            .With(PaintingFeatures.Color, active: true)
            .With(PaintingFeatures.Paint, active: true)
            .With(PaintingColor.WCSkyTop, Rgb(0xdce8f2))
            .With(PaintingColor.WCSkyBottom, Rgb(0xf7f3ec))
            .With(PaintingControl.WCPigment, 0.9f)
            .With(PaintingControl.WCWashSteps, 0.75f)
            .With(PaintingControl.WCBleed, 1.1f)
            .With(PaintingControl.WCTexture, 1f)
            .With(PaintingControl.WCPencilLines, 1f)
            .With(PaintingControl.WCLineStrength, 0.85f)
            .With(PaintingControl.WCPaper, 0.55f)
            .With(PaintingControl.WCSplatter, 0.4f)
            .With(PaintingControl.WCDeckle, 0.6f)
            .With(PaintingControl.WCBackground, 2f)
            .With(PaintingControl.WCLooseness, 0.45f);
        return [
            Mode("Architectural Concept", concept.IfNone(DisplayModeDescription.ShadedId),
                Background(Rgb(0xdceaf5), Some(Rgb(0xf5f6f7))),
                materials.With(ViewportStyle.Back, new ViewportFace.MatchFront()),
                new ViewportStyle().With(ViewportStyle.Grid, new ViewportGrid {
                    UseDocumentGrid = false, DrawGrid = true, DrawAxes = true, DrawZAxis = false, DrawWorldAxes = false,
                    Fade = 0.5f, CornerRadius = 0.5f,
                }),
                conceptLines,
                Lighting(DisplayPipelineAttributes.LightingSchema.SceneLighting, perPixel: Some(value: true)),
                new ViewportStyle().With(ViewportStyle.Shadows, new ViewportShadows {
                    Intensity = 45, SkylightQuality = 3, SoftEdgeQuality = 6, Blur = 5d, ClippedGeometryCasts = false,
                }),
                ShadowGround(visible: false),
                SectionStyles(),
                new ViewportStyle().With(ViewportStyle.LinearWorkflow, new ViewportWorkflow {
                    Source = DisplayPipelineAttributes.LinearWorkflowUsages.Custom,
                    Colors = true,
                    Textures = true,
                    InputGamma = 2.2f,
                    FrameBuffer = true,
                    OutputGamma = 2.2f,
                }),
                s_ghostedContext,
                Scene(static scene => scene with { HonorDrawOrder = true, Transparent = true })),
            ShadedStudy("Pale Gum", DisplayModeDescription.RenderedId,
                new ViewportMaterial(Rgb(0xffbfbf)) {
                    Gloss = 0.05d, ShineIntensity = Some(5), Reflectivity = 0.05d, Transparency = 0.35d, IndexOfRefraction = 1.00d,
                },
                Color.White, None,
                new ViewportStyle().With(ViewportStyle.Back, new ViewportFace.MatchFront()),
                Scene(static scene => scene with { Transparent = true, HonorDrawOrder = true }),
                ShadowGround(visible: false),
                Lighting(DisplayPipelineAttributes.LightingSchema.AmbientOcclusion, Some(gumEdge), perPixel: Some(value: true)),
                new ViewportStyle().With(ViewportStyle.Shadows, new ViewportShadows {
                    Intensity = 100, SkylightQuality = 3, SoftEdgeQuality = 4, Blur = 7d, Bias = 22d, TransparencyTolerance = 44,
                    Color = Color.Black, ClippedGeometryCasts = false,
                }),
                ObjectEdge(ViewportLine.Surface, gumEdge),
                ObjectEdge(ViewportLine.NakedSurface, Rgb(0x4d4d4d)),
                LineStroke(ViewportLine.CreaseSubD, gumEdge, 1f),
                LineStroke(ViewportLine.BoundarySubD, gumEdge, 1f),
                new ViewportStyle().With(ViewportStyle.Curves, new ViewportCurve {
                    Visible = true, UseObjectColor = true, WidthSource = DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth, ObjectScale = 1f,
                }),
                SectionStyles()),
            Mode("Duotone Risograph", DisplayModeDescription.RenderedId,
                Background(Color.White),
                SurfaceColor(Color.White).With(ViewportStyle.Back, new ViewportFace.MatchFront()),
                Lighting(DisplayPipelineAttributes.LightingSchema.SceneLighting, ambient: Some(risoBlue), perPixel: Some(value: true)),
                new ViewportStyle().With(ViewportStyle.Shadows, new ViewportShadows {
                    Intensity = 100, SkylightQuality = 2, SoftEdgeQuality = 4, Blur = 0d, Color = risoBlue, ClippedGeometryCasts = false,
                }),
                ShadowGround(visible: false),
                s_flatGamma,
                new ViewportStyle().With(ViewportStyle.Curves, new ViewportCurve {
                    Visible = true, UseObjectColor = false, Color = risoBlue,
                    WidthSource = DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth, ObjectScale = 1f,
                }),
                Section(Some((risoBlue, 2)), Some(risoBlue)),
                s_honorOrder) with { LinkAmbient = true },
            Mode("Blueprint", DisplayModeDescription.TechId,
                Background(Rgb(0x0f263b), Some(Rgb(0x183854))),
                TechnicalDrawing(Some(Rgb(0x15324b)),
                    Linework(blueprintInk, Rgb(0xb5d7e8), blueprintDetail,
                        new TechnicalStyle(TechnicalLine.Creases, Some(Rgb(0x7eb0cc)), 1),
                        new TechnicalStyle(TechnicalLine.Hidden, Some(Rgb(0x3d6885)), 1))),
                new ViewportStyle().With(ViewportStyle.Curves, new ViewportCurve {
                    Visible = true, UseObjectColor = false, Color = Rgb(0xcfe9f5),
                    WidthSource = DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth, ObjectScale = 1f,
                }),
                Section(Some((blueprintInk, 2)), Some(Rgb(0x2d516e))),
                s_flatGamma,
                s_ghostedContext,
                s_honorOrder),
            Mode("Blush Plaster", DisplayModeDescription.RenderedId,
                Background(Rgb(0xffe3dc)),
                SurfaceColor(Rgb(0xf7dada))
                    .With(ViewportStyle.FrontFinish, new ViewportMaterial { Gloss = 0d, ShineIntensity = Some(0), Transparency = 0d })
                    .With(ViewportStyle.Back, new ViewportFace.Solid(Rgb(0xded1d1)))
                    .With(ViewportStyle.BackFinish, new ViewportMaterial { Gloss = 0.20d, Transparency = 0d }),
                Lighting(DisplayPipelineAttributes.LightingSchema.DefaultLighting, ambient: Some(Rgb(0x1a1a1a)), perPixel: Some(value: true)),
                new ViewportStyle().With(ViewportStyle.Shadows, new ViewportShadows {
                    Intensity = 100, SkylightQuality = 4, SoftEdgeQuality = 0, Blur = 2d, Bias = 15d,
                    TransparencyTolerance = 90, ShadowMapSize = 8192, Color = Color.Black, ClippedGeometryCasts = false,
                }),
                ShadowGround(visible: false),
                LineStroke(ViewportLine.Surface, blushInk, 1f),
                LineStroke(ViewportLine.NakedSurface, blushInk, 1f),
                LineStroke(ViewportLine.CreaseSubD, blushInk, 1f),
                LineStroke(ViewportLine.BoundarySubD, blushInk, 1f),
                new ViewportStyle().With(ViewportStyle.Curves, new ViewportCurve {
                    Visible = true, UseObjectColor = false, Color = blushInk,
                    WidthSource = DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth, ObjectScale = 1f,
                }),
                s_flatGamma),
            Mode("Watercolor Wash", DisplayModeDescription.RenderedId,
                Background(Rgb(0xf7f3ec)),
                materials.With(ViewportStyle.Back, new ViewportFace.MatchFront()),
                ShadowGround(visible: false),
                new ViewportStyle().With(ViewportStyle.Shadows, new ViewportShadows {
                    Intensity = 55, SkylightQuality = 3, SoftEdgeQuality = 6, Blur = 6d, Color = Rgb(0x404854), ClippedGeometryCasts = false,
                }),
                new ViewportStyle().With(ViewportStyle.Painting, watercolor)),
            Mode("Shadow Matte", DisplayModeDescription.RenderedId,
                Background(Color.Black),
                SurfaceColor(Color.Black)
                    .With(ViewportStyle.FrontFinish, new ViewportMaterial { Gloss = 0d, ShineIntensity = Some(0), Reflectivity = 0d })
                    .With(ViewportStyle.Back, new ViewportFace.MatchFront()),
                Lighting(DisplayPipelineAttributes.LightingSchema.SceneLighting, ambient: Some(Color.Black)),
                s_flatGamma,
                new ViewportStyle().With(ViewportStyle.Shadows, new ViewportShadows {
                    Visible = true, Casting = true, Color = Color.White, Intensity = 100, Blur = 0d,
                    SoftEdgeQuality = 0, SkylightQuality = 0, ShadowMapSize = 8192, ClippedGeometryCasts = false,
                }),
                ShadowGround(visible: false)),
            ShadedStudy("Chalk Maquette", DisplayModeDescription.AmbientOcclusionId,
                new ViewportMaterial(Rgb(0xfbf3df)) { ShineIntensity = Some(0) },
                Rgb(0xd9d7ce), Some(paper),
                Shadows(47, quality: 10, blur: 10d, color: Some(Rgb(0x555758))), ShadowGround(visible: true)),
            Shaded("Layer Diagram", paper, Curves(), Edges(ink), ObjectColors(), unlit, s_honorOrder),
            Shaded("Section Poché", paper, SurfaceColor(Rgb(0xeee8dc)),
                Edges(fineInk, meshEdges: false),
                Section(fill: Some(ink)),
                Shadows(18, quality: 6, blur: 5d), s_honorOrder),
            solar,
            PaperDrawing("Construction Axon", DisplayModeDescription.TechId, coolPaper, Some(coolPaper),
                drafting.Add(new(TechnicalLine.Hidden, Some(Rgb(0xa5bac4)), 1)), Some((marine, 1))).Styled(s_honorOrder),
            Mode("Ink Elevation", DisplayModeDescription.PenId, Background(paper),
                Section(Some((ink, 2))), s_honorOrder)
                .Styled(TechnicalDrawing(paper, drafting, Some((fineInk, 1)))),
            Mode("Etched Plate", DisplayModeDescription.MonochromeId, [Background(paper), .. shadowless])
                .Styled(TechnicalDrawing(Rgb(0xefe4d0), drafting, Some((fineInk, 1)),
                    DisplayPipelineAttributes.LightingSchema.DefaultLighting)
                    + new ViewportStyle().With(ViewportStyle.ParallelLines, new(1, 5, 23))),
            PaperDrawing("Contour Drawing", DisplayModeDescription.PenId, paper, Some(paper), [new(TechnicalLine.Silhouettes, Some(ink), 3)]).Styled(s_honorOrder),
            Mode("Shaded Ink", DisplayModeDescription.MonochromeId,
                Background(Rgb(0xe7e9e6), Some(Rgb(0xc2c8c7))),
                Shadows(50, quality: 4, blur: 3d, color: Some(ink)), ShadowGround(visible: true))
                .Styled(TechnicalDrawing(Rgb(0xd2d7ce), [
                    new(TechnicalLine.Silhouettes, Some(ink), 3),
                    new(TechnicalLine.Creases, Some(ink), 2),
                ], lighting: DisplayPipelineAttributes.LightingSchema.DefaultLighting)),
            Shaded("Silhouette", paper, SurfaceColor(ink), Section(fill: Some(ink)), unlit, s_honorOrder),
            Mode("Drawing Underlay", DisplayModeDescription.GhostedId,
                Background(Rgb(0xf7faf9)),
                Face(new ViewportMaterial(Rgb(0xaebfc2)) { Transparency = 0.78d }),
                Scene(static scene => scene with { Transparent = true, HonorDrawOrder = true }),
                Curves(), unlit),
            Mode("Structure Through Cladding", DisplayModeDescription.XRayId, Background(coolPaper),
                Face(new ViewportMaterial(Rgb(0xc0d4d8)) { Transparency = 0.64d }),
                Edges(marine), Curves(Some((marine, 2))),
                Scene(static scene => scene with { Xray = true, Transparent = true })),
            Mode("Ghosted Assembly", DisplayModeDescription.GhostedId,
                Background(Rgb(0xe4eaed), Some(Rgb(0xb4c3ce))),
                Edges(fineInk, meshEdges: false), ObjectColors(transparent: true),
                Face(new ViewportMaterial { Transparency = 0.52d, UseObjectColor = true }).With(ViewportStyle.Back, new ViewportFace.MatchFront())),
            Shaded("Dithered Massing", paper, SurfaceColor(Rgb(0x496c66)), Edges(marine, meshEdges: false),
                Scene(static scene => scene with { Transparent = true }).With(ViewportStyle.Dither, 0.57f)),
            Shaded("Faceted Card", Rgb(0xe3eaf0),
                Face(new ViewportMaterial(Rgb(0xe9c79e)) { FlatShaded = true })),
            ShadedStudy("Glazed Ceramic", DisplayModeDescription.ShadedId,
                new ViewportMaterial(Rgb(0x477d79)) {
                    Gloss = 0.44d, ShineIntensity = Some(62), Reflectivity = 0.16d,
                }, Rgb(0xc9d6d7), Some(Rgb(0x7f9ca2)),
                Lighting(DisplayPipelineAttributes.LightingSchema.CustomLighting,
                    ambient: Some(Rgb(0x566567)), perPixel: Some(value: true)))
                .Styled(new ViewportStyle().With(ViewportStyle.Lights, ceramicLights)),
            Mode("Glazing Study", DisplayModeDescription.ShadedId,
                Background(Rgb(0xeef2f2), Some(Rgb(0xaac3ce))),
                Face(new ViewportMaterial(Rgb(0xb3d3dc)) {
                    Gloss = 0.57d, ShineIntensity = 55, Transparency = 0.83d, IndexOfRefraction = 1.44d, Reflectivity = 0.13d,
                }),
                Scene(static scene => scene with { Transparent = true }),
                Edges(Rgb(0x638f9d), meshEdges: false),
                new ViewportStyle().Edited(ViewportStyle.Shadows, static shadows => shadows with { TransparencyTolerance = 0 })),
            Mode("Project Materials", DisplayModeDescription.RenderedId, materials),
            Mode("Material Proof", DisplayModeDescription.RenderedId,
                [Background(Rgb(0xd7d9d9)), .. shadowless, materials,
                Lighting(scheme: DisplayPipelineAttributes.LightingSchema.DefaultLighting, lightColors: Some(value: false))]),
            Shaded("Section Materials", Rgb(0xf9f5ed), SurfaceColor(Rgb(0xe2d8c7)),
                Edges(Rgb(0x938471), meshEdges: false),
                SectionStyles(), s_honorOrder),
            Mode("Open Cutaway", DisplayModeDescription.ShadedId,
                Background(Rgb(0xeaf0ee), Some(Rgb(0xc7d5d2))),
                SurfaceColor(Rgb(0xeeeee3)),
                Edges(Rgb(0x797e71), meshEdges: false),
                Section(Some((marine, 2))),
                Shadows(27, quality: 7, blur: 6d), ShadowGround(visible: true), s_honorOrder),
            Shaded("Backface Review", coolPaper, SurfaceColor(Rgb(0xc0cdd0)), Edges(fineInk),
                new ViewportStyle().With(ViewportStyle.Back, new ViewportFace.Solid(Rgb(0xbe4f47)))),
            Shaded("Mesh Survey", coolPaper,
                Scene(static scene => scene with { VertexColors = true }),
                Edges(new ViewportEdges {
                    Mesh = new ViewportStroke(fineInk, 1),
                    MeshWires = new ViewportStroke(topologyInk, 1),
                    NakedMesh = new ViewportStroke(Rgb(0x327381), 2),
                    NonmanifoldMesh = new ViewportStroke(defectInk, 3),
                })),
            Shaded("Surface Flow", coolPaper, SurfaceColor(Rgb(0xdde5e4)),
                Edges(marine, meshEdges: false),
                Isocurves(Rgb(0x59769a), Rgb(0xb66c47)),
                Scene(static scene => scene with { TangentSeams = true })),
            Shaded("SubD Topology", coolPaper, SurfaceColor(Rgb(0xd5e0e2)),
                Edges(new ViewportEdges {
                    SmoothSubD = new ViewportStroke(topologyInk, 1),
                    CreaseSubD = new ViewportStroke(marine, 2),
                    BoundarySubD = new ViewportStroke(ink, 2),
                    NonmanifoldSubD = new ViewportStroke(defectInk, 3),
                })),
            PaperDrawing("Assembly Ink", DisplayModeDescription.MonochromeId, paper, Some(paper),
                drafting.Map(static line => line with { Thickness = 1 }), authoredCurves: true).Styled(s_honorOrder),
            (solar with { Name = "Daylight Section", LinkAmbient = true }).Styled(SectionStyles(fills: false)
                .Edited(ViewportStyle.Shadows, static shadow => shadow with { ClippedGeometryCasts = true }) + s_honorOrder),
            ShadedStudy("Charcoal Relief", DisplayModeDescription.AmbientOcclusionId,
                new ViewportMaterial(Rgb(0x62676a)) { ShineIntensity = Some(0) },
                Rgb(0x1e2024), Some(Rgb(0x40434a)),
                Shadows(43, quality: 9, blur: 9d, color: Some(Rgb(0x171920))), ShadowGround(visible: true),
                Section(Some((Rgb(0xe5cdb1), 2)), Some(Rgb(0x996c53)))),
        ];
    }

    // --- [LAYERS]

    private static VisualStyle Mode(string name, Guid basis, params Seq<ViewportStyle> layers)
        => new(name, basis, layers.Fold(s_presentation, static (style, layer) => style + layer));

    private static VisualStyle ShadedStudy(string name, Guid basis, ViewportMaterial material, Color top, Option<Color> bottom, params Seq<ViewportStyle> layers)
        => Mode(name, basis, [Background(top, bottom), Face(material), .. layers]);

    private static VisualStyle PaperDrawing(string name, Guid basis, Color paper, Option<Color> face, Seq<TechnicalStyle> lines,
        Option<(Color Color, int Width)> curves = default, bool authoredCurves = false)
        => Mode(name, basis, Background(paper), TechnicalDrawing(face, lines, curves, authoredCurves: authoredCurves));

    private static ViewportStyle TechnicalDrawing(Option<Color> face, Seq<TechnicalStyle> lines, Option<(Color Color, int Width)> curves = default,
        DisplayPipelineAttributes.LightingSchema lighting = DisplayPipelineAttributes.LightingSchema.None, bool authoredCurves = false)
        => new ViewportStyle().With(ViewportStyle.Front, face.Match<ViewportFace>(
                Some: static color => new ViewportFace.Solid(color), None: static () => new ViewportFace.ObjectColor()))
                .With(ViewportStyle.Back, new ViewportFace.MatchFront())
                .With(ViewportStyle.Lighting, new ViewportLighting { Scheme = lighting })
                .With(ViewportStyle.Curves, curves.Map(static stroke => new ViewportCurve(new ViewportStroke(stroke.Color, stroke.Width)))
                    .IfNone(() => authoredCurves ? new ViewportCurve { Visible = true, UseObjectColor = true, WidthSource = DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth }
                        : new ViewportCurve { Visible = false }))
            + Scene(static scene => scene with { Xray = false, Transparent = false, VertexColors = false })
            + (lighting is DisplayPipelineAttributes.LightingSchema.None ? Shadows(0, 0, 0d) + ShadowGround(visible: false) : new ViewportStyle())
            + Lines(lines);

    private static ViewportStyle Lines(Seq<TechnicalStyle> lines)
        => toSeq(TechnicalLine.Items).Fold(new ViewportStyle(),
            (style, line) => style.With(ViewportStyle.Line(line), lines.Find(treatment => treatment.Line == line).Map(static treatment =>
                new ViewportTechnicalLine { Visible = true, Pixels = treatment.Thickness, Color = treatment.Fixed, UseObjectColor = treatment.Fixed.IsNone })
                .IfNone(static () => new ViewportTechnicalLine { Visible = false })));

    private static ViewportStyle Background(Color top, Option<Color> bottom = default)
        => new ViewportStyle().With(ViewportStyle.Background, new ViewportBackground(top, bottom.IfNone(top)));

    private static ViewportStyle Face(ViewportMaterial material)
        => new ViewportStyle().With(ViewportStyle.Front, new ViewportFace.Material(material));

    private static ViewportStyle SurfaceColor(Color color)
        => new ViewportStyle().With(ViewportStyle.Front, new ViewportFace.Solid(color));

    private static ViewportStyle ObjectColors(bool transparent = false)
        => Scene(scene => scene with { Transparent = transparent, VertexColors = false })
            .With(ViewportStyle.Front, new ViewportFace.ObjectColor()).With(ViewportStyle.Back, new ViewportFace.MatchFront());

    private static ViewportStyle Scene(Func<ViewportScene, ViewportScene> change)
        => new ViewportStyle().Edited(ViewportStyle.Scene, change);

    private static ViewportStyle Shadows(int intensity, int quality, double blur, Option<Color> color = default)
        => new ViewportStyle().With(ViewportStyle.Shadows, new ViewportShadows {
            Intensity = intensity, SoftEdgeQuality = quality, Blur = blur, Color = color, ClippedGeometryCasts = false,
        });

    private static ViewportStyle ShadowGround(bool visible)
        => new ViewportStyle().With(ViewportStyle.Ground, new ViewportGround { Visible = visible, ShadowOnly = true, AutomaticAltitude = true });

    private static ViewportStyle Lighting(DisplayPipelineAttributes.LightingSchema scheme, Option<Color> ambient = default,
        Option<bool> lightColors = default, Option<bool> perPixel = default)
        => new ViewportStyle().With(ViewportStyle.Lighting, new ViewportLighting { Scheme = scheme, Ambient = ambient, LightColors = lightColors, PerPixel = perPixel });

    private static ViewportStyle Edges(Color color, int width = 1, bool meshEdges = true)
        => new ViewportStroke(color, width) switch {
            ViewportStroke stroke => Edges(new ViewportEdges { Surface = stroke, NakedSurface = stroke, Mesh = meshEdges ? Some(stroke) : None, CreaseSubD = stroke, BoundarySubD = stroke }),
        };

    private static ViewportStyle Edges(ViewportEdges edges) => new ViewportStyle().With(ViewportStyle.Lines, edges);

    private static ViewportStyle LineStroke(ViewportLine channel, Color color, float pixels)
        => new ViewportStyle().With(ViewportStyle.Line(channel), new ViewportLineStyle {
            Visible = true, Color = color, Pixels = pixels, WidthSource = ViewportLineWidth.Pixels,
        });

    private static ViewportStyle ObjectEdge(ViewportLine channel, Color color)
        => new ViewportStyle().With(ViewportStyle.Line(channel), new ViewportLineStyle {
            Visible = true, Color = color, WidthSource = ViewportLineWidth.Object, ObjectScale = 1f, ApplyPattern = true,
        });

    private static ViewportStyle Curves(Option<(Color Color, int Width)> stroke = default)
        => new ViewportStyle().With(ViewportStyle.Curves, stroke.Map(static value => new ViewportCurve(new ViewportStroke(value.Color, value.Width)))
            .IfNone(static () => new ViewportCurve { Visible = true, UseObjectColor = true, WidthSource = DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth }));

    private static ViewportStyle Isocurves(Color u, Color v)
        => new ViewportStyle().With(ViewportStyle.Isocurves, new ViewportIsocurves { Visible = true, Planar = false, ColorU = u, ColorV = v, PixelsU = 1, PixelsV = 1 });

    private static ViewportStyle Section(Option<(Color Color, int Pixels)> edge = default, Option<Color> fill = default)
        => new ViewportStyle().With(ViewportStyle.Section, new ViewportSection {
            FromObjects = false, DrawEdges = edge.IsSome, DrawFill = fill.IsSome,
            Edge = edge.Map(static stroke => new ViewportStroke(stroke.Color, stroke.Pixels)), Fill = fill,
        });

    private static ViewportStyle SectionStyles(bool edges = true, bool fills = true)
        => new ViewportStyle().With(ViewportStyle.Section, new ViewportSection { FromObjects = true, DrawEdges = edges, DrawFill = fills });
}
