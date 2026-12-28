using System.ComponentModel.DataAnnotations;
using Rasm.Editing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino.Display;
using Wacton.Unicolour;

namespace Darkroom.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum StyleFaceMode {
    Assigned,
    Material,
    Solid,
    ObjectColor,
    Culled,
}

internal sealed record StyleSection {
    public Option<bool> FromObjects { get; init; }
    public Option<bool> DrawEdges { get; init; }
    public Option<bool> DrawFill { get; init; }
    [Range(1, 8)] public Option<int> EdgePixels { get; init; }

    internal bool HasEdits => FromObjects.IsSome || DrawEdges.IsSome || DrawFill.IsSome || EdgePixels.IsSome;
    internal int EditCount => Count(FromObjects) + Count(DrawEdges) + Count(DrawFill) + Count(EdgePixels);

    private static int Count<T>(Option<T> value) where T : notnull => value.IsSome ? 1 : 0;
}

internal sealed record StyleLighting {
    public Option<DisplayPipelineAttributes.LightingSchema> Scheme { get; init; }
    public Option<bool> LinkAmbient { get; init; }
    public Option<Unicolour> Ambient { get; init; }
    public Option<bool> PerPixel { get; init; }

    internal bool HasEdits => Scheme.IsSome || LinkAmbient.IsSome || Ambient.IsSome || PerPixel.IsSome;
    internal int EditCount => Count(Scheme) + Count(LinkAmbient) + Count(Ambient) + Count(PerPixel);

    private static int Count<T>(Option<T> value) where T : notnull => value.IsSome ? 1 : 0;
}

internal sealed record StyleGround {
    public Option<bool> Visible { get; init; }
    public Option<bool> ShadowOnly { get; init; }

    internal bool HasEdits => Visible.IsSome || ShadowOnly.IsSome;
    internal int EditCount => (Visible.IsSome ? 1 : 0) + (ShadowOnly.IsSome ? 1 : 0);
}

internal sealed record StyleGrid {
    public Option<bool> DrawGrid { get; init; }
    [Range(0f, 1f)] public Option<float> Fade { get; init; }
    [Range(0f, 1f)] public Option<float> CornerRadius { get; init; }

    internal bool HasEdits => DrawGrid.IsSome || Fade.IsSome || CornerRadius.IsSome;
    internal int EditCount => (DrawGrid.IsSome ? 1 : 0) + (Fade.IsSome ? 1 : 0) + (CornerRadius.IsSome ? 1 : 0);
}

internal sealed record StyleLocked {
    public Option<bool> Ghost { get; init; }
    [Range(0, 100)] public Option<int> Transparency { get; init; }
    public Option<bool> Behind { get; init; }
    public Option<bool> IncludeLayers { get; init; }

    internal bool HasEdits => Ghost.IsSome || Transparency.IsSome || Behind.IsSome || IncludeLayers.IsSome;
    internal int EditCount => (Ghost.IsSome ? 1 : 0) + (Transparency.IsSome ? 1 : 0) + (Behind.IsSome ? 1 : 0) + (IncludeLayers.IsSome ? 1 : 0);
}

internal sealed record StyleWorkflow {
    public Option<DisplayPipelineAttributes.LinearWorkflowUsages> Source { get; init; }
    public Option<bool> Colors { get; init; }
    public Option<bool> Textures { get; init; }
    public Option<bool> FrameBuffer { get; init; }
    [Range(1f, 2.6f)] public Option<float> OutputGamma { get; init; }

    internal bool HasEdits => Source.IsSome || Colors.IsSome || Textures.IsSome || FrameBuffer.IsSome || OutputGamma.IsSome;
    internal int EditCount
        => (Source.IsSome ? 1 : 0) + (Colors.IsSome ? 1 : 0) + (Textures.IsSome ? 1 : 0) + (FrameBuffer.IsSome ? 1 : 0) + (OutputGamma.IsSome ? 1 : 0);
}

internal sealed record StyleScene {
    public Option<bool> HonorDrawOrder { get; init; }
    public Option<bool> Xray { get; init; }
    public Option<PointStyle> PointCloudStyle { get; init; }
    [Range(1f, 16f)] public Option<float> PointCloudRadius { get; init; }

