using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Settings;
using Rhino.Display;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [STYLE]

public sealed record StylePalette(Unicolour Paper, Unicolour Ink) {
    public Option<Unicolour> Horizon { get; init; }
    public Option<Unicolour> Surface { get; init; }
    public Option<Unicolour> Accent { get; init; }
}

public sealed record ViewportStyle : IDomains<ViewportStyle> {
    private static readonly ViewportStyle s_empty = new();

    public ViewportBackground Background { get; init; } = new();
    public ViewportGroundPlane GroundPlane { get; init; } = new();
    public ViewportLinearWorkflow LinearWorkflow { get; init; } = new();
    public ViewportShading Shading { get; init; } = new();
    public ViewportFace Front { get; init; } = new();
    public ViewportFace Back { get; init; } = new();
    public ViewportVisibility Visibility { get; init; } = new();
    public ViewportLighting Lighting { get; init; } = new();
    public ViewportShadows Shadows { get; init; } = new();
    public ViewportGrid Grid { get; init; } = new();
    public ViewportPoints Points { get; init; } = new();
    public ViewportLines Lines { get; init; } = new();
    public ViewportClippingPlanes ClippingPlanes { get; init; } = new();
    public ViewportLockedObjects LockedObjects { get; init; } = new();
    public ViewportRendering Rendering { get; init; } = new();
    public ViewportContours Contours { get; init; } = new();
    public ViewportPainting Painting { get; init; } = new();

    public static Seq<Property<ViewportStyle>> Fields => ModeSettings.Fields;
    public static Seq<DomainRule<ViewportStyle>> Domains => ModeSettings.Domains;
    internal bool IsEmpty => this == s_empty;

    public Differences<ViewportStyle> Changes() => Differences.Between(s_empty, this);
    public ViewportStyle Without(Key field) => Changes().Rows.Find(row => row.Key == field).Traverse(row => row.Without(this)).As().ThrowIfFail().IfNone(this);

    public ViewportStyle Rebased(ViewportStyle from, ViewportStyle onto)
        => Differences.Between(from, onto).Except(Differences.Between(from, this)).Over(this).ThrowIfFail();

    public static ViewportStyle operator +(ViewportStyle basis, ViewportStyle over) => over.IsEmpty ? basis : over.Implied().Rebased(s_empty, basis);
    public static ViewportStyle operator -(ViewportStyle style, ViewportStyle basis) => style.Rebased(basis, s_empty);

    public HashSet<Key> Idle() {
        Seq<(Key Group, Property<ViewportStyle, Option<bool>> Visible)> off = ModeSettings.Switches.Filter(held => held.Visible.Read(this).Flatten() == Some(value: false)).Strict();
        Seq<Difference<ViewportStyle>> stated = Changes().Rows.Strict();
        HashSet<Key> keys = toHashSet(stated.Map(static row => row.Key));
        return stated.Traverse(Inactive).As().Map(static fields => toHashSet(fields.Somes())).ThrowIfFail();

        Fin<Option<Key>> Inactive(Difference<ViewportStyle> row)
            => off.Exists(held => row.Key != held.Visible.Key && row.Key.Within(held.Group)) ? Some(row.Key)
                : from alone in row.Over(s_empty)
                  let implied = alone.Implied()
                  select Conversions.Present(implied != alone && Differences.Between(alone, implied).Rows
                      .Exists(needed => keys.Contains(needed.Key) && needed.Share(this) != Some(1d)), row.Key);
    }

    internal ViewportStyle Implied() {
        (ViewportFace front, ViewportFace back) = (Front.Implied(), Back.Implied());
        return this with {
            Background = Background.Implied(),
            GroundPlane = GroundPlane.Implied(),
            LinearWorkflow = LinearWorkflow.Implied(),
            Shading = Shading.Implied() with {
                Enabled = Shading.Enabled || front.Source.Map(static _ => true),
                Transparent = Shading.Transparent || front.Clear || back.Clear,
            },
            Front = front,
            Back = back,
            Lighting = Lighting.Implied(),
            Shadows = Shadows.Implied(),
            Grid = Grid.Implied(),
            Lines = Lines.Implied(),
            ClippingPlanes = ClippingPlanes.Implied() with {
                UseSectionStyles = ClippingPlanes.UseSectionStyles || (Lines.ClippingEdges.Color || ClippingPlanes.Fill).Map(static _ => false),
            },
            LockedObjects = LockedObjects.Implied(),
            Contours = Contours.Implied(),
            Painting = Painting.Implied(),
        };
    }

    public static IO<ViewportStyle> Read(DisplayModeDescription mode) => ModeStore.Shown(mode).Map(static shown => shown.Style);

