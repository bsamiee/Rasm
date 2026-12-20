using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Display.Styles;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Wacton.Unicolour;

namespace Darkroom.Styles;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record StylePalette(Unicolour Paper, Unicolour Ink) {
    public Option<Unicolour> Horizon { get; init; }
    public Option<Unicolour> Surface { get; init; }
    public Option<Unicolour> Accent { get; init; }
}

internal sealed record StyleShadow([property: Range(0, 100)] int Strength, [property: Range(0d, 16d)] double Softness);

internal sealed record StyleProfile(
    bool Technical,
    bool Painted,
    bool Halftone,
    bool DocumentSections,
    bool LockedGhost);

internal sealed record VisualStyle(string Name, Guid Basis, ViewportStyle Style) {
    internal static StyleSlot<StylePalette> Palette { get; } = new();
    internal static StyleSlot<double> Pen { get; } = new();
    internal static StyleSlot<ViewportMaterial> Finish { get; } = new();
    internal static StyleSlot<StyleShadow> Shade { get; } = new();
    internal static StyleSlot<bool> AmbientLinked { get; } = new();

    public Option<Guid> Identity { get; init; }
    public Option<DisplayModeBasis> Inheritance { get; init; }
    public bool LinkAmbient { get; init; }

    internal DisplayModeDefinition Mode => Style.Mode(Name, Basis, Inheritance) with { Identity = Identity, InMenu = Identity.IsSome };

    // --- [READING]

    internal static IO<VisualStyle> Registered(Guid id, string name)
        => from rows in DisplayModes.Keys(id)
           from held in DisplayModes.With(id, draft => IO.lift(() => Read(draft.DisplayAttributes, rows)))
           select new VisualStyle(name, id, held) {
               Inheritance = Some(DisplayModeBasis.Registered),
           }.Linked();

    private static ViewportStyle Read(DisplayPipelineAttributes attributes, ModeTable table) {
        ViewportStyle style = new ViewportStyle()
            .With(ViewportStyle.Front, ViewportFace.ReadFront(attributes))
            .With(ViewportStyle.Back, ViewportFace.ReadBack(attributes))
            .With(ViewportStyle.Curves, ViewportCurve.Read(attributes))
            .With(ViewportStyle.Shadows, ViewportShadows.Read(attributes))
            .With(ViewportStyle.Section, ViewportSection.Read(attributes))
            .With(ViewportStyle.Lighting, ViewportLighting.Read(attributes))
            .With(ViewportStyle.Ground, ViewportGround.Read(attributes))
            .With(ViewportStyle.Grid, ViewportGrid.Read(attributes))
            .With(ViewportStyle.Scene, ViewportScene.Read(attributes))
            .With(ViewportStyle.LinearWorkflow, ViewportWorkflow.Read(attributes))
            .With(ViewportStyle.LockedObjects, ViewportLocked.Read(attributes))
            .With(ViewportStyle.FrontFinish, ViewportMaterial.Read(attributes.FrontMaterial));
        float dither = attributes.GetDitherTransparencyEffect();
        ViewportStyle dithered = dither > 0f ? style.With(ViewportStyle.Dither, dither) : style;
        ViewportStyle hatched = ParallelLineShading.Enabled.Read(table).Exists(static on => on)
            ? dithered.With(ViewportStyle.ParallelLines, new ParallelLineShading(
                ParallelLineShading.Width.Read(table).IfNone(1),
                ParallelLineShading.Separation.Read(table).IfNone(5),
                ParallelLineShading.Rotation.Read(table).IfNone(23)))
            : dithered;
        ViewportPainting painting = ViewportPainting.Read(table);
        ViewportStyle painted = painting.Enabled.Exists(static on => on) ? hatched.With(ViewportStyle.Painting, painting) : hatched;
        ViewportStyle physical = toSeq(Enum.GetValues<ViewportLine>()).Fold(painted, (held, line) => {
            ViewportLineStyle stroke = ViewportLineStyle.Read(attributes, line);
            return stroke.Visible.Exists(static shown => shown) ? held.With(ViewportStyle.Line(line), stroke) : held;
        });
        ViewportStyle technical = toSeq(TechnicalLine.Items).Fold(physical, (held, line) => {
            ViewportTechnicalLine stroke = ViewportTechnicalLine.Read(attributes, table, line);
            return stroke.Visible.Exists(static shown => shown) ? held.With(ViewportStyle.Line(line), stroke) : held;
        });
        return attributes.FillMode switch {
            DisplayPipelineAttributes.FrameBufferFillMode.SolidColor or DisplayPipelineAttributes.FrameBufferFillMode.Gradient2Color or
                DisplayPipelineAttributes.FrameBufferFillMode.Gradient4Color => technical.With(ViewportStyle.Background, ViewportBackground.Read(attributes)),
            _ => technical,
        };
    }

    // --- [COMPOSITION]

    internal VisualStyle Styled(ViewportStyle style) => this with { Style = Style + style };