    internal bool HasEdits => HonorDrawOrder.IsSome || Xray.IsSome || PointCloudStyle.IsSome || PointCloudRadius.IsSome;
    internal int EditCount => (HonorDrawOrder.IsSome ? 1 : 0) + (Xray.IsSome ? 1 : 0) + (PointCloudStyle.IsSome ? 1 : 0) + (PointCloudRadius.IsSome ? 1 : 0);
}

internal sealed record StyleParallel {
    public Option<bool> Enabled { get; init; }
    [Range(1, 8)] public Option<byte> Width { get; init; }
    [Range(1, 20)] public Option<byte> Separation { get; init; }
    [Range(-180, 180)] public Option<int> Rotation { get; init; }

    internal bool HasEdits => Enabled.IsSome || Width.IsSome || Separation.IsSome || Rotation.IsSome;
    internal int EditCount => (Enabled.IsSome ? 1 : 0) + (Width.IsSome ? 1 : 0) + (Separation.IsSome ? 1 : 0) + (Rotation.IsSome ? 1 : 0);
}

internal sealed record StylePainting {
    public Option<bool> Enabled { get; init; }
    public Option<PaintingMedium> Medium { get; init; }
    public Option<PaintingTone> Tone { get; init; }
    public Option<bool> Outlines { get; init; }
    public Option<bool> Details { get; init; }
    public Option<bool> Color { get; init; }
    public Option<Unicolour> SkyTop { get; init; }
    public Option<Unicolour> SkyBottom { get; init; }
    [Range(0f, 2f)] public Option<float> Pigment { get; init; }
    [Range(0f, 2f)] public Option<float> Bleed { get; init; }
    [Range(0f, 2f)] public Option<float> LineStrength { get; init; }
    [Range(0f, 2f)] public Option<float> Paper { get; init; }
    [Range(0f, 2f)] public Option<float> Looseness { get; init; }
    [Range(0f, 2f)] public Option<float> Texture { get; init; }
    [Range(0f, 2f)] public Option<float> Brush { get; init; }
    [Range(0f, 2f)] public Option<float> Hatching { get; init; }
    [Range(0f, 2f)] public Option<float> Smudge { get; init; }

    internal int EditCount
        => Count(Enabled) + Count(Medium) + Count(Tone) + Count(Outlines) + Count(Details) + Count(Color)
            + Count(SkyTop) + Count(SkyBottom) + Count(Pigment) + Count(Bleed) + Count(LineStrength)
            + Count(Paper) + Count(Looseness) + Count(Texture) + Count(Brush) + Count(Hatching) + Count(Smudge);

    internal static StylePainting From(ViewportPainting painting) {
        PaintingMedium medium = painting.Medium.IfNone(PaintingMedium.Watercolor);
        return new() {
            Enabled = painting.Enabled,
            Medium = painting.Medium,
            Tone = painting.Tone,
            Outlines = painting.Outlines,
            Details = painting.Details,
            Color = painting.Color,
            SkyTop = painting.Watercolor.SkyTop.Map(VisualStyle.Read),
            SkyBottom = painting.Watercolor.SkyBottom.Map(VisualStyle.Read),
            Pigment = painting.Watercolor.Pigment,
            Bleed = painting.Watercolor.Bleed,
            LineStrength = medium is PaintingMedium.Charcoal ? painting.Charcoal.Lines : painting.Watercolor.LineStrength,
            Paper = medium switch {
                PaintingMedium.Oil => painting.Oil.Canvas,
                PaintingMedium.Charcoal => painting.Charcoal.Paper,
                PaintingMedium.Pastel => painting.Pastel.Paper,
                _ => painting.Watercolor.Paper,
            },
            Looseness = medium switch {
                PaintingMedium.Oil => painting.Oil.Looseness,
                PaintingMedium.Pastel => painting.Pastel.Looseness,
                _ => painting.Watercolor.Looseness,
            },
            Texture = medium switch {
                PaintingMedium.Oil => painting.Oil.Detail,
                PaintingMedium.Charcoal => painting.Charcoal.Texture,
                PaintingMedium.Pastel => painting.Pastel.Texture,
                _ => painting.Watercolor.Texture,
            },
            Brush = painting.Oil.Brush,
            Hatching = painting.Charcoal.Hatching,
            Smudge = painting.Charcoal.Smudge,
        };
    }