    public StylePalette Palette()
        => new(
            RhinoTheme.ToUnicolour(Background.TopLeft.IfNone(Color.White)),
            RhinoTheme.ToUnicolour((Lines.Ink || Lines.ClippingEdges.Color || Shadows.Color).IfNone(Color.Black))) {
            Horizon = Background.BottomLeft.Filter(color => Background.TopLeft != Some(color)).Map(RhinoTheme.ToUnicolour),
            Surface = Front.Shown.Map(RhinoTheme.ToUnicolour),
            Accent = ClippingPlanes.Fill.Map(RhinoTheme.ToUnicolour),
        };

    public ViewportStyle Recolored(StylePalette palette, double weight = 1d, bool ambient = false) {
        StylePalette seed = Palette();
        Option<Color> Inked(Option<Color> color) => color.Map(held => held.Shifted(seed.Ink, palette.Ink));
        Option<Color> Papered(Option<Color> color) => color.Map(held => held.Shifted(seed.Paper, palette.Paper));
        Option<Color> Lowered(Option<Color> color) => color.Map(held => held.Shifted(seed.Horizon.IfNone(seed.Paper), palette.Horizon.IfNone(palette.Paper)));
        Option<Color> ink = Conversions.Present(!palette.Ink.Equals(seed.Ink), palette.Ink).Map(RhinoTheme.ToColor);
        ViewportLineStyle Drawn(ViewportLineStyle line) => line with {
            Color = line.IsFixed ? Inked(line.Color) : line.Color,
            Pixels = line.Pixels.Map(pixels => pixels > 0f && weight is not 1d ? float.Max(0.25f, float.Round(pixels * (float)weight, 2, MidpointRounding.AwayFromZero)) : pixels),
            ObjectScale = line.ObjectScale.Map(scale => scale * (float)weight),
        };
        return this with {
            Background = Background with {
                TopLeft = Papered(Background.TopLeft),
                TopRight = Papered(Background.TopRight),
                BottomLeft = Lowered(Background.BottomLeft),
                BottomRight = Lowered(Background.BottomRight),
            },
            Front = palette.Surface.Filter(color => !seed.Surface.Exists(color.Equals)).Map(RhinoTheme.ToColor).Map(Front.Painted).IfNone(Front),
            Lines = Lines.Each(line => line.IsFixed || line.IsHidden ? Drawn(line) : ink.Map(color => Drawn(line) with { Color = color, ColorSource = None, Darkening = None }).IfNone(() => Drawn(line)))
                with {
                Curves = Drawn(Lines.Curves),
                ClippingEdges = Drawn(Lines.ClippingEdges),
                SubDSymmetry = Lines.SubDSymmetry,
                SubDSymmetryAxis = Lines.SubDSymmetryAxis,
                ControlPolygons = Lines.ControlPolygons,
            },
            ClippingPlanes = ClippingPlanes with { Fill = palette.Accent.Filter(color => !seed.Accent.Exists(color.Equals)).Map(RhinoTheme.ToColor) || ClippingPlanes.Fill },
            Lighting = ambient ? Lighting with { Ambient = Inked(Lighting.Ambient) || Some(RhinoTheme.ToColor(palette.Ink)) } : Lighting,
            Shadows = Shadows with { Color = Inked(Shadows.Color) },
        };
    }
}

// --- [VIEWPORT]

public enum RendererBackground {
    ByDocument = -1,
    SolidColor = BackgroundStyle.SolidColor,
    Wallpaper = BackgroundStyle.WallpaperImage,
    Gradient = BackgroundStyle.Gradient,
    Environment = BackgroundStyle.Environment,
}

public sealed record ViewportBackground {
    public Option<Color> TopLeft { get; init => field = value.Unnamed(); }
    public Option<Color> TopRight { get; init => field = value.Unnamed(); }
    public Option<Color> BottomLeft { get; init => field = value.Unnamed(); }
    public Option<Color> BottomRight { get; init => field = value.Unnamed(); }
    public Option<string> Picture { get; init; }
    public Option<DisplayPipelineAttributes.FrameBufferFillMode> Source { get; init; }
    public Option<RendererBackground> Renderer { get; init; }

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
        DisplayPipelineAttributes.FrameBufferFillMode source = attributes.FillMode;
        return source switch {
            DisplayPipelineAttributes.FrameBufferFillMode.SolidColor => Of(topLeft) with { Source = source },
            DisplayPipelineAttributes.FrameBufferFillMode.Gradient2Color => Of(topLeft, bottomLeft) with { Source = source },
            _ => new() { TopLeft = topLeft, TopRight = topRight, BottomLeft = bottomLeft, BottomRight = bottomRight, Source = source },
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
        _ = (TopLeft || BottomLeft || TopRight || BottomRight).Bind(_ => Read(attributes).Corners)
            .Iter(fill => attributes.SetFill(TopLeft.IfNone(fill.TopLeft), BottomLeft.IfNone(fill.BottomLeft), TopRight.IfNone(fill.TopRight), BottomRight.IfNone(fill.BottomRight)));
        _ = Source.Iter(source => attributes.FillMode = source);
    }
}

