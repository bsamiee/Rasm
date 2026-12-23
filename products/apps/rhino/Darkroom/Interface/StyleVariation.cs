using System.ComponentModel.DataAnnotations;
using Darkroom.Styles;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Display.Styles;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Editing;
using Rasm.Traversals;
using Rhino.Display;
using Wacton.Unicolour;

namespace Darkroom.Interface;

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
        Option<float> Control(PaintingControl control) => painting.Controls.Find(control);
        return new() {
            Enabled = painting.Enabled,
            Medium = painting.Medium,
            Tone = painting.Tone,
            Outlines = painting.Features.Find(PaintingFeatures.Outlines),
            Details = painting.Features.Find(PaintingFeatures.Details),
            Color = painting.Features.Find(PaintingFeatures.Color),
            SkyTop = painting.Colors.Find(PaintingColor.WCSkyTop).Map(VisualStyle.Read),
            SkyBottom = painting.Colors.Find(PaintingColor.WCSkyBottom).Map(VisualStyle.Read),
            Pigment = Control(PaintingControl.WCPigment),
            Bleed = Control(PaintingControl.WCBleed),
            LineStrength = medium is PaintingMedium.Charcoal ? Control(PaintingControl.CharcoalLines) : Control(PaintingControl.WCLineStrength),
            Paper = medium switch {
                PaintingMedium.Oil => Control(PaintingControl.OilCanvas),
                PaintingMedium.Charcoal => Control(PaintingControl.CharcoalPaper),
                PaintingMedium.Pastel => Control(PaintingControl.PastelPaper),
                PaintingMedium.Watercolor => Control(PaintingControl.WCPaper),
                _ => Control(PaintingControl.WCPaper),
            },
            Looseness = medium switch {
                PaintingMedium.Oil => Control(PaintingControl.OilLooseness),
                PaintingMedium.Pastel => Control(PaintingControl.PastelLooseness),
                PaintingMedium.Watercolor or PaintingMedium.Charcoal => Control(PaintingControl.WCLooseness),
                _ => Control(PaintingControl.WCLooseness),
            },
            Texture = medium switch {
                PaintingMedium.Oil => Control(PaintingControl.OilDetail),
                PaintingMedium.Charcoal => Control(PaintingControl.CharcoalTexture),
                PaintingMedium.Pastel => Control(PaintingControl.PastelTexture),
                PaintingMedium.Watercolor => Control(PaintingControl.WCTexture),
                _ => Control(PaintingControl.WCTexture),
            },
            Brush = Control(PaintingControl.OilBrush),
            Hatching = Control(PaintingControl.CharcoalHatching),
            Smudge = Control(PaintingControl.CharcoalSmudge),
        };
    }

    internal ViewportPainting Lower(Option<ViewportPainting> basis) {
        ViewportPainting seed = basis.IfNone(static () => new ViewportPainting());
        PaintingMedium medium = (Medium || seed.Medium).IfNone(PaintingMedium.Watercolor);
        ViewportPainting state = seed with {
            Enabled = Enabled || seed.Enabled,
            Medium = Medium || seed.Medium,
            Tone = Tone || seed.Tone,
        };
        state = Flag(state, PaintingFeatures.Outlines, Outlines);
        state = Flag(state, PaintingFeatures.Details, Details);
        state = Flag(state, PaintingFeatures.Color, Color);
        state = (Enabled.Exists(static on => on) || Medium.IsSome) ? state.With(PaintingFeatures.Paint, active: true) : state;
        state = SkyTop.Fold(state, static (held, value) => held.With(PaintingColor.WCSkyTop, VisualStyle.Drawing(value)));
        state = SkyBottom.Fold(state, static (held, value) => held.With(PaintingColor.WCSkyBottom, VisualStyle.Drawing(value)));
        state = Put(state, PaintingControl.WCPigment, Pigment);
        state = Put(state, PaintingControl.WCBleed, Bleed);
        state = Put(state, medium is PaintingMedium.Charcoal ? PaintingControl.CharcoalLines : PaintingControl.WCLineStrength, LineStrength);
        state = Put(state, medium switch {
            PaintingMedium.Oil => PaintingControl.OilCanvas,
            PaintingMedium.Charcoal => PaintingControl.CharcoalPaper,
            PaintingMedium.Pastel => PaintingControl.PastelPaper,
            PaintingMedium.Watercolor => PaintingControl.WCPaper,
            _ => PaintingControl.WCPaper,
        }, Paper);
        state = Put(state, medium switch {
            PaintingMedium.Oil => PaintingControl.OilLooseness,
            PaintingMedium.Pastel => PaintingControl.PastelLooseness,
            PaintingMedium.Watercolor or PaintingMedium.Charcoal => PaintingControl.WCLooseness,
            _ => PaintingControl.WCLooseness,
        }, Looseness);
        state = Put(state, medium switch {
            PaintingMedium.Oil => PaintingControl.OilDetail,
            PaintingMedium.Charcoal => PaintingControl.CharcoalTexture,
            PaintingMedium.Pastel => PaintingControl.PastelTexture,
            PaintingMedium.Watercolor => PaintingControl.WCTexture,
            _ => PaintingControl.WCTexture,
        }, Texture);
        state = Put(state, PaintingControl.OilBrush, Brush);
        state = Put(state, PaintingControl.CharcoalHatching, Hatching);
        return Put(state, PaintingControl.CharcoalSmudge, Smudge);

        static ViewportPainting Flag(ViewportPainting held, PaintingFeatures feature, Option<bool> value)
            => value.Fold(held, (current, active) => current.With(feature, active));

        static ViewportPainting Put(ViewportPainting held, PaintingControl control, Option<float> value)
            => value.Fold(held, (current, amount) => current.With(control, amount));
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
    internal VisualStyle Style => Source.Styled(Edits.Layer(Source)) with {
        Name = Named().Edits.Name,
        Identity = Id,
        LinkAmbient = Edits.Lighting.Bind(static light => light.LinkAmbient).IfNone(Source.LinkAmbient),
    };

    internal StyleEdits Inherited {
        get {
            Option<ViewportMaterial> finish = Source.Style.Read(VisualStyle.Finish) || Source.Style.Read(ViewportStyle.FrontFinish);
            Option<ViewportShadows> shadows = Source.Style.Read(ViewportStyle.Shadows);
            Option<ViewportSection> section = Source.Style.Read(ViewportStyle.Section);
            Option<ViewportLighting> lighting = Source.Style.Read(ViewportStyle.Lighting);
            Option<ViewportGround> ground = Source.Style.Read(ViewportStyle.Ground);
            Option<ViewportGrid> grid = Source.Style.Read(ViewportStyle.Grid);
            Option<ViewportLocked> locked = Source.Style.Read(ViewportStyle.LockedObjects);
            Option<ViewportWorkflow> workflow = Source.Style.Read(ViewportStyle.LinearWorkflow);
            Option<ViewportScene> scene = Source.Style.Read(ViewportStyle.Scene);
            Option<ParallelLineShading> parallel = Source.Style.Read(ViewportStyle.ParallelLines);
            return new StyleEdits(Source.Name) {
                Palette = Source.Style.Read(VisualStyle.Palette),
                Pen = Source.Style.Read(VisualStyle.Pen),
                Shade = Source.Style.Read(VisualStyle.Shade),
                ShadowColor = shadows.Bind(static value => value.Color).Map(VisualStyle.Read),
                SkylightQuality = shadows.Bind(static value => value.SkylightQuality),
                ClippedGeometryCasts = shadows.Bind(static value => value.ClippedGeometryCasts),
                Face = Source.Style.Read(ViewportStyle.Front).Bind(static face => face switch {
                    ViewportFace.Assigned => Some(StyleFaceMode.Assigned),
                    ViewportFace.Material => Some(StyleFaceMode.Material),
                    ViewportFace.Solid => Some(StyleFaceMode.Solid),
                    ViewportFace.ObjectColor => Some(StyleFaceMode.ObjectColor),
                    ViewportFace.Culled => Some(StyleFaceMode.Culled),
                    ViewportFace.MatchFront => None,
                }),
                Gloss = finish.Bind(static material => material.Gloss),
                Transparency = finish.Bind(static material => material.Transparency),
                Reflectivity = finish.Bind(static material => material.Reflectivity),
                IndexOfRefraction = finish.Bind(static material => material.IndexOfRefraction),
                FlatShaded = finish.Bind(static material => material.FlatShaded),
                Dither = Source.Style.Read(ViewportStyle.Dither),
                Section = section.Map(static cut => new StyleSection {
                    FromObjects = cut.FromObjects,
                    DrawEdges = cut.DrawEdges,
                    DrawFill = cut.DrawFill,
                    EdgePixels = cut.Edge.Map(static edge => edge.Pixels),
                }),
                Lighting = Some(new StyleLighting {
                    Scheme = lighting.Bind(static light => light.Scheme),
                    LinkAmbient = Source.Style.Read(VisualStyle.AmbientLinked) || Some(Source.LinkAmbient),
                    Ambient = lighting.Bind(static light => light.Ambient).Map(VisualStyle.Read),
                    PerPixel = lighting.Bind(static light => light.PerPixel),
                }),
                Ground = ground.Map(static plane => new StyleGround {
                    Visible = plane.Visible,
                    ShadowOnly = plane.ShadowOnly,
                }),
                Grid = grid.Map(static held => new StyleGrid {
                    DrawGrid = held.DrawGrid,
                    Fade = held.Fade,
                    CornerRadius = held.CornerRadius,
                }),
                Locked = locked.Map(static held => new StyleLocked {
                    Ghost = held.Ghost,
                    Transparency = held.Transparency,
                    Behind = held.Behind,
                    IncludeLayers = held.IncludeLayers,
                }),
                Workflow = workflow.Map(static held => new StyleWorkflow {
                    Source = held.Source,
                    Colors = held.Colors,
                    Textures = held.Textures,
                    FrameBuffer = held.FrameBuffer,
                    OutputGamma = held.OutputGamma,
                }),
                Scene = scene.Map(static held => new StyleScene {
                    HonorDrawOrder = held.HonorDrawOrder,
                    Xray = held.Xray,
                    PointCloudStyle = held.PointCloudStyle,
                    PointCloudRadius = held.PointCloudRadius,
                }),
                Parallel = Some(new StyleParallel {
                    Enabled = parallel.IsSome,
                    Width = parallel.Map(static held => held.WidthInPixels),
                    Separation = parallel.Map(static held => held.SeparationInLines),
                    Rotation = parallel.Map(static held => held.RotationInDegrees),
                }),
                Painting = Some(Source.Style.Read(ViewportStyle.Painting).Map(StylePainting.From)
                    .IfNone(static () => new StylePainting { Enabled = false, Medium = PaintingMedium.Watercolor, Tone = PaintingTone.Off })),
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

    internal ViewportStyle Layer(VisualStyle source) {
        ViewportStyle linked = new();
        linked = Palette.Map(value => linked.With(VisualStyle.Palette, value)).IfNone(linked);
        linked = Pen.Map(value => linked.With(VisualStyle.Pen, value)).IfNone(linked);
        linked = Shade.Map(value => linked.With(VisualStyle.Shade, value)).IfNone(linked);
        linked = Lighting.Bind(static light => light.LinkAmbient)
            .Map(value => linked.With(VisualStyle.AmbientLinked, value)).IfNone(linked);
        linked = ApplyShadows(linked, source);
        linked = ApplyFaceAndMaterial(linked, source);
        linked = Dither.Map(value => linked.With(ViewportStyle.Dither, value)).IfNone(linked);
        linked = ApplySection(linked, source);
        linked = ApplyLighting(linked, source);
        linked = ApplyGround(linked, source);
        linked = ApplyGrid(linked, source);
        linked = ApplyLocked(linked, source);
        linked = ApplyWorkflow(linked, source);
        linked = ApplyScene(linked, source);
        linked = ApplyParallel(linked, source);
        return ApplyPainting(linked, source);
    }

    private ViewportStyle ApplyShadows(ViewportStyle target, VisualStyle source) {
        return ShadowColor.IsNone && SkylightQuality.IsNone && ClippedGeometryCasts.IsNone
            ? target
            : source.Style.Read(ViewportStyle.Shadows).IsSome
                ? target.Edited(ViewportStyle.Shadows, Patch)
                : target.With(ViewportStyle.Shadows, Patch(new ViewportShadows()));

        ViewportShadows Patch(ViewportShadows shadow) => shadow with {
            Color = ShadowColor.Map(VisualStyle.Drawing) || shadow.Color,
            SkylightQuality = SkylightQuality || shadow.SkylightQuality,
            ClippedGeometryCasts = ClippedGeometryCasts || shadow.ClippedGeometryCasts,
        };
    }

    private ViewportStyle ApplyFaceAndMaterial(ViewportStyle target, VisualStyle source) {
        bool hasMaterial = Gloss.IsSome || Transparency.IsSome || Reflectivity.IsSome || IndexOfRefraction.IsSome || FlatShaded.IsSome;
        ViewportMaterial Finish(ViewportMaterial material) => material with {
            Gloss = Gloss || material.Gloss,
            Shine = Gloss.IsSome ? None : material.Shine,
            Transparency = Transparency || material.Transparency,
            Reflectivity = Reflectivity || material.Reflectivity,
            IndexOfRefraction = IndexOfRefraction || material.IndexOfRefraction,
            FlatShaded = FlatShaded || material.FlatShaded,
            UseObjectTransparency = Transparency.IsSome ? Some(value: false) : material.UseObjectTransparency,
            UseObjectReflectivity = Reflectivity.IsSome ? Some(value: false) : material.UseObjectReflectivity,
        };
        Option<Unicolour> surfaceColor = Palette.Bind(static palette => palette.Surface)
            || source.Style.Read(VisualStyle.Palette).Bind(static palette => palette.Surface);
        ViewportMaterial baseFinish = (source.Style.Read(VisualStyle.Finish) || source.Style.Read(ViewportStyle.FrontFinish))
            .IfNone(static () => new ViewportMaterial());
        ViewportStyle faced = Face.Match(
            Some: mode => mode switch {
                StyleFaceMode.Assigned => target.With(ViewportStyle.Front, new ViewportFace.Assigned()),
                StyleFaceMode.Material => target.With(ViewportStyle.Front, new ViewportFace.Material(Finish(baseFinish with {
                    Diffuse = surfaceColor.Map(VisualStyle.Drawing) || baseFinish.Diffuse,
                }))),
                StyleFaceMode.Solid => target.With(ViewportStyle.Front, new ViewportFace.Solid(
                    surfaceColor.Map(VisualStyle.Drawing).IfNone(System.Drawing.Color.White))),
                StyleFaceMode.ObjectColor => target.With(ViewportStyle.Front, new ViewportFace.ObjectColor()),
                StyleFaceMode.Culled => target.With(ViewportStyle.Front, new ViewportFace.Culled()),
                _ => target,
            },
            None: () => hasMaterial
                ? source.Style.Read(VisualStyle.Finish).Match(
                    Some: material => target.With(VisualStyle.Finish, Finish(material)),
                    None: () => target.With(ViewportStyle.FrontFinish, Finish(baseFinish)))
                : target);
        return Transparency.Exists(static amount => amount > 0d)
            ? source.Style.Read(ViewportStyle.Scene).IsSome
                ? faced.Edited(ViewportStyle.Scene, static scene => scene with { Transparent = true })
                : faced.With(ViewportStyle.Scene, new ViewportScene { Transparent = true })
            : faced;
    }

    private ViewportStyle ApplySection(ViewportStyle target, VisualStyle source)
        => Section.Filter(static held => held.HasEdits).Match(
            Some: edit => {
                ViewportSection Patch(ViewportSection cut) => cut with {
                    FromObjects = edit.FromObjects || cut.FromObjects,
                    DrawEdges = edit.DrawEdges || cut.DrawEdges,
                    DrawFill = edit.DrawFill || cut.DrawFill,
                    Edge = edit.EdgePixels.Match(
                        Some: pixels => Some(cut.Edge.Map(edge => edge with { Pixels = pixels })
                            .IfNone(() => new ViewportStroke(System.Drawing.Color.FromArgb(36, 40, 46), pixels))),
                        None: () => cut.Edge),
                };
                return source.Style.Read(ViewportStyle.Section).IsSome
                    ? target.Edited(ViewportStyle.Section, Patch)
                    : target.With(ViewportStyle.Section, Patch(new ViewportSection()));
            },
            None: () => target);

    private ViewportStyle ApplyLighting(ViewportStyle target, VisualStyle source)
        => Lighting.Filter(static held => held.Scheme.IsSome || held.Ambient.IsSome || held.PerPixel.IsSome).Match(
            Some: edit => {
                bool linkedAmbient = edit.LinkAmbient.IfNone(source.LinkAmbient);
                ViewportLighting Patch(ViewportLighting light) => light with {
                    Scheme = edit.Scheme || light.Scheme,
                    Ambient = !linkedAmbient && edit.Ambient.IsSome ? edit.Ambient.Map(VisualStyle.Drawing) : light.Ambient,
                    PerPixel = edit.PerPixel || light.PerPixel,
                };
                return source.Style.Read(ViewportStyle.Lighting).IsSome
                    ? target.Edited(ViewportStyle.Lighting, Patch)
                    : target.With(ViewportStyle.Lighting, Patch(new ViewportLighting()));
            },
            None: () => target);

    private ViewportStyle ApplyGround(ViewportStyle target, VisualStyle source)
        => Ground.Filter(static held => held.HasEdits).Match(
            Some: edit => {
                ViewportGround Patch(ViewportGround plane) => plane with {
                    Visible = edit.Visible || plane.Visible,
                    ShadowOnly = edit.ShadowOnly || plane.ShadowOnly,
                };
                return source.Style.Read(ViewportStyle.Ground).IsSome
                    ? target.Edited(ViewportStyle.Ground, Patch)
                    : target.With(ViewportStyle.Ground, Patch(new ViewportGround()));
            },
            None: () => target);

    private ViewportStyle ApplyGrid(ViewportStyle target, VisualStyle source)
        => Grid.Filter(static held => held.HasEdits).Match(
            Some: edit => {
                ViewportGrid Patch(ViewportGrid grid) => grid with {
                    UseDocumentGrid = false,
                    DrawGrid = edit.DrawGrid || grid.DrawGrid,
                    Fade = edit.Fade || grid.Fade,
                    CornerRadius = edit.CornerRadius || grid.CornerRadius,
                };
                return source.Style.Read(ViewportStyle.Grid).IsSome
                    ? target.Edited(ViewportStyle.Grid, Patch)
                    : target.With(ViewportStyle.Grid, Patch(new ViewportGrid()));
            },
            None: () => target);

    private ViewportStyle ApplyLocked(ViewportStyle target, VisualStyle source)
        => Locked.Filter(static held => held.HasEdits).Match(
            Some: edit => {
                ViewportLocked Patch(ViewportLocked held) => held with {
                    Ghost = edit.Ghost || held.Ghost,
                    Transparency = edit.Ghost.Exists(static on => !on) ? None : edit.Transparency || held.Transparency,
                    Behind = edit.Behind || held.Behind,
                    IncludeLayers = edit.IncludeLayers || held.IncludeLayers,
                };
                return source.Style.Read(ViewportStyle.LockedObjects).IsSome
                    ? target.Edited(ViewportStyle.LockedObjects, Patch)
                    : target.With(ViewportStyle.LockedObjects, Patch(new ViewportLocked()));
            },
            None: () => target);

    private ViewportStyle ApplyWorkflow(ViewportStyle target, VisualStyle source)
        => Workflow.Filter(static held => held.HasEdits).Match(
            Some: edit => {
                ViewportWorkflow Patch(ViewportWorkflow held) => held with {
                    Source = edit.Source || (edit.OutputGamma.IsSome ? Some(DisplayPipelineAttributes.LinearWorkflowUsages.Custom) : held.Source),
                    Colors = edit.Colors || held.Colors,
                    Textures = edit.Textures || held.Textures,
                    FrameBuffer = edit.FrameBuffer || held.FrameBuffer,
                    InputGamma = edit.OutputGamma || held.InputGamma,
                    OutputGamma = edit.OutputGamma || held.OutputGamma,
                };
                return source.Style.Read(ViewportStyle.LinearWorkflow).IsSome
                    ? target.Edited(ViewportStyle.LinearWorkflow, Patch)
                    : target.With(ViewportStyle.LinearWorkflow, Patch(new ViewportWorkflow()));
            },
            None: () => target);

    private ViewportStyle ApplyScene(ViewportStyle target, VisualStyle source)
        => Scene.Filter(static held => held.HasEdits).Match(
            Some: edit => {
                ViewportScene Patch(ViewportScene held) => held with {
                    HonorDrawOrder = edit.HonorDrawOrder || held.HonorDrawOrder,
                    Xray = edit.Xray || held.Xray,
                    PointCloudStyle = edit.PointCloudStyle || held.PointCloudStyle,
                    PointCloudRadius = edit.PointCloudRadius || held.PointCloudRadius,
                };
                return source.Style.Read(ViewportStyle.Scene).IsSome
                    ? target.Edited(ViewportStyle.Scene, Patch)
                    : target.With(ViewportStyle.Scene, Patch(new ViewportScene()));
            },
            None: () => target);

    private ViewportStyle ApplyParallel(ViewportStyle target, VisualStyle source)
        => Parallel.Filter(static held => held.HasEdits).Match(
            Some: edit => edit.Enabled.Exists(static on => !on)
                ? target.Reset(ViewportStyle.ParallelLines).With(ViewportStyle.Effects, ParallelLineShading.Enabled.Set(value: false))
                : target.With(ViewportStyle.ParallelLines, source.Style.Read(ViewportStyle.ParallelLines).Match(
                    Some: held => new ParallelLineShading(
                        edit.Width.IfNone(held.WidthInPixels),
                        edit.Separation.IfNone(held.SeparationInLines),
                        edit.Rotation.IfNone(held.RotationInDegrees)),
                    None: () => new ParallelLineShading(
                        edit.Width.IfNone(1),
                        edit.Separation.IfNone(5),
                        edit.Rotation.IfNone(23)))),
            None: () => target);

    private ViewportStyle ApplyPainting(ViewportStyle target, VisualStyle source)
        => Painting.Filter(static held => held.EditCount > 0).Match(
            Some: edit => edit.Enabled.Exists(static on => !on)
                ? source.Style.Read(ViewportStyle.Painting).IsSome
                    ? target.With(ViewportStyle.Painting, new ViewportPainting { Enabled = false })
                    : target.Reset(ViewportStyle.Painting)
                : target.With(ViewportStyle.Painting, edit.Lower(source.Style.Read(ViewportStyle.Painting))),
            None: () => target);

    private static Option<T> Merge<T>(Option<T> top, Option<T> low, Func<T, T, T> combine) where T : notnull
        => top.Match(
            Some: first => low.Match(Some: second => Some(combine(first, second)), None: () => Some(first)),
            None: () => low);

    private static int Count<T>(Option<T> value) where T : notnull => value.IsSome ? 1 : 0;
}