    internal VisualStyle Linked() {
        Option<ViewportBackground> background = Style.Read(ViewportStyle.Background);
        Option<ViewportFace> front = Style.Read(ViewportStyle.Front);
        Option<ViewportEdges> lines = Style.Read(ViewportStyle.Lines);
        Option<ViewportCurve> curves = Style.Read(ViewportStyle.Curves);
        Option<ViewportShadows> shadows = Style.Read(ViewportStyle.Shadows);
        Option<ViewportSection> section = Style.Read(ViewportStyle.Section);
        Option<ViewportLighting> lighting = Style.Read(ViewportStyle.Lighting);
        Seq<(TechnicalLine Line, ViewportTechnicalLine Stroke)> technical = toSeq(TechnicalLine.Items).Choose(line =>
            Style.Read(ViewportStyle.Line(line)).Map(stroke => (line, stroke))).Strict();
        Seq<(ViewportLine Line, ViewportLineStyle Stroke)> physical = toSeq(Enum.GetValues<ViewportLine>()).Choose(line =>
            Style.Read(ViewportStyle.Line(line)).Map(stroke => (line, stroke))).Strict();
        Color ink = (technical.Choose(static entry => entry.Stroke.Color).Head
            || physical.Choose(static entry => entry.Stroke.Color).Head
            || lines.Bind(static edges => edges.Surface.Map(static stroke => stroke.Color))
            || curves.Filter(static curve => !curve.UseObjectColor.Exists(static used => used)).Bind(static curve => curve.Color)
            || section.Bind(static cut => cut.Edge.Map(static stroke => stroke.Color))
            || shadows.Bind(static shadow => shadow.Color))
            .IfNone(Color.FromArgb(36, 40, 46));
        StylePalette seed = new(background.Map(static paper => Read(paper.TopLeft)).IfNone(() => Read(Color.White)), Read(ink)) {
            Horizon = background.Filter(static paper => paper.TopLeft != paper.BottomLeft).Map(static paper => Read(paper.BottomLeft)),
            Surface = front.Bind(static face => face switch {
                ViewportFace.Solid solid => Some(Read(solid.Color)),
                ViewportFace.Material material => material.Surface.Diffuse.Map(Read),
                ViewportFace.ObjectColor or ViewportFace.Assigned or ViewportFace.MatchFront or ViewportFace.Culled => None,
            }),
            Accent = section.Bind(static cut => cut.Fill.Map(Read)),
        };
        ViewportStyle linked = Style.With(Palette, seed).With(Pen, 1d).With(AmbientLinked, LinkAmbient);
        linked = background.Map(paper => linked.Linked(ViewportStyle.Background, Palette, next => new ViewportBackground(
            Shift(paper.TopLeft, seed.Paper, next.Paper),
            Shift(paper.BottomLeft, seed.Horizon.IfNone(seed.Paper), next.Horizon.IfNone(next.Paper)),
            Shift(paper.TopRight, seed.Paper, next.Paper),
            Shift(paper.BottomRight, seed.Horizon.IfNone(seed.Paper), next.Horizon.IfNone(next.Paper)))))
            .IfNone(linked);
        linked = front.Match(
            Some: face => face switch {
                ViewportFace.Material material => linked.With(Finish, material.Surface)
                    .Linked(ViewportStyle.Front, Finish, Palette, (surface, palette) =>
                        new ViewportFace.Material(surface with {
                            Diffuse = palette.Surface.Map(Drawing) || surface.Diffuse,
                            UseObjectColor = palette.Surface.IsSome && !palette.Surface.Exists(color => seed.Surface.Exists(color.Equals))
                                ? Some(value: false)
                                : surface.UseObjectColor,
                        })),
                ViewportFace.Solid solid => linked.Linked(ViewportStyle.Front, Palette,
                    palette => new ViewportFace.Solid(palette.Surface.Map(Drawing).IfNone(solid.Color))),
                ViewportFace.ObjectColor or ViewportFace.Assigned or ViewportFace.MatchFront or ViewportFace.Culled => linked,
            },
            None: () => linked);
        linked = lines.Map(edges => linked.Linked(ViewportStyle.Lines, Palette, Pen, (palette, weight) => edges with {
            Surface = Stroke(edges.Surface, seed, palette, weight),
            NakedSurface = Stroke(edges.NakedSurface, seed, palette, weight),
            Mesh = Stroke(edges.Mesh, seed, palette, weight),
            NakedMesh = Stroke(edges.NakedMesh, seed, palette, weight),
            NonmanifoldMesh = Stroke(edges.NonmanifoldMesh, seed, palette, weight),
            MeshWires = Stroke(edges.MeshWires, seed, palette, weight),
            SmoothSubD = Stroke(edges.SmoothSubD, seed, palette, weight),
            CreaseSubD = Stroke(edges.CreaseSubD, seed, palette, weight),
            BoundarySubD = Stroke(edges.BoundarySubD, seed, palette, weight),
            NonmanifoldSubD = Stroke(edges.NonmanifoldSubD, seed, palette, weight),
        })).IfNone(linked);
        linked = physical.Fold(linked, (style, entry) => style.Linked(ViewportStyle.Line(entry.Line), Palette, Pen,
            (palette, weight) => entry.Stroke with {
                Color = Ink(entry.Stroke.Color, seed.Ink, palette.Ink),
                Pixels = entry.Stroke.Pixels.Map(pixels => float.Max(0.25f, float.Round(pixels * (float)weight, 2, MidpointRounding.AwayFromZero))),
                ObjectScale = entry.Stroke.ObjectScale.Map(scale => scale * (float)weight),
            }));
        linked = technical.Fold(linked, (style, entry) => style.Linked(ViewportStyle.Line(entry.Line), Palette, Pen,
            (palette, weight) => entry.Stroke with {
                Color = Ink(entry.Stroke.Color, seed.Ink, palette.Ink),
                Pixels = entry.Stroke.Pixels.Map(pixels => Width(pixels, weight)),
                UseObjectColor = palette.Ink.Equals(seed.Ink) ? entry.Stroke.UseObjectColor : Some(value: false),
            }));
        linked = curves.Map(curve => linked.Linked(ViewportStyle.Curves, Palette, Pen, (palette, weight) => curve with {
            Color = curve.UseObjectColor.Exists(static used => used) ? curve.Color : curve.Color.Map(color => Shift(color, seed.Ink, palette.Ink)),
            Pixels = curve.Pixels.Map(pixels => Width(pixels, weight)),
            ObjectScale = curve.ObjectScale.Map(scale => scale * (float)weight),
        })).IfNone(linked);
        linked = section.Map(cut => linked.Linked(ViewportStyle.Section, Palette, Pen, (palette, weight) => cut with {
            Edge = Stroke(cut.Edge, seed, palette, weight),
            Fill = palette.Accent.Map(Drawing) || cut.Fill,
        })).IfNone(linked);
        linked = lighting.Map(light => linked.Linked(ViewportStyle.Lighting, Palette, AmbientLinked, (palette, linkAmbient) =>
            linkAmbient
                ? light with {
                    Ambient = !LinkAmbient
                        ? Some(Drawing(palette.Ink))
                        : light.Ambient.Map(color => Shift(color, seed.Ink, palette.Ink)) || Some(Drawing(palette.Ink)),
                }
                : light)).IfNone(linked);
        return this with {
            Style = shadows.Filter(static shadow => shadow.Intensity.IsSome || shadow.Blur.IsSome).Map(shadow =>
                linked.With(Shade, new StyleShadow(shadow.Intensity.IfNone(0), shadow.Blur.IfNone(0d)))
                    .Linked(ViewportStyle.Shadows, Shade, Palette, (contrast, palette) => shadow with {
                        Intensity = contrast.Strength,
                        Blur = contrast.Softness,
                        SoftEdgeQuality = shadow.SoftEdgeQuality.Map(value => int.Clamp(
                            value + (int)double.Round(contrast.Softness - shadow.Blur.IfNone(0d), MidpointRounding.AwayFromZero), 0, 12)),
                        Color = shadow.Color.Map(color => Shift(color, seed.Ink, palette.Ink)),
                    })).IfNone(linked),
        };
    }