public sealed record ViewportGroundPlane {
    public Option<DisplayPipelineAttributes.GroundPlaneUsages> Source { get; init; }
    public Option<bool> Visible { get; init; }
    public Option<bool> ShadowOnly { get; init; }
    public Option<bool> AutomaticAltitude { get; init; }
    public Option<double> Altitude { get; init; }

    internal ViewportGroundPlane Implied()
        => this with {
            Source = Source || Conversions.Present(this != new ViewportGroundPlane(), DisplayPipelineAttributes.GroundPlaneUsages.Custom),
            AutomaticAltitude = AutomaticAltitude || Altitude.Map(static _ => false),
        };
}

public sealed record ViewportLinearWorkflow {
    public Option<DisplayPipelineAttributes.LinearWorkflowUsages> Source { get; init; }
    public Option<bool> InputColors { get; init; }
    public Option<bool> InputTextures { get; init; }

    [Range(1d, 2.6d)] public Option<float> InputGamma { get; init; }

    public Option<bool> OutputImage { get; init; }

    [Range(1d, 2.6d)] public Option<float> OutputGamma { get; init; }

    internal ViewportLinearWorkflow Implied()
        => this with {
            Source = Source || Conversions.Present(this != new ViewportLinearWorkflow(), DisplayPipelineAttributes.LinearWorkflowUsages.Custom),
            InputGamma = InputGamma || OutputGamma,
            OutputImage = OutputImage || OutputGamma.Map(static _ => true),
        };
}

// --- [SURFACES]

public sealed record ViewportShading {
    [Display(Name = "Shade objects")] public Option<bool> Enabled { get; init; }

    public Option<bool> VertexColors { get; init; }
    public Option<bool> Decals { get; init; }

    [Display(Name = "Advanced texture preview")] public Option<bool> BakeTextures { get; init; }

    public Option<bool> SurfaceColor { get; init; }
    public Option<bool> Transparent { get; init; }

    [Display(Name = "X-Ray all wires")] public Option<bool> Xray { get; init; }

    public Option<Color> FadeColor { get; init => field = value.Unnamed(); }

    [Range(0d, 1d)][Unit(RatioUnit.DecimalFraction)] public Option<float> Fade { get; init; }

    [Range(0d, 1d)][Unit(RatioUnit.DecimalFraction)] public Option<float> Dither { get; init; }

    public Option<float> HatchStrength { get; init; }
    public Option<float> HatchPixels { get; init; }
    public Option<bool> ParallelLines { get; init; }

    [Range(1, 8)] public Option<byte> ParallelLinePixels { get; init; }

    [Range(1, 20)] public Option<byte> ParallelLineSeparation { get; init; }

    [Range(-180, 180)][Unit(AngleUnit.Degree)] public Option<int> ParallelLineRotation { get; init; }

    internal ViewportShading Implied()
        => this with { ParallelLines = ParallelLines || Conversions.Present(ParallelLinePixels.IsSome || ParallelLineSeparation.IsSome || ParallelLineRotation.IsSome, value: true) };
}

public enum ViewportFaceSource {
    Object,
    RenderMaterial,
    SingleColor,
    CustomMaterial,
    FrontFace,
    Culled,
}

public sealed record ViewportFace {
    public Option<ViewportFaceSource> Source { get; init; }
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    public Option<Color> Diffuse { get; init => field = value.Unnamed(); }
    public Option<Color> Emission { get; init => field = value.Unnamed(); }
    public Option<int> Luminosity { get; init; }
    public Option<bool> DisableLighting { get; init; }

    [Range(0d, 1d)][Unit(RatioUnit.DecimalFraction)] public Option<double> Gloss { get; init; }

    public Option<int> ShineIntensity { get; init; }

    [Range(0d, 1d)][Unit(RatioUnit.DecimalFraction)] public Option<double> Reflectivity { get; init; }

    [Range(0d, 1d)][Unit(RatioUnit.DecimalFraction)] public Option<double> Transparency { get; init; }

    [Range(1d, 2.5d)] public Option<double> IndexOfRefraction { get; init; }

    public Option<bool> FlatShaded { get; init; }
    public Option<bool> UseObjectColor { get; init; }
    public Option<bool> UseObjectTransparency { get; init; }
    public Option<bool> UseObjectReflectivity { get; init; }

    internal Option<bool> Clear => Transparency.Filter(static amount => amount > 0d).Map(static _ => true);

    internal Option<Color> Shown
        => Source.Bind(source => source switch {
            ViewportFaceSource.SingleColor => Color,
            ViewportFaceSource.CustomMaterial => Diffuse,
            _ => None,
        });

    internal ViewportFace Painted(Color color)
        => Source.Map(source => source switch {
            ViewportFaceSource.SingleColor => this with { Color = color },
            ViewportFaceSource.CustomMaterial => this with { Diffuse = color, UseObjectColor = false },
            _ => this,
        }).IfNone(this);