    internal ViewportPainting Lower(ViewportPainting basis) {
        PaintingMedium medium = (Medium || basis.Medium).IfNone(PaintingMedium.Watercolor);
        Option<float> For(PaintingMedium own, Option<float> value) => value.Filter(_ => medium == own);
        return Enabled == Some(value: false) ? new ViewportPainting { Enabled = false } : new ViewportPainting {
            Enabled = Enabled,
            Medium = Medium,
            Tone = Tone,
            Outlines = Outlines,
            Details = Details,
            Color = Color,
            Paint = Enabled || Medium.Map(static _ => true),
            Watercolor = new() {
                SkyTop = SkyTop.Map(VisualStyle.Drawing), SkyBottom = SkyBottom.Map(VisualStyle.Drawing), Pigment = Pigment, Bleed = Bleed,
                LineStrength = LineStrength.Filter(_ => medium is not PaintingMedium.Charcoal), Paper = For(PaintingMedium.Watercolor, Paper),
                Looseness = Looseness.Filter(_ => medium is PaintingMedium.Watercolor or PaintingMedium.Charcoal), Texture = For(PaintingMedium.Watercolor, Texture),
            },
            Oil = new() { Brush = Brush, Canvas = For(PaintingMedium.Oil, Paper), Looseness = For(PaintingMedium.Oil, Looseness), Detail = For(PaintingMedium.Oil, Texture) },
            Charcoal = new() {
                Hatching = Hatching, Smudge = Smudge, Lines = For(PaintingMedium.Charcoal, LineStrength), Paper = For(PaintingMedium.Charcoal, Paper),
                Texture = For(PaintingMedium.Charcoal, Texture),
            },
            Pastel = new() { Paper = For(PaintingMedium.Pastel, Paper), Looseness = For(PaintingMedium.Pastel, Looseness), Texture = For(PaintingMedium.Pastel, Texture) },
        };
    }

    private static int Count<T>(Option<T> value) where T : notnull => value.IsSome ? 1 : 0;
}

internal sealed record StyleVariation(Guid Id, VisualStyle Source, StyleEdits Edits) {
    private sealed record Stored(Guid Id, string Source, Guid Basis, Option<DisplayModeBasis> Inheritance, StyleEdits Edits) {
        internal IO<StyleVariation> Open(Seq<VisualStyle> presets)
            => presets.Find(style => string.Equals(style.Name, Source, StringComparison.Ordinal) && style.Basis == Basis).Match(
                Some: IO.pure,
                None: () => VisualStyle.Registered(Basis, Source)
                    | @catch(static error => error.IsExpected && !error.IsCancellation,
                        _ => IO.pure(new VisualStyle(Source, Basis, new ViewportStyle()) { Inheritance = Inheritance })))
                .Map(source => new StyleVariation(Id, source, Edits));
    }

    internal long Revision { get; private init; }
    internal VisualStyle Style => Source with {
        Name = Named().Edits.Name,
        Identity = Id,
        Style = Edits.Applied(Source),
        LinkAmbient = Edits.Lighting.Bind(static light => light.LinkAmbient).IfNone(Source.LinkAmbient),
    };