    internal StyleProfile Profile(bool isTechnical) {
        bool painted = Style.Read(ViewportStyle.Painting).Exists(static paint => paint.Enabled.Exists(static on => on));
        bool halftone = Style.Read(ViewportStyle.ParallelLines).IsSome;
        bool documentSections = Style.Read(ViewportStyle.Section).Exists(static cut => cut.FromObjects.Exists(static used => used));
        bool lockedGhost = Style.Read(ViewportStyle.LockedObjects).Exists(static locked => locked.Ghost.Exists(static on => on));
        return new(isTechnical, painted, halftone, documentSections, lockedGhost);
    }

    // --- [COLOR]

    internal static Unicolour Read(Color color) => new(ColourSpace.Rgb255, color.R, color.G, color.B);

    internal static Color Drawing(Unicolour color) {
        Rgb255 rgb = color.Rgb.Byte255.Clipped;
        return Color.FromArgb(rgb.R, rgb.G, rgb.B);
    }

    private static Color Shift(Color color, Unicolour baseline, Unicolour target) {
        (double light, double a, double b) = Read(color).GetRepresentation(ColourSpace.Oklab);
        (double oldLight, double oldA, double oldB) = baseline.GetRepresentation(ColourSpace.Oklab);
        (double newLight, double newA, double newB) = target.GetRepresentation(ColourSpace.Oklab);
        return baseline.Equals(target) ? color : Drawing(new(ColourSpace.Oklab, light + newLight - oldLight, a + newA - oldA, b + newB - oldB));
    }

    private static int Width(int pixels, double weight) => int.Max(1, (int)double.Round(pixels * weight, MidpointRounding.AwayFromZero));

    private static Option<Color> Ink(Option<Color> original, Unicolour source, Unicolour target)
        => original.Map(color => Shift(color, source, target))
            || Conversions.Present(!source.Equals(target), Drawing(target));

    private static Option<ViewportStroke> Stroke(Option<ViewportStroke> stroke, StylePalette basis, StylePalette palette, double weight)
        => stroke.Map(value => new ViewportStroke(Shift(value.Color, basis.Ink, palette.Ink), Width(value.Pixels, weight)));
}