    internal ViewportFace Implied()
        => this with {
            Source = Source || Color.Map(static _ => ViewportFaceSource.SingleColor),
            UseObjectColor = UseObjectColor || Diffuse.Map(static _ => false),
            UseObjectTransparency = UseObjectTransparency || Transparency.Map(static _ => false),
            UseObjectReflectivity = UseObjectReflectivity || Reflectivity.Map(static _ => false),
        };
}

// --- [OBJECTS]

public sealed record ViewportVisibility {
    public Option<bool> TangentEdges { get; init; }
    public Option<bool> TangentSeams { get; init; }
    public Option<bool> FlatFaceIsocurves { get; init; }
    public Option<bool> Lights { get; init; }
    public Option<bool> Grips { get; init; }
    public Option<bool> ClippingPlanes { get; init; }
    public Option<bool> Text { get; init; }
    public Option<bool> Annotations { get; init; }
    public Option<bool> Conduits { get; init; }
    public Option<bool> Highlights { get; init; }

    [Display(Name = "Shade-highlight selected surfaces")] public Option<bool> HighlightSurfaces { get; init; }

    [Display(Name = "Shade-highlight selected meshes")] public Option<bool> HighlightMeshes { get; init; }

    public Option<DisplayPipelineAttributes.BoundingBoxDisplayMode> BoundingBoxes { get; init; }

    [Display(Name = "Honor object draw order")] public Option<bool> HonorDrawOrder { get; init; }

    public Option<double> HorizontalScale { get; init; }
    public Option<double> VerticalScale { get; init; }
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

    public Option<bool> ShowControlPoints { get; init; }
    public Option<PointStyle> ControlPointStyle { get; init; }

    [Range(1, 16)] public Option<int> ControlPointPixels { get; init; }

    public Option<bool> ShowObjectsWithControlPoints { get; init; }
    public Option<bool> HighlightControlPolygon { get; init; }
}

public sealed record ViewportClippingPlanes {
    public Option<bool> UseSectionStyles { get; init; }
    public Option<bool> ShowFills { get; init; }
    public Option<DisplayPipelineAttributes.ClippingPlaneFillColorUse> FillSource { get; init; }
    public Option<Color> Fill { get; init => field = value.Unnamed(); }
    public Option<bool> ShadeSelectedPlane { get; init; }
    public Option<DisplayPipelineAttributes.ClippingShadeColorUse> ShadeSource { get; init; }
    public Option<Color> Shade { get; init => field = value.Unnamed(); }

    [Range(0, 100)] public Option<int> ShadeTransparency { get; init; }

    public Option<bool> ClipSelection { get; init; }

    internal ViewportClippingPlanes Implied()
        => this with {
            ShowFills = ShowFills || Fill.Map(static _ => true),
            FillSource = FillSource || Fill.Map(static _ => DisplayPipelineAttributes.ClippingPlaneFillColorUse.SolidColor),
            ShadeSource = ShadeSource || Shade.Map(static _ => DisplayPipelineAttributes.ClippingShadeColorUse.SolidColor),
        };
}

public sealed record ViewportLockedObjects {
    public Option<DisplayPipelineAttributes.LockedObjectUse> Source { get; init; }
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    public Option<bool> Ghosted { get; init; }

    [Range(0, 100)] public Option<int> Transparency { get; init; }

    public Option<bool> Behind { get; init; }
    public Option<bool> IncludeLayers { get; init; }

    internal ViewportLockedObjects Implied()
        => this with {
            Source = Source || Color.Map(static _ => DisplayPipelineAttributes.LockedObjectUse.SpecifyColor),
            Ghosted = Ghosted || Transparency.Map(static value => value > 0),
        };
}

// --- [LINES]

public enum ViewportLineSource {
    Object,
    Fixed,
    SurfaceEdge,
    Isocurve,
    Directions,
    ClippingPlane,
}

public sealed record ViewportLineStyle {
    public Option<bool> Visible { get; init; }
    public Option<ViewportLineSource> ColorSource { get; init; }
    public Option<Color> Color { get; init => field = value.Unnamed(); }

    [Range(0, 100)] public Option<int> Darkening { get; init; }

    public Option<ViewportLineSource> WidthSource { get; init; }
    public Option<float> Pixels { get; init; }
    public Option<float> ObjectScale { get; init; }
    public Option<bool> ApplyPattern { get; init; }

    internal bool IsHidden => Visible.Exists(static shown => !shown);

    internal bool IsFixed
        => ColorSource.Map(static source => source is ViewportLineSource.Fixed or ViewportLineSource.Directions).IfNone(() => Color.IsSome && Darkening.ForAll(static share => share is 0));

    public static ViewportLineStyle Of(Color color, float pixels) => new() { Visible = true, Color = color, Pixels = pixels };