    internal StyleEdits Inherited {
        get {
            ViewportStyle style = Source.Style;
            return new StyleEdits(Source.Name) {
                Palette = style.Palette(),
                Pen = 1d,
                Shade = Conversions.Present(style.Shadows.Intensity.IsSome || style.Shadows.Blur.IsSome,
                    new StyleShadow(style.Shadows.Intensity.IfNone(0), style.Shadows.Blur.IfNone(0d))),
                ShadowColor = style.Shadows.Color.Map(VisualStyle.Read),
                SkylightQuality = style.Shadows.SkylightQuality,
                ClippedGeometryCasts = style.Shadows.ClippedGeometryCasts,
                Face = style.Front.Source.Bind(static source => source switch {
                    ViewportFaceSource.Assigned => Some(StyleFaceMode.Assigned),
                    ViewportFaceSource.Material => Some(StyleFaceMode.Material),
                    ViewportFaceSource.Solid => Some(StyleFaceMode.Solid),
                    ViewportFaceSource.Object => Some(StyleFaceMode.ObjectColor),
                    ViewportFaceSource.Culled => Some(StyleFaceMode.Culled),
                    _ => None,
                }),
                Gloss = style.Front.Material.Gloss,
                Transparency = style.Front.Material.Transparency,
                Reflectivity = style.Front.Material.Reflectivity,
                IndexOfRefraction = style.Front.Material.IndexOfRefraction,
                FlatShaded = style.Front.Material.FlatShaded,
                Dither = style.Effects.Dither,
                Section = new StyleSection {
                    FromObjects = style.Section.FromObjects,
                    DrawEdges = style.Section.DrawEdges,
                    DrawFill = style.Section.DrawFill,
                    EdgePixels = style.Section.EdgePixels,
                },
                Lighting = new StyleLighting {
                    Scheme = style.Lighting.Scheme,
                    LinkAmbient = Source.LinkAmbient,
                    Ambient = style.Lighting.Ambient.Map(VisualStyle.Read),
                    PerPixel = style.Lighting.PerPixel,
                },
                Ground = new StyleGround { Visible = style.Ground.Visible, ShadowOnly = style.Ground.ShadowOnly },
                Grid = new StyleGrid { DrawGrid = style.Grid.DrawGrid, Fade = style.Grid.Fade, CornerRadius = style.Grid.CornerRadius },
                Locked = new StyleLocked {
                    Ghost = style.Locked.Ghost,
                    Transparency = style.Locked.Transparency,
                    Behind = style.Locked.Behind,
                    IncludeLayers = style.Locked.IncludeLayers,
                },
                Workflow = new StyleWorkflow {
                    Source = style.Workflow.Source,
                    Colors = style.Workflow.Colors,
                    Textures = style.Workflow.Textures,
                    FrameBuffer = style.Workflow.FrameBuffer,
                    OutputGamma = style.Workflow.OutputGamma,
                },
                Scene = new StyleScene {
                    HonorDrawOrder = style.Scene.HonorDrawOrder,
                    Xray = style.Scene.Xray,
                    PointCloudStyle = style.Scene.PointCloudStyle,
                    PointCloudRadius = style.Scene.PointCloudRadius,
                },
                Parallel = new StyleParallel {
                    Enabled = style.ParallelLines.Enabled || Some(value: false),
                    Width = style.ParallelLines.Pixels,
                    Separation = style.ParallelLines.Separation,
                    Rotation = style.ParallelLines.RotationDegrees,
                },
                Painting = style.Painting == new ViewportPainting()
                    ? new StylePainting { Enabled = false, Medium = PaintingMedium.Watercolor, Tone = PaintingTone.Off }
                    : StylePainting.From(style.Painting),
            };
        }
    }

    internal StyleEdits Display => Edits.Overlay(Inherited);

    internal int EditCount
        => (!string.Equals(Edits.Name.Trim(), Source.Name, StringComparison.Ordinal) && !string.IsNullOrWhiteSpace(Edits.Name) ? 1 : 0)
            + Edits.EditCount;

    internal bool HasEdits => EditCount > 0;

    // --- [EDITING]

    internal StyleVariation Named() {
        string trimmed = Edits.Name.Trim();
        return string.IsNullOrEmpty(trimmed) ? this with { Edits = Edits with { Name = Source.Name } }
            : string.Equals(trimmed, Edits.Name, StringComparison.Ordinal) ? this
            : this with { Edits = Edits with { Name = trimmed } };
    }

    internal StyleVariation Reset() => Revise(_ => new StyleEdits(Edits.Name));

    internal StyleVariation Revise(Func<StyleEdits, StyleEdits> change) {
        StyleEdits next = change(Edits);
        return next == Edits ? this : this with { Edits = next, Revision = Revision + 1L };
    }

    // --- [STORAGE]

    internal static IO<Seq<StyleVariation>> Read(Guid owner)
        => StandardStyles.Read.Bind(presets => Setting(owner).Read.Bind(value =>
            value.IfNone([]).MapM(item => item.Open(presets))));

