using System.Collections.Generic;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportStyle {
    private sealed record Stated(Property<ViewportStyle> Field, ViewportStyle Style) : IShapeReader<Option<Func<ViewportStyle, Fin<ViewportStyle>>>> {
        public Option<Func<ViewportStyle, Fin<ViewportStyle>>> Read<T>() where T : notnull
            => Field is Property<ViewportStyle, T> field
                ? from value in field.Read(Style).Filter(static held => !EqualityComparer<T>.Default.Equals(held, default))
                  from write in field.Write
                  select new Func<ViewportStyle, Fin<ViewportStyle>>(target => write(target, value))
                : None;
    }

    private static readonly ViewportStyle s_empty = new();

    public ViewportBackground Background { get; init; } = new();
    public ViewportFace Front { get; init; } = new();
    public ViewportFace Back { get; init; } = new();
    public ViewportLighting Lighting { get; init; } = new();
    public ViewportShadows Shadows { get; init; } = new();
    public ViewportGround Ground { get; init; } = new();
    public ViewportWorkflow Workflow { get; init; } = new();
    public ViewportGrid Grid { get; init; } = new();
    public ViewportLines Lines { get; init; } = new();
    public ViewportIsocurves Isocurves { get; init; } = new();
    public ViewportSection Section { get; init; } = new();
    public ViewportLocked Locked { get; init; } = new();
    public ViewportScene Scene { get; init; } = new();
    public ViewportRendering Rendering { get; init; } = new();
    public ViewportEffects Effects { get; init; } = new();
    public ViewportContours Contours { get; init; } = new();
    public ViewportParallelLines ParallelLines { get; init; } = new();
    public ViewportPainting Painting { get; init; } = new();

    // --- [FIELDS]

    public static Seq<Property<ViewportStyle>> Fields => Property.Derived<ViewportStyle>();

    public Seq<Property<ViewportStyle>> Changes() => Writes().Map(static row => row.Field);

    public ViewportStyle Without(Property<ViewportStyle> field) => Written(Writes().Filter(row => row.Field.Key != field.Key), s_empty);

    public static ViewportStyle operator +(ViewportStyle basis, ViewportStyle over) => Written(over.Implied().Writes(), basis);

    private Seq<(Property<ViewportStyle> Field, Func<ViewportStyle, Fin<ViewportStyle>> Write)> Writes()
        => Fields.Choose(field => field.Open(new Stated(field, this)).Map(write => (field, write))).Strict();

    private static ViewportStyle Written(Seq<(Property<ViewportStyle> Field, Func<ViewportStyle, Fin<ViewportStyle>> Write)> rows, ViewportStyle onto)
        => rows.Fold(onto, static (held, row) => row.Write(held).ThrowIfFail());

    private ViewportStyle Implied()
        => this with {
            Background = Background.Implied(),
            Front = Front.Implied(),
            Back = Back.Implied(),
            Lighting = Lighting.Implied(),
            Shadows = Shadows.Implied(),
            Ground = Ground.Implied(),
            Workflow = Workflow.Implied(),
            Grid = Grid.Implied(),
            Lines = Lines.Each(static line => line.Implied()),
            Isocurves = Isocurves.Implied(),
            Section = Section.Implied(),
            Locked = Locked.Implied(),
            Scene = Scene with { Transparent = Scene.Transparent || Front.Material.Clear || Back.Material.Clear },
            Contours = Contours.Implied(),
            ParallelLines = ParallelLines.Implied(),
            Painting = Painting.Implied(),
        };

    // --- [MODES]

    public static IO<ViewportStyle> Read(DisplayModeDescription draft)
        => (from rows in ModeStore.Rows(draft)
            from runtime in Native.Available
                ? from rendering in IO.lift(() => DisplayModes.ReadRendering(draft).Map(ViewportRendering.Read))
                  from contours in IO.lift(() => DisplayModes.ReadIso(draft).Map(ViewportContours.Read))
                  from lights in DisplayModes.LightRig(draft, static held => IO.pure(ViewportLight.Read(held)))
                  select (Rendering: rendering, Contours: contours, Lights: lights)
                : IO.pure((Rendering: new ViewportRendering(), Contours: new ViewportContours(), Lights: Option<Seq<ViewportLight>>.None))
            from style in IO.lift(() => Read(draft.DisplayAttributes, rows))
            select style with {
                Lighting = style.Lighting with { Lights = runtime.Lights },
                Rendering = runtime.Rendering,
                Contours = runtime.Contours,
            }).OnMainThread;

    private static ViewportStyle Read(DisplayPipelineAttributes attributes, ModeTable rows)
        => new() {
            Background = ViewportBackground.Read(attributes), Front = ViewportFace.ReadFront(attributes), Back = ViewportFace.ReadBack(attributes),
            Lighting = ViewportLighting.Read(attributes), Shadows = ViewportShadows.Read(attributes), Ground = ViewportGround.Read(attributes),
            Workflow = ViewportWorkflow.Read(attributes), Grid = ViewportGrid.Read(attributes), Lines = ViewportLines.Read(attributes, rows),
            Isocurves = ViewportIsocurves.Read(attributes), Section = ViewportSection.Read(attributes), Locked = ViewportLocked.Read(attributes),
            Scene = ViewportScene.Read(attributes), Effects = ViewportEffects.Read(attributes), ParallelLines = ViewportParallelLines.Read(rows),
            Painting = ViewportPainting.Read(rows),
        };

    public DisplayModeAppearance Appearance() {
        ViewportStyle stated = Implied();
        return stated == s_empty ? DisplayModeAppearance.Empty : new DisplayModeAppearance([
            Step.Write<DisplayModeDescription>(draft => IO.lift(() => stated.Apply(draft.DisplayAttributes))),
            .. stated.Lighting.Lights.Map(static lights => DisplayModes.Lit(lights)).ToSeq(),
            .. stated.Rendering.Steps(),
            .. stated.Contours.Steps(),
        ], stated.Lines.Rows().AddOrUpdateRange(stated.ParallelLines.Rows().AsIterable()).AddOrUpdateRange(stated.Painting.Rows().AsIterable())) {
            Runtime = stated.Rendering.Runtime | stated.Effects.Runtime | stated.Contours.Runtime,
        };
    }

    private Fin<Unit> Apply(DisplayPipelineAttributes attributes) {
        Background.Apply(attributes);
        Front.ApplyFront(attributes);
        Back.ApplyBack(attributes);
        Lighting.Apply(attributes);
        Shadows.Apply(attributes);
        Ground.Apply(attributes);
        Workflow.Apply(attributes);
        Grid.Apply(attributes);
        Isocurves.Apply(attributes);
        Section.Apply(attributes);
        Locked.Apply(attributes);
        Scene.Apply(attributes);
        Effects.Apply(attributes);
        return Lines.Apply(attributes);
    }

    // --- [PALETTE]

    public StylePalette Palette()
        => new(
            Background.TopLeft.IfNone(Color.White).ToUnicolour(),
            (Lines.Ink || Section.EdgeColor || Shadows.Color).IfNone(Color.Black).ToUnicolour()) {
            Horizon = Background.BottomLeft.Filter(color => Background.TopLeft != Some(color)).Map(static color => color.ToUnicolour()),
            Surface = Front.Shown.Map(static color => color.ToUnicolour()),
            Accent = Section.Fill.Map(static color => color.ToUnicolour()),
        };

    public ViewportStyle Recolored(StylePalette palette, double weight = 1d, bool ambient = false) {
        StylePalette seed = Palette();
        Option<Color> Inked(Option<Color> color) => color.Map(held => held.Shifted(seed.Ink, palette.Ink));
        Option<Color> Papered(Option<Color> color) => color.Map(held => held.Shifted(seed.Paper, palette.Paper));
        Option<Color> Lowered(Option<Color> color) => color.Map(held => held.Shifted(seed.Horizon.IfNone(seed.Paper), palette.Horizon.IfNone(palette.Paper)));
        Option<Color> ink = Conversions.Present(!palette.Ink.Equals(seed.Ink), palette.Ink).Map(static color => color.ToColor());
        ViewportLineStyle Drawn(ViewportLineStyle line) => line with {
            Color = line.IsFixed ? Inked(line.Color) : line.Color,
            Pixels = line.Pixels.Map(pixels => float.Max(0.25f, float.Round(pixels * (float)weight, 2, MidpointRounding.AwayFromZero))),
            ObjectScale = line.ObjectScale.Map(scale => scale * (float)weight),
        };
        return this with {
            Background = Background with {
                TopLeft = Papered(Background.TopLeft),
                TopRight = Papered(Background.TopRight),
                BottomLeft = Lowered(Background.BottomLeft),
                BottomRight = Lowered(Background.BottomRight),
            },
            Front = palette.Surface.Filter(color => !seed.Surface.Exists(color.Equals)).Map(static color => color.ToColor()).Map(Front.Painted).IfNone(Front),
            Lines = Lines.Each(line => line.IsFixed || line.IsHidden ? Drawn(line) : ink.Map(color => Drawn(line) with { Color = color, ColorSource = None, Darkening = None }).IfNone(() => Drawn(line)))
                with { Curves = Drawn(Lines.Curves) },
            Section = Section with {
                EdgeColor = Inked(Section.EdgeColor),
                Fill = palette.Accent.Map(static color => color.ToColor()) || Section.Fill,
                EdgePixels = Section.EdgePixels.Map(pixels => int.Max(1, (int)double.Round(pixels * weight, MidpointRounding.AwayFromZero))),
            },
            Lighting = ambient ? Lighting with { Ambient = Inked(Lighting.Ambient) || Some(palette.Ink.ToColor()) } : Lighting,
            Shadows = Shadows with { Color = Inked(Shadows.Color) },
        };
    }
}