    internal ViewportLineStyle Implied()
        => this with {
            Visible = Visible || Color.Map(static _ => true) || Pixels.Map(static _ => true),
            ColorSource = ColorSource || Color.Map(static _ => ViewportLineSource.Fixed),
            Darkening = Darkening || Color.Map(static _ => 0),
            WidthSource = WidthSource || ObjectScale.Map(static _ => ViewportLineSource.Object) || Pixels.Map(static _ => ViewportLineSource.Fixed),
        };
}

public sealed record ViewportLines {
    private static readonly ViewportLineStyle s_empty = new();

    private static readonly Seq<Property<ViewportLines, ViewportLineStyle>> s_lines = StateShape.Of<ViewportLines>() is StateShape.Record { Members: var members }
        ? members.Map(static member => Property.Of<ViewportLines, ViewportLineStyle>(member.Key)).Strict() : [];

    public ViewportLineStyle Silhouettes { get; init; } = new();
    public ViewportLineStyle TechnicalEdges { get; init; } = new();
    public ViewportLineStyle Creases { get; init; } = new();
    public ViewportLineStyle Intersections { get; init; } = new();
    public ViewportLineStyle Seams { get; init; } = new();
    public ViewportLineStyle HiddenLines { get; init; } = new();
    public ViewportLineStyle SurfaceEdges { get; init; } = new();
    public ViewportLineStyle NakedEdges { get; init; } = new();
    public ViewportLineStyle MeshEdges { get; init; } = new();
    public ViewportLineStyle NakedMeshEdges { get; init; } = new();
    public ViewportLineStyle NonmanifoldMeshEdges { get; init; } = new();
    public ViewportLineStyle MeshWires { get; init; } = new();
    public ViewportLineStyle SubDEdges { get; init; } = new();
    public ViewportLineStyle SubDCreases { get; init; } = new();
    public ViewportLineStyle SubDBoundaries { get; init; } = new();
    public ViewportLineStyle NonmanifoldSubDEdges { get; init; } = new();
    public ViewportLineStyle Curves { get; init; } = new();
    public ViewportLineStyle Isocurves { get; init; } = new();
    public ViewportLineStyle IsocurvesU { get; init; } = new();
    public ViewportLineStyle IsocurvesV { get; init; } = new();
    public ViewportLineStyle IsocurvesW { get; init; } = new();
    public ViewportLineStyle ClippingEdges { get; init; } = new();
    public ViewportLineStyle SubDSymmetry { get; init; } = new();
    public ViewportLineStyle SubDSymmetryAxis { get; init; } = new();
    public ViewportLineStyle ControlPolygons { get; init; } = new();

    internal static Seq<Key> Members => s_lines.Map(static line => line.Key);
    internal Option<Color> Ink => s_lines.Choose(line => line.Read(this)).Filter(static line => line is { IsHidden: false, IsFixed: true }).Choose(static line => line.Color).Head;

    public ViewportLines Each(Func<ViewportLineStyle, ViewportLineStyle> change)
        => s_lines.FoldM(this, (lines, line) => line.Read(lines).Filter(static held => held != s_empty)
            .Match(Some: held => line.Written(lines, change(held)), None: () => lines)).As().ThrowIfFail();

    internal ViewportLines Implied() {
        Option<bool> colored = (IsocurvesU.Color || IsocurvesV.Color).Map(static _ => true);
        return Each(static line => line.Implied()) with {
            Isocurves = (Isocurves with {
                Visible = Isocurves.Visible || colored,
                ColorSource = Isocurves.ColorSource || colored.Map(static _ => ViewportLineSource.Directions),
                WidthSource = Isocurves.WidthSource || (IsocurvesU.Pixels || IsocurvesV.Pixels).Map(static _ => ViewportLineSource.Directions)
                    || Isocurves.Pixels.Map(static _ => ViewportLineSource.Fixed)
                    || (IsocurvesU.ObjectScale || IsocurvesV.ObjectScale || IsocurvesW.ObjectScale).Map(static _ => ViewportLineSource.Object),
            }).Implied(),
            IsocurvesU = IsocurvesU,
            IsocurvesV = IsocurvesV,
            IsocurvesW = IsocurvesW,
        };
    }
}

// --- [LIGHT]

public sealed record ViewportLight(Vector3d Direction, Color Diffuse) {
    public Color Diffuse { get; init; } = Diffuse.Unnamed();
    public Color Specular { get; init => field = value.Unnamed(); } = Diffuse.Unnamed();
    public double Intensity { get; init; } = 1d;

    internal static Option<Seq<ViewportLight>> Read(Seq<Light> lights)
        => lights.ForAll(static light => light.LightStyle is LightStyle.CameraDirectional)
            ? Some(lights.Map(static light => new ViewportLight(light.Direction, light.Diffuse) { Specular = light.Specular, Intensity = light.Intensity }).Strict())
            : None;