    internal IO<Unit> Save(Guid owner)
        => Setting(owner).Read.Bind(stored => {
            StyleVariation clean = Named();
            Stored item = new(clean.Id, clean.Source.Name, clean.Source.Basis, clean.Source.Inheritance, clean.Edits);
            return Setting(owner).Write(Some(stored.IfNone([]).Filter(style => style.Id != clean.Id).Add(item)));
        });

    internal static IO<Unit> Forget(Guid owner, Guid id)
        => Setting(owner).Read.Bind(stored =>
            Setting(owner).Write(Some(stored.IfNone([]).Filter(style => style.Id != id).Strict())));

    private static Preference<Option<Seq<Stored>>> Setting(Guid owner)
        => Preference.Stored<Seq<Stored>>(new SettingsNode(new SettingsRoot.PlugInNode(owner)), new Key.Named(nameof(StyleVariation)));
}

internal sealed record StyleEdits(string Name) {
    public Option<StylePalette> Palette { get; init; }
    [Range(0.25d, 6d)] public Option<double> Pen { get; init; }
    public Option<StyleShadow> Shade { get; init; }
    public Option<Unicolour> ShadowColor { get; init; }
    [Range(0, 10)] public Option<int> SkylightQuality { get; init; }
    public Option<bool> ClippedGeometryCasts { get; init; }
    public Option<StyleFaceMode> Face { get; init; }
    [Range(0d, 1d)] public Option<double> Gloss { get; init; }
    [Range(0d, 1d)] public Option<double> Transparency { get; init; }
    [Range(0d, 1d)] public Option<double> Reflectivity { get; init; }
    [Range(1d, 2.5d)] public Option<double> IndexOfRefraction { get; init; }
    public Option<bool> FlatShaded { get; init; }
    [Range(0f, 1f)] public Option<float> Dither { get; init; }
    public Option<StyleSection> Section { get; init; }
    public Option<StyleLighting> Lighting { get; init; }
    public Option<StyleGround> Ground { get; init; }
    public Option<StyleGrid> Grid { get; init; }
    public Option<StyleLocked> Locked { get; init; }
    public Option<StyleWorkflow> Workflow { get; init; }
    public Option<StyleScene> Scene { get; init; }
    public Option<StyleParallel> Parallel { get; init; }
    public Option<StylePainting> Painting { get; init; }

    internal int EditCount
        => Count(Palette) + Count(Pen) + Count(Shade) + Count(ShadowColor) + Count(SkylightQuality) + Count(ClippedGeometryCasts)
            + Count(Face) + Count(Gloss) + Count(Transparency) + Count(Reflectivity) + Count(IndexOfRefraction) + Count(FlatShaded) + Count(Dither)
            + Section.Map(static held => held.EditCount).IfNone(0)
            + Lighting.Map(static held => held.EditCount).IfNone(0)
            + Ground.Map(static held => held.EditCount).IfNone(0)
            + Grid.Map(static held => held.EditCount).IfNone(0)
            + Locked.Map(static held => held.EditCount).IfNone(0)
            + Workflow.Map(static held => held.EditCount).IfNone(0)
            + Scene.Map(static held => held.EditCount).IfNone(0)
            + Parallel.Map(static held => held.EditCount).IfNone(0)
            + Painting.Map(static held => held.EditCount).IfNone(0);

