using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rhino.Display;

namespace Darkroom.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record VisualStyle(string Name, Guid Basis, ViewportStyle Style) {
    public Option<Guid> Identity { get; init; }
    public Option<DisplayModeBasis> Inheritance { get; init; }
    public bool LinkAmbient { get; init; }

    internal DisplayModeDefinition Mode => new(Name, Basis) { Basis = Inheritance, Style = Style, Identity = Identity, InMenu = Identity.IsSome };

    // --- [READING]

    internal IO<ViewportStyle> Whole => DisplayModes.Preview(Mode, ViewportStyle.Read);

    internal static IO<VisualStyle> Registered(Guid id, string name)
        => DisplayModes.Style(id).Map(style => new VisualStyle(name, id, style) { Inheritance = Some(DisplayModeBasis.Registered) });

    // --- [STYLING]

    internal VisualStyle Styled(ViewportStyle style) => this with { Style = Style + style };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StandardStyles {
    private static readonly ViewportLineStyle s_hidden = new() { Visible = false };

    private static readonly ViewportLines s_noEdges = new() {
        SurfaceEdges = s_hidden, NakedEdges = s_hidden, MeshEdges = s_hidden, NakedMeshEdges = s_hidden, NonmanifoldMeshEdges = s_hidden, MeshWires = s_hidden,
        SubDEdges = s_hidden, SubDCreases = s_hidden, SubDBoundaries = s_hidden, NonmanifoldSubDEdges = s_hidden,
    };

    private static readonly ViewportLines s_noDrawing = new() {
        Silhouettes = s_hidden, TechnicalEdges = s_hidden, Creases = s_hidden, Intersections = s_hidden, Seams = s_hidden, HiddenLines = s_hidden,
    };

    private static readonly ViewportStyle s_presentation = new() {
        Grid = new() { UseDocumentGrid = false, DrawGrid = false, DrawAxes = false, DrawZAxis = false, DrawWorldAxes = false },
        Scene = new() { ClippingPlanes = false, Lights = false, TangentEdges = false, TangentSeams = false },
        Points = new() { ShowMeshVertices = false },
        Lines = s_noEdges,
        Isocurves = new() { Visible = false },
        Shadows = new() { ClippedGeometryCasts = false },
    };

    private static readonly ViewportStyle s_matchedBack = new() { Back = new() { Source = ViewportFaceSource.MatchFront } };

    private static readonly ViewportStyle s_flatGamma = new() {
        Workflow = new() {
            Source = DisplayPipelineAttributes.LinearWorkflowUsages.Custom,
            Colors = false,
            Textures = false,
            InputGamma = 1f,
            FrameBuffer = false,
            OutputGamma = 1f,
        }
    };

    private static readonly ViewportStyle s_ghostedContext = new() {
        Locked = new() {
            Source = DisplayPipelineAttributes.LockedObjectUse.UseObjectAttributes,
            Ghost = true,
            Transparency = 65,
            Behind = true,
            IncludeLayers = true,
        }
    };

    private static readonly ViewportStyle s_honorOrder = Scene(new() { HonorDrawOrder = true });

    internal static IO<Seq<VisualStyle>> Read
        => (DisplayModes.Concept.Map(Some)
            | @catch(static error => error.Only(RhinoReason.Missing) || error.Only(RhinoReason.Unsupported),
                static _ => IO.pure(Option<Guid>.None)))
            .Map(static concept => Definitions(concept).Strict());

    private static Color Rgb(int channels) => Color.FromArgb(byte.MaxValue, Color.FromArgb(channels));

    private static VisualStyle Shaded(string name, Color paper, params Seq<ViewportStyle> treatments)
        => Mode(name, DisplayModeDescription.ShadedId, [Background(paper), .. treatments]);

    private static ViewportLines Linework(Color silhouette, Color edges, Color intersections)
        => new() { Silhouettes = ViewportLineStyle.Of(silhouette, 2f), TechnicalEdges = ViewportLineStyle.Of(edges, 1f), Intersections = ViewportLineStyle.Of(intersections, 1f) };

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
        ViewportStyle materials = new() { Front = new() { Source = ViewportFaceSource.Assigned } };
        Seq<ViewportStyle> shadowless = [Shadows(0, quality: 0, blur: 0d), ShadowGround(visible: false)];
        Seq<ViewportLight> ceramicLights = [
            new(new(-0.53d, -0.58d, -0.62d), Rgb(0xfff0d6), Rgb(0xfff8ed)) { Intensity = 0.78d },
            new(new(0.72d, 0.25d, -0.64d), Rgb(0x93afb3), Color.Black) { Intensity = 0.38d },
            new(new(0.43d, -0.37d, 0.82d), Rgb(0x4f8c9e), Rgb(0xb2ebff)) { Intensity = 0.57d },
        ];
        ViewportLines drafting = Linework(ink, fineInk, fineInk);
        VisualStyle solar = Shaded("Sun Shadows", Rgb(0xf3f5fb), SurfaceColor(Rgb(0xfffaf0)),
            Curves(Some((solarInk, 1))),
            Shadows(75, quality: 1, blur: 1d, color: Some(solarInk)), ShadowGround(visible: true),
            Lighting(DisplayPipelineAttributes.LightingSchema.SceneLighting, ambient: Some(Rgb(0x8199cb)), lightColors: Some(value: false))) with {
            LinkAmbient = true,
        };
        ViewportStyle conceptLines = concept.IsSome
            ? Lines(new() {
                Silhouettes = ViewportLineStyle.Of(Rgb(0x1e2228), 2f),
                Creases = ViewportLineStyle.Of(Rgb(0x2b3038), 1f),
                Intersections = ViewportLineStyle.Of(Rgb(0x2b3038), 1f),
            })
            : Edges(Rgb(0x2b3038), width: 1, meshEdges: false);
        ViewportPainting watercolor = new() {
            Enabled = true, Medium = PaintingMedium.Watercolor, Details = true, Outlines = true, Color = true, Paint = true,
            Watercolor = new() {
                SkyTop = Rgb(0xdce8f2), SkyBottom = Rgb(0xf7f3ec), Pigment = 0.9f, WashSteps = 0.75f, Bleed = 1.1f, Texture = 1f, PencilLines = 1f,
                LineStrength = 0.85f, Paper = 0.55f, Splatter = 0.4f, Deckle = 0.6f, Background = 2f, Looseness = 0.45f,
            },
        };
        return [
            Mode("Architectural Concept", concept.IfNone(DisplayModeDescription.ShadedId),
                Background(Rgb(0xdceaf5), Some(Rgb(0xf5f6f7))),
                materials + s_matchedBack,
                new ViewportStyle { Grid = new() {
                    UseDocumentGrid = false, DrawGrid = true, DrawAxes = true, DrawZAxis = false, DrawWorldAxes = false,
                    Fade = 0.5f, CornerRadius = 0.5f,
                } },
                conceptLines,
                Lighting(DisplayPipelineAttributes.LightingSchema.SceneLighting, perPixel: Some(value: true)),
                new ViewportStyle { Shadows = new() {
                    Intensity = 45, SkylightQuality = 3, SoftEdgeQuality = 6, Blur = 5d, ClippedGeometryCasts = false,
                } },
                ShadowGround(visible: false),
                SectionStyles(),
                new ViewportStyle { Workflow = new() {
                    Source = DisplayPipelineAttributes.LinearWorkflowUsages.Custom,
                    Colors = true,
                    Textures = true,
                    InputGamma = 2.2f,
                    FrameBuffer = true,
                    OutputGamma = 2.2f,
                } },
                s_ghostedContext,
                Scene(new() { HonorDrawOrder = true, Transparent = true })),
            ShadedStudy("Pale Gum", DisplayModeDescription.RenderedId,
                new ViewportMaterial {
                    Diffuse = Rgb(0xffbfbf), Gloss = 0.05d, ShineIntensity = Some(5), Reflectivity = 0.05d, Transparency = 0.35d, IndexOfRefraction = 1.00d,
                },
                Color.White, None,
                s_matchedBack,
                Scene(new() { Transparent = true, HonorDrawOrder = true }),
                ShadowGround(visible: false),
                Lighting(DisplayPipelineAttributes.LightingSchema.AmbientOcclusion, Some(gumEdge), perPixel: Some(value: true)),
                new ViewportStyle { Shadows = new() {
                    Intensity = 100, SkylightQuality = 3, SoftEdgeQuality = 4, Blur = 7d, Bias = 22d, TransparencyTolerance = 44,
                    Color = Color.Black, ClippedGeometryCasts = false,
                } },
                new ViewportStyle { Lines = new() { SurfaceEdges = ObjectEdge(gumEdge) } },
                new ViewportStyle { Lines = new() { NakedEdges = ObjectEdge(Rgb(0x4d4d4d)) } },
                new ViewportStyle { Lines = new() { SubDCreases = ViewportLineStyle.Of(gumEdge, 1f), SubDBoundaries = ViewportLineStyle.Of(gumEdge, 1f) } },
                new ViewportStyle { Lines = new() { Curves = new() {
                    Visible = true, ColorSource = ViewportLineSource.Object, WidthSource = ViewportLineSource.Object, ObjectScale = 1f,
                } } },
                SectionStyles()),
            Mode("Duotone Risograph", DisplayModeDescription.RenderedId,
                Background(Color.White),
                SurfaceColor(Color.White) + s_matchedBack,
                Lighting(DisplayPipelineAttributes.LightingSchema.SceneLighting, ambient: Some(risoBlue), perPixel: Some(value: true)),
                new ViewportStyle { Shadows = new() {
                    Intensity = 100, SkylightQuality = 2, SoftEdgeQuality = 4, Blur = 0d, Color = risoBlue, ClippedGeometryCasts = false,
                } },
                ShadowGround(visible: false),
                s_flatGamma,
                new ViewportStyle { Lines = new() { Curves = new() {
                    Visible = true, Color = risoBlue,
                    WidthSource = ViewportLineSource.Object, ObjectScale = 1f,
                } } },
                Section(Some((risoBlue, 2)), Some(risoBlue)),
                s_honorOrder) with { LinkAmbient = true },
            Mode("Blueprint", DisplayModeDescription.TechId,
                Background(Rgb(0x0f263b), Some(Rgb(0x183854))),
                TechnicalDrawing(Some(Rgb(0x15324b)),
                    Linework(blueprintInk, Rgb(0xb5d7e8), blueprintDetail) with {
                        Creases = ViewportLineStyle.Of(Rgb(0x7eb0cc), 1f), HiddenLines = ViewportLineStyle.Of(Rgb(0x3d6885), 1f),
                    }),
                new ViewportStyle { Lines = new() { Curves = new() {
                    Visible = true, Color = Rgb(0xcfe9f5),
                    WidthSource = ViewportLineSource.Object, ObjectScale = 1f,
                } } },
                Section(Some((blueprintInk, 2)), Some(Rgb(0x2d516e))),
                s_flatGamma,
                s_ghostedContext,
                s_honorOrder),
            Mode("Blush Plaster", DisplayModeDescription.RenderedId,
                Background(Rgb(0xffe3dc)),
                new ViewportStyle {
                    Front = new() { Color = Rgb(0xf7dada), Material = new() { Gloss = 0d, ShineIntensity = 0, Transparency = 0d } },
                    Back = new() { Color = Rgb(0xded1d1), Material = new() { Gloss = 0.20d, Transparency = 0d } },
                },
                Lighting(DisplayPipelineAttributes.LightingSchema.DefaultLighting, ambient: Some(Rgb(0x1a1a1a)), perPixel: Some(value: true)),
                new ViewportStyle { Shadows = new() {
                    Intensity = 100, SkylightQuality = 4, SoftEdgeQuality = 0, Blur = 2d, Bias = 15d,
                    TransparencyTolerance = 90, ShadowMapSize = 8192, Color = Color.Black, ClippedGeometryCasts = false,
                } },
                ShadowGround(visible: false),
                Edges(blushInk, meshEdges: false),
                new ViewportStyle { Lines = new() { Curves = new() {
                    Visible = true, Color = blushInk,
                    WidthSource = ViewportLineSource.Object, ObjectScale = 1f,
                } } },
                s_flatGamma),
            Mode("Watercolor Wash", DisplayModeDescription.RenderedId,
                Background(Rgb(0xf7f3ec)),
                materials + s_matchedBack,
                ShadowGround(visible: false),
                new ViewportStyle { Shadows = new() {
                    Intensity = 55, SkylightQuality = 3, SoftEdgeQuality = 6, Blur = 6d, Color = Rgb(0x404854), ClippedGeometryCasts = false,
                } },
                new ViewportStyle { Painting = watercolor }),
            Mode("Shadow Matte", DisplayModeDescription.RenderedId,
                Background(Color.Black),
                new ViewportStyle { Front = new() { Color = Color.Black, Material = new() { Gloss = 0d, ShineIntensity = 0, Reflectivity = 0d } } } + s_matchedBack,
                Lighting(DisplayPipelineAttributes.LightingSchema.SceneLighting, ambient: Some(Color.Black)),
                s_flatGamma,
                new ViewportStyle { Shadows = new() {
                    Visible = true, Casting = true, Color = Color.White, Intensity = 100, Blur = 0d,
                    SoftEdgeQuality = 0, SkylightQuality = 0, ShadowMapSize = 8192, ClippedGeometryCasts = false,
                } },
                ShadowGround(visible: false)),
            ShadedStudy("Chalk Maquette", DisplayModeDescription.AmbientOcclusionId,
                new ViewportMaterial { Diffuse = Rgb(0xfbf3df), ShineIntensity = Some(0) },
                Rgb(0xd9d7ce), Some(paper),
                Shadows(47, quality: 10, blur: 10d, color: Some(Rgb(0x555758))), ShadowGround(visible: true)),
            Shaded("Layer Diagram", paper, Curves(), Edges(ink), ObjectColors(), unlit, s_honorOrder),
            Shaded("Section Poché", paper, SurfaceColor(Rgb(0xeee8dc)),
                Edges(fineInk, meshEdges: false),
                Section(fill: Some(ink)),
                Shadows(18, quality: 6, blur: 5d), s_honorOrder),
            solar,
            PaperDrawing("Construction Axon", DisplayModeDescription.TechId, coolPaper, Some(coolPaper),
                drafting with { HiddenLines = ViewportLineStyle.Of(Rgb(0xa5bac4), 1f) }, Some((marine, 1))).Styled(s_honorOrder),
            Mode("Ink Elevation", DisplayModeDescription.PenId, Background(paper),
                Section(Some((ink, 2))), s_honorOrder)
                .Styled(TechnicalDrawing(paper, drafting, Some((fineInk, 1)))),
            Mode("Etched Plate", DisplayModeDescription.MonochromeId, [Background(paper), .. shadowless])
                .Styled(TechnicalDrawing(Rgb(0xefe4d0), drafting, Some((fineInk, 1)),
                    DisplayPipelineAttributes.LightingSchema.DefaultLighting)
                    + new ViewportStyle { ParallelLines = new() { Pixels = 1, Separation = 5, RotationDegrees = 23 } }),
            PaperDrawing("Contour Drawing", DisplayModeDescription.PenId, paper, Some(paper), new() { Silhouettes = ViewportLineStyle.Of(ink, 3f) }).Styled(s_honorOrder),
            Mode("Shaded Ink", DisplayModeDescription.MonochromeId,
                Background(Rgb(0xe7e9e6), Some(Rgb(0xc2c8c7))),
                Shadows(50, quality: 4, blur: 3d, color: Some(ink)), ShadowGround(visible: true))
                .Styled(TechnicalDrawing(Rgb(0xd2d7ce), new() { Silhouettes = ViewportLineStyle.Of(ink, 3f), Creases = ViewportLineStyle.Of(ink, 2f) },
                    lighting: DisplayPipelineAttributes.LightingSchema.DefaultLighting)),
            Shaded("Silhouette", paper, SurfaceColor(ink), Section(fill: Some(ink)), unlit, s_honorOrder),
            Mode("Drawing Underlay", DisplayModeDescription.GhostedId,
                Background(Rgb(0xf7faf9)),
                Face(new ViewportMaterial { Diffuse = Rgb(0xaebfc2), Transparency = 0.78d }),
                Scene(new() { Transparent = true, HonorDrawOrder = true }),
                Curves(), unlit),
            Mode("Structure Through Cladding", DisplayModeDescription.XRayId, Background(coolPaper),
                Face(new ViewportMaterial { Diffuse = Rgb(0xc0d4d8), Transparency = 0.64d }),
                Edges(marine), Curves(Some((marine, 2))),
                Scene(new() { Xray = true, Transparent = true })),
            Mode("Ghosted Assembly", DisplayModeDescription.GhostedId,
                Background(Rgb(0xe4eaed), Some(Rgb(0xb4c3ce))),
                Edges(fineInk, meshEdges: false), ObjectColors(transparent: true),
                Face(new ViewportMaterial { Transparency = 0.52d, UseObjectColor = true }) + s_matchedBack),
            Shaded("Dithered Massing", paper, SurfaceColor(Rgb(0x496c66)), Edges(marine, meshEdges: false),
                Scene(new() { Transparent = true }) with { Effects = new() { Dither = 0.57f } }),
            Shaded("Faceted Card", Rgb(0xe3eaf0),
                Face(new ViewportMaterial { Diffuse = Rgb(0xe9c79e), FlatShaded = true })),
            ShadedStudy("Glazed Ceramic", DisplayModeDescription.ShadedId,
                new ViewportMaterial {
                    Diffuse = Rgb(0x477d79), Gloss = 0.44d, ShineIntensity = Some(62), Reflectivity = 0.16d,
                }, Rgb(0xc9d6d7), Some(Rgb(0x7f9ca2)),
                Lighting(DisplayPipelineAttributes.LightingSchema.CustomLighting,
                    ambient: Some(Rgb(0x566567)), perPixel: Some(value: true)))
                .Styled(new ViewportStyle { Lighting = new() { Lights = ceramicLights } }),
            Mode("Glazing Study", DisplayModeDescription.ShadedId,
                Background(Rgb(0xeef2f2), Some(Rgb(0xaac3ce))),
                Face(new ViewportMaterial {
                    Diffuse = Rgb(0xb3d3dc), Gloss = 0.57d, ShineIntensity = 55, Transparency = 0.83d, IndexOfRefraction = 1.44d, Reflectivity = 0.13d,
                }),
                Scene(new() { Transparent = true }),
                Edges(Rgb(0x638f9d), meshEdges: false),
                new ViewportStyle { Shadows = new() { TransparencyTolerance = 0 } }),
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
                new ViewportStyle { Back = new() { Color = Rgb(0xbe4f47) } }),
            Shaded("Mesh Survey", coolPaper,
                Scene(new() { VertexColors = true }),
                Edges(new ViewportLines {
                    MeshEdges = ViewportLineStyle.Of(fineInk, 1f),
                    MeshWires = ViewportLineStyle.Of(topologyInk, 1f),
                    NakedMeshEdges = ViewportLineStyle.Of(Rgb(0x327381), 2f),
                    NonmanifoldMeshEdges = ViewportLineStyle.Of(defectInk, 3f),
                })),
            Shaded("Surface Flow", coolPaper, SurfaceColor(Rgb(0xdde5e4)),
                Edges(marine, meshEdges: false),
                Isocurves(Rgb(0x59769a), Rgb(0xb66c47)),
                Scene(new() { TangentSeams = true })),
            Shaded("SubD Topology", coolPaper, SurfaceColor(Rgb(0xd5e0e2)),
                Edges(new ViewportLines {
                    SubDEdges = ViewportLineStyle.Of(topologyInk, 1f),
                    SubDCreases = ViewportLineStyle.Of(marine, 2f),
                    SubDBoundaries = ViewportLineStyle.Of(ink, 2f),
                    NonmanifoldSubDEdges = ViewportLineStyle.Of(defectInk, 3f),
                })),
            PaperDrawing("Assembly Ink", DisplayModeDescription.MonochromeId, paper, Some(paper),
                drafting.Each(static line => line with { Pixels = 1f }), authoredCurves: true).Styled(s_honorOrder),
            (solar with { Name = "Daylight Section", LinkAmbient = true }).Styled(
                SectionStyles(fills: false) + new ViewportStyle { Shadows = new() { ClippedGeometryCasts = true } } + s_honorOrder),
            ShadedStudy("Charcoal Relief", DisplayModeDescription.AmbientOcclusionId,
                new ViewportMaterial { Diffuse = Rgb(0x62676a), ShineIntensity = Some(0) },
                Rgb(0x1e2024), Some(Rgb(0x40434a)),
                Shadows(43, quality: 9, blur: 9d, color: Some(Rgb(0x171920))), ShadowGround(visible: true),
                Section(Some((Rgb(0xe5cdb1), 2)), Some(Rgb(0x996c53)))),
        ];
    }

    private static VisualStyle Mode(string name, Guid basis, params Seq<ViewportStyle> layers)
        => new(name, basis, layers.Fold(s_presentation, static (style, layer) => style + layer));

    private static VisualStyle ShadedStudy(string name, Guid basis, ViewportMaterial material, Color top, Option<Color> bottom, params Seq<ViewportStyle> layers)
        => Mode(name, basis, [Background(top, bottom), Face(material), .. layers]);

    private static VisualStyle PaperDrawing(string name, Guid basis, Color paper, Option<Color> face, ViewportLines lines,
        Option<(Color Color, int Width)> curves = default, bool authoredCurves = false)
        => Mode(name, basis, Background(paper), TechnicalDrawing(face, lines, curves, authoredCurves: authoredCurves));

    private static ViewportStyle TechnicalDrawing(Option<Color> face, ViewportLines lines, Option<(Color Color, int Width)> curves = default,
        DisplayPipelineAttributes.LightingSchema lighting = DisplayPipelineAttributes.LightingSchema.None, bool authoredCurves = false)
        => face.Map(SurfaceColor).IfNone(static () => new ViewportStyle { Front = new() { Source = ViewportFaceSource.Object } })
            + s_matchedBack
            + Lighting(lighting)
            + (curves.IsSome || authoredCurves ? Curves(curves) : new ViewportStyle { Lines = new() { Curves = s_hidden } })
            + Scene(new() { Xray = false, Transparent = false, VertexColors = false })
            + (lighting is DisplayPipelineAttributes.LightingSchema.None ? Shadows(0, 0, 0d) + ShadowGround(visible: false) : new ViewportStyle())
            + Lines(lines);

    private static ViewportStyle Lines(ViewportLines lines) => new ViewportStyle { Lines = s_noDrawing } + new ViewportStyle { Lines = lines };

    private static ViewportStyle Background(Color top, Option<Color> bottom = default) => new() { Background = ViewportBackground.Of(top, bottom) };

    private static ViewportStyle Face(ViewportMaterial material) => new() { Front = new() { Source = ViewportFaceSource.Material, Material = material } };

    private static ViewportStyle SurfaceColor(Color color) => new() { Front = new() { Color = color } };

    private static ViewportStyle ObjectColors(bool transparent = false)
        => s_matchedBack with { Front = new() { Source = ViewportFaceSource.Object }, Scene = new() { Transparent = transparent, VertexColors = false } };

    private static ViewportStyle Scene(ViewportScene scene) => new() { Scene = scene };

    private static ViewportStyle Shadows(int intensity, int quality, double blur, Option<Color> color = default)
        => new() {
            Shadows = new() {
                Intensity = intensity, SoftEdgeQuality = quality, Blur = blur, Color = color, ClippedGeometryCasts = false,
            }
        };

    private static ViewportStyle ShadowGround(bool visible)
        => new() { Ground = new() { Visible = visible, ShadowOnly = true, AutomaticAltitude = true } };

    private static ViewportStyle Lighting(DisplayPipelineAttributes.LightingSchema scheme, Option<Color> ambient = default,
        Option<bool> lightColors = default, Option<bool> perPixel = default)
        => new() { Lighting = new() { Scheme = scheme, Ambient = ambient, LightColors = lightColors, PerPixel = perPixel } };

    private static ViewportStyle Edges(Color color, int width = 1, bool meshEdges = true) {
        ViewportLineStyle stroke = ViewportLineStyle.Of(color, width);
        return Edges(new ViewportLines { SurfaceEdges = stroke, NakedEdges = stroke, MeshEdges = meshEdges ? stroke : s_hidden, SubDCreases = stroke, SubDBoundaries = stroke });
    }

    private static ViewportStyle Edges(ViewportLines edges) => new ViewportStyle { Lines = s_noEdges } + new ViewportStyle { Lines = edges };

    private static ViewportLineStyle ObjectEdge(Color color)
        => new() { Visible = true, Color = color, WidthSource = ViewportLineSource.Object, ObjectScale = 1f, ApplyPattern = true };

    private static ViewportStyle Curves(Option<(Color Color, int Width)> stroke = default)
        => new() {
            Lines = new() {
                Curves = stroke.Map(static value => ViewportLineStyle.Of(value.Color, value.Width))
                    .IfNone(static () => new ViewportLineStyle { Visible = true, ColorSource = ViewportLineSource.Object, WidthSource = ViewportLineSource.Object }),
            },
        };

    private static ViewportStyle Isocurves(Color u, Color v)
        => new() { Isocurves = new() { Visible = true, Planar = false, ColorU = u, ColorV = v, PixelsU = 1, PixelsV = 1 } };

    private static ViewportStyle Section(Option<(Color Color, int Pixels)> edge = default, Option<Color> fill = default)
        => new() {
            Section = new() {
                FromObjects = false, DrawEdges = edge.IsSome, DrawFill = fill.IsSome,
                EdgeColor = edge.Map(static stroke => stroke.Color), EdgePixels = edge.Map(static stroke => stroke.Pixels), Fill = fill,
            },
        };

    private static ViewportStyle SectionStyles(bool edges = true, bool fills = true)
        => new() { Section = new() { FromObjects = true, DrawEdges = edges, DrawFill = fills } };
}