    internal Light Geometry(Guid id) {
        Vector3d direction = Direction;
        _ = direction.Unitize();
        return new Light { Id = id, LightStyle = LightStyle.CameraDirectional, Direction = direction, Diffuse = Diffuse, Specular = Specular, Intensity = Intensity };
    }
}

public sealed record ViewportLighting {
    public Option<DisplayPipelineAttributes.LightingSchema> Scheme { get; init; }
    public Option<Seq<ViewportLight>> Lights { get; init; }
    public Option<Color> Ambient { get; init => field = value.Unnamed(); }
    public Option<bool> Enabled { get; init; }
    public Option<bool> HiddenLights { get; init; }
    public Option<bool> LightColors { get; init; }

    [Display(Name = "Advanced GPU lighting")] public Option<bool> PerPixel { get; init; }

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

    public Option<Color> Color { get; init => field = value.Unnamed(); }

    [Range(0, SoftestEdge)] public Option<int> SoftEdgeQuality { get; init; }

    [Range(0, 8)] public Option<int> SkylightQuality { get; init; }

    [Range(0d, 16d)][Display(Name = "Edge blurring")] public Option<double> Blur { get; init; }

    [Range(1, 16_384)][Display(Name = "Shadow size")] public Option<int> ShadowMapSize { get; init; }

    [Range(0d, 50d)][Display(Name = "Self shadowing artifacts")] public Option<double> Bias { get; init; }

    [Range(0, 100)][Display(Name = "Transparent objects")] public Option<int> TransparencyTolerance { get; init; }

    [Display(Name = "Camera based clipping bubble")] public Option<float> ClippingRadius { get; init; }

    public Option<bool> IgnoreClippingPlanes { get; init; }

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

// --- [GRID]

public sealed record ViewportGrid {
    public Option<bool> UseDocumentGrid { get; init; }
    public Option<bool> DrawGrid { get; init; }
    public Option<bool> DrawAxes { get; init; }
    public Option<bool> DrawZAxis { get; init; }
    public Option<bool> OnTop { get; init; }
    public Option<bool> Transparent { get; init; }

    [Range(0, 100)] public Option<int> Transparency { get; init; }

    public Option<bool> Blend { get; init; }

    [Range(0d, 1d)][Unit(RatioUnit.DecimalFraction)] public Option<float> Fade { get; init; }

    [Range(0d, 1d)][Unit(RatioUnit.DecimalFraction)] public Option<float> CornerRadius { get; init; }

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

// --- [RENDERING]

public enum ViewportDynamicRange {
    Standard,
    Float16,
    Float32,
}

public sealed record ViewportRendering {
    [Display(Name = "Realtime display engine")] public Option<Guid> Renderer { get; init; }

    public Option<int> Passes { get; init; }
    public Option<bool> ProgressBar { get; init; }
    public Option<ViewportDynamicRange> DynamicRange { get; init; }
    public Option<double> SsaoRadiusMultiplier { get; init; }
    public Option<bool> CustomRenderMeshes { get; init; }
    public Option<bool> PostGamma { get; init; }
}

public sealed record ViewportContours {
    public Option<bool> Enabled { get; init; }
    public Option<IsoDrawMode> Mode { get; init; }
    public Option<int> Frequency { get; init; }
    public Option<Seq<Color>> Bands { get; init => field = value.Map(static colors => colors.Map(static color => color.Unnamed()).Strict()); }
    public Option<Color> GapColor { get; init => field = value.Unnamed(); }
    public Option<double> GapSize { get; init; }
    public Option<bool> DiscardGap { get; init; }
    public Option<double> Falloff { get; init; }

    [Unit(AngleUnit.Radian)] public Option<double> RotationRadians { get; init; }

    public Option<Point3d> Point { get; init; }
    public Option<Vector3d> Direction { get; init; }

    internal static ViewportContours Read(IsoDrawEffect effect)
        => new() {
            Enabled = true, Mode = effect.DrawMode, Frequency = effect.Frequency, Bands = toSeq(Enumerable.Range(0, effect.UsedBandColorCount).Select(effect.GetBandColor)).Strict(),
            GapColor = effect.GapColor, GapSize = effect.GapSize, DiscardGap = effect.DiscardGap, Falloff = effect.Falloff, RotationRadians = effect.RotationRadians,
            Point = effect.Point, Direction = effect.Direction,
        };

    internal static ViewportContours Read(rhino_mode_iso effect)
        => new() {
            Enabled = true, Mode = (IsoDrawMode)effect.mode, Frequency = effect.frequency, Bands = toSeq(effect.bands[..effect.used_band_count].ToArray()).Map(Native.Argb).Strict(),
            GapColor = Native.Argb(effect.gap_color), GapSize = effect.gap_size, DiscardGap = Some(effect.discard_gap), Falloff = effect.falloff,
            RotationRadians = effect.rotation_radians, Point = effect.point, Direction = effect.direction,
        };