    internal StyleEdits Overlay(StyleEdits basis) => this with {
        Palette = Palette || basis.Palette,
        Pen = Pen || basis.Pen,
        Shade = Shade || basis.Shade,
        ShadowColor = ShadowColor || basis.ShadowColor,
        SkylightQuality = SkylightQuality || basis.SkylightQuality,
        ClippedGeometryCasts = ClippedGeometryCasts || basis.ClippedGeometryCasts,
        Face = Face || basis.Face,
        Gloss = Gloss || basis.Gloss,
        Transparency = Transparency || basis.Transparency,
        Reflectivity = Reflectivity || basis.Reflectivity,
        IndexOfRefraction = IndexOfRefraction || basis.IndexOfRefraction,
        FlatShaded = FlatShaded || basis.FlatShaded,
        Dither = Dither || basis.Dither,
        Section = Merge(Section, basis.Section, static (top, low) => new() {
            FromObjects = top.FromObjects || low.FromObjects,
            DrawEdges = top.DrawEdges || low.DrawEdges,
            DrawFill = top.DrawFill || low.DrawFill,
            EdgePixels = top.EdgePixels || low.EdgePixels,
        }),
        Lighting = Merge(Lighting, basis.Lighting, static (top, low) => new() {
            Scheme = top.Scheme || low.Scheme,
            LinkAmbient = top.LinkAmbient || low.LinkAmbient,
            Ambient = top.Ambient || low.Ambient,
            PerPixel = top.PerPixel || low.PerPixel,
        }),
        Ground = Merge(Ground, basis.Ground, static (top, low) => new() {
            Visible = top.Visible || low.Visible,
            ShadowOnly = top.ShadowOnly || low.ShadowOnly,
        }),
        Grid = Merge(Grid, basis.Grid, static (top, low) => new() {
            DrawGrid = top.DrawGrid || low.DrawGrid,
            Fade = top.Fade || low.Fade,
            CornerRadius = top.CornerRadius || low.CornerRadius,
        }),
        Locked = Merge(Locked, basis.Locked, static (top, low) => new() {
            Ghost = top.Ghost || low.Ghost,
            Transparency = top.Transparency || low.Transparency,
            Behind = top.Behind || low.Behind,
            IncludeLayers = top.IncludeLayers || low.IncludeLayers,
        }),
        Workflow = Merge(Workflow, basis.Workflow, static (top, low) => new() {
            Source = top.Source || low.Source,
            Colors = top.Colors || low.Colors,
            Textures = top.Textures || low.Textures,
            FrameBuffer = top.FrameBuffer || low.FrameBuffer,
            OutputGamma = top.OutputGamma || low.OutputGamma,
        }),
        Scene = Merge(Scene, basis.Scene, static (top, low) => new() {
            HonorDrawOrder = top.HonorDrawOrder || low.HonorDrawOrder,
            Xray = top.Xray || low.Xray,
            PointCloudStyle = top.PointCloudStyle || low.PointCloudStyle,
            PointCloudRadius = top.PointCloudRadius || low.PointCloudRadius,
        }),
        Parallel = Merge(Parallel, basis.Parallel, static (top, low) => new() {
            Enabled = top.Enabled || low.Enabled,
            Width = top.Width || low.Width,
            Separation = top.Separation || low.Separation,
            Rotation = top.Rotation || low.Rotation,
        }),
        Painting = Merge(Painting, basis.Painting, static (top, low) => new() {
            Enabled = top.Enabled || low.Enabled,
            Medium = top.Medium || low.Medium,
            Tone = top.Tone || low.Tone,
            Outlines = top.Outlines || low.Outlines,
            Details = top.Details || low.Details,
            Color = top.Color || low.Color,
            SkyTop = top.SkyTop || low.SkyTop,
            SkyBottom = top.SkyBottom || low.SkyBottom,
            Pigment = top.Pigment || low.Pigment,
            Bleed = top.Bleed || low.Bleed,
            LineStrength = top.LineStrength || low.LineStrength,
            Paper = top.Paper || low.Paper,
            Looseness = top.Looseness || low.Looseness,
            Texture = top.Texture || low.Texture,
            Brush = top.Brush || low.Brush,
            Hatching = top.Hatching || low.Hatching,
            Smudge = top.Smudge || low.Smudge,
        }),
    };