    internal rhino_mode_iso Lowered() {
        ReadOnlySpan<rhino_color> colors = [.. Bands.IfNone([]).Map(Native.Argb)];
        rhino_mode_iso effect = new() {
            mode = (int)Mode.IfNone(default(IsoDrawMode)), frequency = Frequency.IfNone(0), used_band_count = colors.Length, gap_color = Native.Argb(GapColor.IfNone(Color.Empty)),
            gap_size = GapSize.IfNone(0d), discard_gap = DiscardGap.IfNone(noneValue: false), falloff = Falloff.IfNone(0d),
            rotation_radians = RotationRadians.IfNone(0d), point = Point.IfNone(Point3d.Origin), direction = Direction.IfNone(Vector3d.ZAxis),
        };
        Span<rhino_color> bands = effect.bands;
        colors[..int.Min(colors.Length, bands.Length)].CopyTo(bands);
        return effect;
    }

    internal ViewportContours Implied() => this with { Enabled = Enabled || Conversions.Present(this != new ViewportContours(), value: true) };
}

// --- [PAINTING]

public enum PaintingMedium {
    Watercolor,
    Oil,
    Charcoal,
    Pastel,
}

[AttributeUsage(AttributeTargets.Property)]
internal sealed class MediumAttribute(PaintingMedium medium) : Attribute {
    public PaintingMedium Medium { get; } = medium;
}

public enum PaintingTone {
    Off,
    Sepia,
    Newsprint,
    Vintage,
}

public sealed record ViewportPainting {
    private static readonly ViewportPainting s_empty = new();

    public Option<bool> Enabled { get; init; }
    public Option<PaintingMedium> Medium { get; init; }
    public Option<PaintingTone> Tone { get; init; }

    [Display(Name = "Tone before painting")] public Option<bool> ToneBeforePaint { get; init; }

    public Option<bool> Details { get; init; }
    public Option<bool> Outlines { get; init; }
    public Option<bool> Coloring { get; init; }

    [Display(Name = "Color bands")] public Option<bool> Bands { get; init; }

    public Option<bool> Grayscale { get; init; }
    public Option<bool> Tinted { get; init; }
    public Option<bool> Paint { get; init; }
    public Option<bool> Ink { get; init; }

    [Display(Name = "Burn-in")] public Option<bool> Burn { get; init; }

    public Option<bool> BurnOnly { get; init; }
    public Option<bool> Comic { get; init; }

    [Display(Name = "Line color")] public Option<Color> Color { get; init => field = value.Unnamed(); }

    public Option<Color> BurnFill { get; init => field = value.Unnamed(); }

    [Display(Name = "Line width")] public Option<float> Thickness { get; init; }

    [Display(Name = "Line darkness")] public Option<float> Weight { get; init; }

    [Display(Name = "Number of color bands")] public Option<float> Levels { get; init; }

    [Display(Name = "Band contrast")] public Option<float> Intensity { get; init; }

    [Display(Name = "Softness")] public Option<float> Bleed { get; init; }

    [Display(Name = "Exposure")] public Option<float> ColorAdjust { get; init; }

    [Range(0d, 1d)][Display(Name = "Line color alpha")] public Option<float> ColorMag { get; init; }

    [Range(0d, 3d)] public Option<float> BurnStrength { get; init; }

    [Range(0d, 2d)] public Option<float> BurnGlow { get; init; }

    [Display(Name = "Detail threshold")] public Option<float> Threshold { get; init; }

    [Range(0d, 1d)] public Option<float> ToneStrength { get; init; }

    [Range(0.25d, 3d)] public Option<float> Contrast { get; init; }

    [Range(0d, 3d)] public Option<float> Saturation { get; init; }

    [Range(0.25d, 3d)] public Option<float> Brightness { get; init; }

    [Range(0d, 2d)] public Option<float> ComicHatching { get; init; }

    [Range(0d, 3d)] public Option<float> ComicGrit { get; init; }

    [Range(0d, 1d)][Display(Name = "Comic sketchiness")] public Option<float> ComicSketch { get; init; }

    [Range(0d, 1d)][Display(Name = "Comic shade hatching")] public Option<float> ComicShade { get; init; }

    [Range(0d, 1d)][Display(Name = "Comic sky hatching")] public Option<float> ComicSky { get; init; }

    [Medium(PaintingMedium.Watercolor)] public Option<Color> WatercolorSkyTop { get; init => field = value.Unnamed(); }
    [Medium(PaintingMedium.Watercolor)] public Option<Color> WatercolorSkyBottom { get; init => field = value.Unnamed(); }

    [Medium(PaintingMedium.Watercolor)][Range(0d, 1.5d)] public Option<float> WatercolorPigment { get; init; }

    [Medium(PaintingMedium.Watercolor)][Range(0d, 1d)] public Option<float> WatercolorWashSteps { get; init; }

    [Medium(PaintingMedium.Watercolor)][Range(0d, 2d)] public Option<float> WatercolorBleed { get; init; }

    [Medium(PaintingMedium.Watercolor)][Range(0d, 2d)] public Option<float> WatercolorTexture { get; init; }

    [Medium(PaintingMedium.Watercolor)][Range(0d, 1d)] public Option<float> WatercolorPencilLines { get; init; }

    [Medium(PaintingMedium.Watercolor)][Range(0d, 2d)] public Option<float> WatercolorLineStrength { get; init; }

    [Medium(PaintingMedium.Watercolor)][Range(0d, 1d)][Display(Name = "Watercolor paper grain")] public Option<float> WatercolorPaper { get; init; }

    [Medium(PaintingMedium.Watercolor)][Range(0d, 3d)] public Option<float> WatercolorSplatter { get; init; }

    [Medium(PaintingMedium.Watercolor)][Range(0.25d, 2d)] public Option<float> WatercolorSplatterReach { get; init; }

    [Medium(PaintingMedium.Watercolor)][Range(0d, 2d)][Display(Name = "Watercolor deckled edge")] public Option<float> WatercolorDeckle { get; init; }

    [Medium(PaintingMedium.Watercolor)][Range(0d, 2d)] public Option<float> WatercolorBackground { get; init; }

    [Medium(PaintingMedium.Watercolor)][Range(0d, 1d)] public Option<float> WatercolorLooseness { get; init; }

    [Medium(PaintingMedium.Oil)][Range(0.5d, 2.5d)][Display(Name = "Oil brush size")] public Option<float> OilBrush { get; init; }

    [Medium(PaintingMedium.Oil)][Range(0d, 2d)][Display(Name = "Oil relief")] public Option<float> OilImpasto { get; init; }

    [Medium(PaintingMedium.Oil)][Range(0.5d, 4d)][Display(Name = "Oil bristles")] public Option<float> OilBristle { get; init; }

    [Medium(PaintingMedium.Oil)][Range(0d, 2d)] public Option<float> OilLooseness { get; init; }

    [Medium(PaintingMedium.Oil)][Range(0d, 2d)][Display(Name = "Oil color richness")] public Option<float> OilRichness { get; init; }

    [Medium(PaintingMedium.Oil)][Range(0d, 2d)] public Option<float> OilDetail { get; init; }

    [Medium(PaintingMedium.Oil)][Range(0d, 1d)][Display(Name = "Oil canvas texture")] public Option<float> OilCanvas { get; init; }

    [Medium(PaintingMedium.Charcoal)][Range(0d, 2d)] public Option<float> CharcoalHatching { get; init; }

    [Medium(PaintingMedium.Charcoal)][Range(0d, 2d)] public Option<float> CharcoalSmudge { get; init; }

    [Medium(PaintingMedium.Charcoal)][Range(0d, 2d)][Display(Name = "Charcoal line weight")] public Option<float> CharcoalLines { get; init; }

    [Medium(PaintingMedium.Charcoal)][Range(0d, 1d)] public Option<float> CharcoalPaper { get; init; }

    [Medium(PaintingMedium.Charcoal)][Range(0d, 2d)][Display(Name = "Charcoal paper texture")] public Option<float> CharcoalTexture { get; init; }

    [Medium(PaintingMedium.Pastel)][Range(0d, 1d)] public Option<float> PastelLooseness { get; init; }

    [Medium(PaintingMedium.Pastel)][Range(0d, 3d)] public Option<float> PastelPaper { get; init; }

    [Medium(PaintingMedium.Pastel)][Range(0d, 2d)][Display(Name = "Pastel paper texture")] public Option<float> PastelTexture { get; init; }

    internal ViewportPainting Implied() {
        bool stated = this != s_empty;
        Option<PaintingMedium> medium = Medium || (stated ? Differences.Between(s_empty, this).Rows.Choose(static row => ModeSettings.Media.Find(row.Key)).Head : None);
        return this with { Enabled = Enabled || Conversions.Present(stated, value: true), Medium = medium, Paint = Paint || medium.Map(static _ => true) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StyleColors {
    extension(Option<Color> color) {
        internal Option<Color> Unnamed() => color.Map(static held => held.Unnamed());
    }

    extension(Color color) {
        internal Color Unnamed() => color.IsEmpty ? color : Color.FromArgb(color.ToArgb());

        internal Color Shifted(Unicolour from, Unicolour to) {
            (double light, double a, double b) = RhinoTheme.ToUnicolour(color).Oklab;
            (double oldLight, double oldA, double oldB) = from.Oklab;
            (double newLight, double newA, double newB) = to.Oklab;
            return from.Equals(to) ? color : RhinoTheme.ToColor(new Unicolour(ColourSpace.Oklab, light + newLight - oldLight, a + newA - oldA, b + newB - oldB));
        }
    }
}