    internal ViewportStyle Applied(VisualStyle source) {
        bool linkedAmbient = Lighting.Bind(static light => light.LinkAmbient).IfNone(source.LinkAmbient);
        StylePalette palette = Palette.IfNone(source.Style.Palette);
        ViewportStyle basis = (linkedAmbient && !source.LinkAmbient
            ? source.Style with { Lighting = source.Style.Lighting with { Ambient = None } }
            : source.Style).Recolored(palette, Pen.IfNone(1d), linkedAmbient);
        return basis + new ViewportStyle {
            Front = new() {
                Source = Face.Map(static mode => mode switch {
                    StyleFaceMode.Assigned => ViewportFaceSource.Assigned,
                    StyleFaceMode.Material => ViewportFaceSource.Material,
                    StyleFaceMode.Solid => ViewportFaceSource.Solid,
                    StyleFaceMode.Culled => ViewportFaceSource.Culled,
                    _ => ViewportFaceSource.Object,
                }),
                Color = Face.Filter(static mode => mode is StyleFaceMode.Solid).Map(_ => palette.Surface.Map(VisualStyle.Drawing).IfNone(System.Drawing.Color.White)),
                Material = new() {
                    Diffuse = Face.Filter(static mode => mode is StyleFaceMode.Material).Bind(_ => palette.Surface).Map(VisualStyle.Drawing),
                    Gloss = Gloss, Transparency = Transparency, Reflectivity = Reflectivity, IndexOfRefraction = IndexOfRefraction, FlatShaded = FlatShaded,
                },
            },
            Shadows = Shade.Map(shade => new ViewportShadows {
                Visible = basis.Shadows.Visible, Casting = basis.Shadows.Casting, Intensity = shade.Strength, Blur = shade.Softness,
                SoftEdgeQuality = basis.Shadows.Softened(shade.Softness).SoftEdgeQuality,
            }).IfNone(static () => new ViewportShadows()) with {
                Color = ShadowColor.Map(VisualStyle.Drawing),
                SkylightQuality = SkylightQuality,
                ClippedGeometryCasts = ClippedGeometryCasts,
            },
            Effects = new() { Dither = Dither },
            Section = Section.Map(static edit => new ViewportSection {
                FromObjects = edit.FromObjects, DrawEdges = edit.DrawEdges, DrawFill = edit.DrawFill, EdgePixels = edit.EdgePixels,
            }).IfNone(static () => new ViewportSection()),
            Lighting = Lighting.Map(edit => new ViewportLighting {
                Scheme = edit.Scheme, Ambient = edit.Ambient.Filter(_ => !linkedAmbient).Map(VisualStyle.Drawing), PerPixel = edit.PerPixel,
            }).IfNone(static () => new ViewportLighting()),
            Ground = Ground.Map(static edit => new ViewportGround { Visible = edit.Visible, ShadowOnly = edit.ShadowOnly }).IfNone(static () => new ViewportGround()),
            Grid = Grid.Map(static edit => new ViewportGrid { DrawGrid = edit.DrawGrid, Fade = edit.Fade, CornerRadius = edit.CornerRadius }).IfNone(static () => new ViewportGrid()),
            Locked = Locked.Map(static edit => new ViewportLocked {
                Ghost = edit.Ghost, Transparency = edit.Transparency.Filter(_ => edit.Ghost != Some(value: false)), Behind = edit.Behind, IncludeLayers = edit.IncludeLayers,
            }).IfNone(static () => new ViewportLocked()),
            Workflow = Workflow.Map(static edit => new ViewportWorkflow {
                Source = edit.Source, Colors = edit.Colors, Textures = edit.Textures, FrameBuffer = edit.FrameBuffer, OutputGamma = edit.OutputGamma,
            }).IfNone(static () => new ViewportWorkflow()),
            Scene = Scene.Map(static edit => new ViewportScene {
                HonorDrawOrder = edit.HonorDrawOrder, Xray = edit.Xray, PointCloudStyle = edit.PointCloudStyle, PointCloudRadius = edit.PointCloudRadius,
            }).IfNone(static () => new ViewportScene()),
            ParallelLines = Parallel.Filter(static held => held.HasEdits).Map(edit => edit.Enabled == Some(value: false)
                ? new ViewportParallelLines { Enabled = false }
                : new ViewportParallelLines {
                    Pixels = edit.Width || basis.ParallelLines.Pixels || Some<byte>(1), Separation = edit.Separation || basis.ParallelLines.Separation || Some<byte>(5),
                    RotationDegrees = edit.Rotation || basis.ParallelLines.RotationDegrees || Some(23),
                }).IfNone(static () => new ViewportParallelLines()),
            Painting = Painting.Filter(static held => held.EditCount > 0).Map(edit => edit.Lower(basis.Painting)).IfNone(static () => new ViewportPainting()),
        };
    }

    private static Option<T> Merge<T>(Option<T> top, Option<T> low, Func<T, T, T> combine) where T : notnull
        => top.Match(
            Some: first => low.Match(Some: second => Some(combine(first, second)), None: () => Some(first)),
            None: () => low);

    private static int Count<T>(Option<T> value) where T : notnull => value.IsSome ? 1 : 0;
}
