using System.Globalization;
using Darkroom.Interface.Grading;
using Darkroom.Styles;
using Rasm.RhinoCommon.Display.Styles;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rhino.Display;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [EDITOR] --------------------------------------------------------------------------

internal static class ViewportStyleEditor {
    private static readonly Seq<(StyleFaceMode Value, string Label)> s_faces = [
        (StyleFaceMode.Assigned, "Style.Face.Assigned"),
        (StyleFaceMode.Material, "Style.Face.Material"),
        (StyleFaceMode.Solid, "Style.Face.Solid"),
        (StyleFaceMode.ObjectColor, "Style.Face.ObjectColor"),
        (StyleFaceMode.Culled, "Style.Face.Culled"),
    ];
    private static readonly Seq<(DisplayPipelineAttributes.LightingSchema Value, string Label)> s_lights = [
        (DisplayPipelineAttributes.LightingSchema.None, "Style.Light.None"),
        (DisplayPipelineAttributes.LightingSchema.DefaultLighting, "Style.Light.DefaultLighting"),
        (DisplayPipelineAttributes.LightingSchema.SceneLighting, "Style.Light.SceneLighting"),
        (DisplayPipelineAttributes.LightingSchema.CustomLighting, "Style.Light.CustomLighting"),
        (DisplayPipelineAttributes.LightingSchema.AmbientOcclusion, "Style.Light.AmbientOcclusion"),
    ];
    private static readonly Seq<(DisplayPipelineAttributes.LinearWorkflowUsages Value, string Label)> s_workflows = [
        (DisplayPipelineAttributes.LinearWorkflowUsages.ByDocument, "Style.Workflow.ByDocument"),
        (DisplayPipelineAttributes.LinearWorkflowUsages.Custom, "Style.Workflow.Custom"),
    ];
    private static readonly Seq<(PointStyle Value, string Label)> s_pointStyles = [
        (PointStyle.Simple, "Style.PointStyle.Square"),
        (PointStyle.RoundSimple, "Style.PointStyle.Circle"),
        (PointStyle.VariableDot, "Style.PointStyle.SolidSquare"),
        (PointStyle.RoundDot, "Style.PointStyle.SolidCircle"),
        (PointStyle.Diamond, "Style.PointStyle.Diamond"),
    ];
    private static readonly Seq<(PaintingMedium Value, string Label)> s_mediums = [
        (PaintingMedium.Watercolor, "Style.Medium.Watercolor"),
        (PaintingMedium.Oil, "Style.Medium.Oil"),
        (PaintingMedium.Charcoal, "Style.Medium.Charcoal"),
        (PaintingMedium.Pastel, "Style.Medium.Pastel"),
    ];
    private static readonly Seq<(PaintingTone Value, string Label)> s_tones = [
        (PaintingTone.Off, "Style.Tone.Off"),
        (PaintingTone.Sepia, "Style.Tone.Sepia"),
        (PaintingTone.Newsprint, "Style.Tone.Newsprint"),
        (PaintingTone.Vintage, "Style.Tone.Vintage"),
    ];

    internal static Option<View> Body(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form)
        => from comparison in room.View.ViewportComparison
           from active in comparison.Active(room)
           select Drawn(room, comparison, active, layout.Axis, form);

    private static View Drawn(DarkroomState room, ViewportComparison comparison, StyleVariation active, PhysicalAxis axis, Form<DarkroomState> form) {
        CultureInfo culture = form.State.Format.Culture;
        Key scopeKey = DarkroomInterface.KeyOf(active.Id);
        bool isTechnical = comparison.Styles.Find(held => held.Id == active.Source.Basis).Exists(static held => held.IsTechnical);
        bool saved = comparison.IsSaved(active.Id);
        StyleEdits shown = active.Display;
        StyleProfile profile = active.Style.Profile(isTechnical);
        StylePalette defaultPalette = active.Inherited.Palette.IfNone(static () => new StylePalette(new Unicolour("#FFFFFF"), new Unicolour("#24282E")));
        StyleShadow defaultShade = active.Inherited.Shade.IfNone(static () => new StyleShadow(45, 5d));

        Option<StyleVariation> Draft(DarkroomState state)
            => state.View.ViewportComparison.Bind(styles => styles.Active(state)).Filter(draft => draft.Id == active.Id);

        DarkroomState Mutated(DarkroomState state, Func<StyleEdits, StyleEdits> change)
            => state with {
                View = state.View with {
                    StyleVariations = state.View.StyleVariations.Exists(draft => draft.Id == active.Id)
                        ? state.View.StyleVariations.Map(draft => draft.Id == active.Id ? draft.Revise(change) : draft).Strict()
                        : active.Revise(change).Cons(state.View.StyleVariations),
                },
            };

        Option<(Command<DarkroomState>, Func<DarkroomState, bool>)> ResetField(Func<StyleEdits, bool> changed, Func<StyleEdits, StyleEdits> reset)
            => Some<(Command<DarkroomState>, Func<DarkroomState, bool>)>((Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Style.FieldReset"), state => Mutated(state, reset)) with {
                Name = None,
                Help = DarkroomWords.Write(culture, "Style.FieldReset"),
                Icon = DarkroomPanes.IconFor("Undo"),
                Shown = state => Draft(state).Exists(draft => changed(draft.Edits)),
            }, static _ => false));

        Property<DarkroomState, T> Prop<T>(string key, string labelKey, Func<StyleEdits, Option<T>> read,
            Func<StyleEdits, T, StyleEdits> write, Func<Domain<T>> domain) where T : notnull
            => new(new Key.Named(key).Under(scopeKey), DarkroomWords.Write(culture, labelKey),
                state => Draft(state).Bind(draft => read(draft.Display))) {
                Write = Some<Func<DarkroomState, T, Fin<DarkroomState>>>((state, next) => Mutated(state, edits => write(edits, next))),
                Domain = _ => domain(),
                Default = Some<Func<DarkroomState, Option<T>>>(state => Draft(state).Bind(draft => read(draft.Inherited))),
            };

        Field<DarkroomState, T> Track<T>(string key, string labelKey, Scale scale, Func<StyleEdits, Option<T>> read,
            Func<StyleEdits, T, StyleEdits> write, Func<StyleEdits, bool> changed, Func<StyleEdits, StyleEdits> reset,
            Func<DarkroomState, bool>? visible = null) where T : notnull
            => new(Prop(key, labelKey, read, write, () => new Domain<T>.Measured(scale))) {
                Arrangement = new Arrangement.List(),
                Control = new FieldForm<T>.Drawn(static bound => GradeTrack.Of(bound, proof: false)),
                Action = ResetField(changed, reset),
                Shown = visible ?? (static _ => true),
            };

        Field<DarkroomState, Unicolour> Swatch(string key, string labelKey, Func<StyleEdits, Option<Unicolour>> read,
            Func<StyleEdits, Unicolour, StyleEdits> write, Func<StyleEdits, bool> changed, Func<StyleEdits, StyleEdits> reset,
            Func<DarkroomState, bool>? visible = null)
            => new(Prop(key, labelKey, read, write, static () => new Domain<Unicolour>.Any())) {
                Control = new FieldForm<Unicolour>.Drawn(static bound => new ColorBar(bound) { Alpha = false }),
                Action = ResetField(changed, reset),
                Shown = visible ?? (static _ => true),
            };

        Field<DarkroomState, bool> Flag(string key, string labelKey, Func<StyleEdits, Option<bool>> read,
            Func<StyleEdits, bool, StyleEdits> write, Func<StyleEdits, bool> changed, Func<StyleEdits, StyleEdits> reset,
            Func<DarkroomState, bool>? visible = null)
            => new(Prop(key, labelKey, read, write, static () => new Domain<bool>.Any())) {
                Control = ControlForm.Lever,
                Action = ResetField(changed, reset),
                Shown = visible ?? (static _ => true),
            };

        Field<DarkroomState, T> Choice<T>(string key, string labelKey, Seq<(T Value, string Label)> options,
            Func<StyleEdits, Option<T>> read, Func<StyleEdits, T, StyleEdits> write,
            Func<StyleEdits, bool> changed, Func<StyleEdits, StyleEdits> reset,
            Func<DarkroomState, bool>? visible = null) where T : notnull
            => new(Prop(key, labelKey, read, write, () => new Domain<T>.Offered(options.Map(static option => option.Value)))) {
                Control = ControlForm.Menu,
                Face = (_, item) => new Item<T>(Label(culture, options, item).IfNone(() => DarkroomWords.Write(culture, labelKey))),
                Action = ResetField(changed, reset),
                Shown = visible ?? (static _ => true),
            };

        StyleEdits WithPalette(StyleEdits edits, Func<StylePalette, StylePalette> change)
            => edits with { Palette = change(edits.Palette.IfNone(active.Display.Palette.IfNone(defaultPalette))) };

        StyleEdits WithShade(StyleEdits edits, Func<StyleShadow, StyleShadow> change)
            => edits with { Shade = change(edits.Shade.IfNone(active.Display.Shade.IfNone(defaultShade))) };

        StyleEdits WithSection(StyleEdits edits, Func<StyleSection, StyleSection> change)
            => edits with { Section = change(edits.Section.IfNone(static () => new StyleSection())) };

        StyleEdits WithLighting(StyleEdits edits, Func<StyleLighting, StyleLighting> change)
            => edits with { Lighting = change(edits.Lighting.IfNone(static () => new StyleLighting())) };

        StyleEdits WithGround(StyleEdits edits, Func<StyleGround, StyleGround> change)
            => edits with { Ground = change(edits.Ground.IfNone(static () => new StyleGround())) };

        StyleEdits WithGrid(StyleEdits edits, Func<StyleGrid, StyleGrid> change)
            => edits with { Grid = change(edits.Grid.IfNone(static () => new StyleGrid())) };

        StyleEdits WithLocked(StyleEdits edits, Func<StyleLocked, StyleLocked> change)
            => edits with { Locked = change(edits.Locked.IfNone(static () => new StyleLocked())) };

        StyleEdits WithWorkflow(StyleEdits edits, Func<StyleWorkflow, StyleWorkflow> change)
            => edits with { Workflow = change(edits.Workflow.IfNone(static () => new StyleWorkflow())) };

        StyleEdits WithScene(StyleEdits edits, Func<StyleScene, StyleScene> change)
            => edits with { Scene = change(edits.Scene.IfNone(static () => new StyleScene())) };

        StyleEdits WithParallel(StyleEdits edits, Func<StyleParallel, StyleParallel> change)
            => edits with { Parallel = change(edits.Parallel.IfNone(static () => new StyleParallel())) };

        StyleEdits WithPainting(StyleEdits edits, Func<StylePainting, StylePainting> change)
            => edits with { Painting = change(edits.Painting.IfNone(static () => new StylePainting())) };

        bool UsesSurface(DarkroomState state) => Draft(state).Exists(static draft =>
            draft.Display.Face is { IsSome: true } face && face.Exists(static mode => mode is StyleFaceMode.Solid or StyleFaceMode.Material));

        bool LinkedAmbient(DarkroomState state) => Draft(state).Exists(static draft =>
            draft.Display.Lighting.Bind(static light => light.LinkAmbient).IfNone(noneValue: false));

        bool GridShown(DarkroomState state) => Draft(state).Exists(static draft =>
            draft.Display.Grid.Bind(static grid => grid.DrawGrid).IfNone(noneValue: false));

        bool LockedGhosted(DarkroomState state) => Draft(state).Exists(static draft =>
            draft.Display.Locked.Bind(static locked => locked.Ghost).IfNone(noneValue: false));

        bool CustomWorkflow(DarkroomState state) => Draft(state).Exists(static draft =>
            draft.Display.Workflow.Bind(static workflow => workflow.Source)
                .Exists(static source => source is DisplayPipelineAttributes.LinearWorkflowUsages.Custom));

        bool PaintingOn(DarkroomState state) => Draft(state).Exists(static draft =>
            draft.Display.Painting.Bind(static paint => paint.Enabled).IfNone(noneValue: false));

        bool PaintMedium(DarkroomState state, PaintingMedium medium) => PaintingOn(state) && Draft(state).Exists(draft =>
            draft.Display.Painting.Bind(static paint => paint.Medium).IfNone(PaintingMedium.Watercolor) == medium);

        bool ParallelOn(DarkroomState state) => Draft(state).Exists(static draft =>
            draft.Display.Parallel.Bind(static held => held.Enabled).IfNone(noneValue: false));

        bool HasPaletteChange(StyleEdits edits, Func<StylePalette, bool> predicate)
            => edits.Palette.Exists(predicate);

        Group<DarkroomState> paletteGroup = new([
            Swatch("Paper", "Style.Field.Paper",
                static edits => edits.Palette.Map(static palette => palette.Paper),
                (edits, value) => WithPalette(edits, palette => palette with { Paper = value }),
                edits => HasPaletteChange(edits, palette => !palette.Paper.Equals(defaultPalette.Paper)),
                edits => WithPalette(edits, palette => palette with { Paper = defaultPalette.Paper })),
            Flag("UseHorizon", "Style.Field.UseHorizon",
                static edits => edits.Palette.Map(static palette => palette.Horizon.IsSome),
                (edits, on) => WithPalette(edits, palette => palette with {
                    Horizon = on ? palette.Horizon || Some(palette.Paper) : None,
                }),
                edits => HasPaletteChange(edits, palette => palette.Horizon.IsSome != defaultPalette.Horizon.IsSome),
                edits => WithPalette(edits, palette => palette with { Horizon = defaultPalette.Horizon })),
            Swatch("Horizon", "Style.Field.Horizon",
                static edits => edits.Palette.Bind(static palette => palette.Horizon),
                (edits, value) => WithPalette(edits, palette => palette with { Horizon = Some(value) }),
                edits => HasPaletteChange(edits, palette => !palette.Horizon.Equals(defaultPalette.Horizon)),
                edits => WithPalette(edits, palette => palette with { Horizon = defaultPalette.Horizon }),
                static state => state.View.ViewportComparison.Bind(styles => styles.Active(state))
                    .Exists(static draft => draft.Display.Palette.Bind(static palette => palette.Horizon).IsSome)),
            Swatch("Surface", "Style.Field.Surface",
                static edits => edits.Palette.Bind(static palette => palette.Surface),
                (edits, value) => WithPalette(edits, palette => palette with { Surface = Some(value) }),
                edits => HasPaletteChange(edits, palette => !palette.Surface.Equals(defaultPalette.Surface)),
                edits => WithPalette(edits, palette => palette with { Surface = defaultPalette.Surface }),
                UsesSurface),
            Swatch("Ink", "Style.Field.Ink",
                static edits => edits.Palette.Map(static palette => palette.Ink),
                (edits, value) => WithPalette(edits, palette => palette with { Ink = value }),
                edits => HasPaletteChange(edits, palette => !palette.Ink.Equals(defaultPalette.Ink)),
                edits => WithPalette(edits, palette => palette with { Ink = defaultPalette.Ink })),
            Swatch("Accent", "Style.Field.Accent",
                static edits => edits.Palette.Bind(static palette => palette.Accent),
                (edits, value) => WithPalette(edits, palette => palette with { Accent = Some(value) }),
                edits => HasPaletteChange(edits, palette => !palette.Accent.Equals(defaultPalette.Accent)),
                edits => WithPalette(edits, palette => palette with { Accent = defaultPalette.Accent })),
        ]) {
            Key = new Key.Named("Palette").Under(scopeKey),
            Name = DarkroomWords.Write(culture, "Style.Section.Palette"),
            Folded = false,
        };

        Group<DarkroomState> lineworkGroup = new([
            Track("Pen", "Style.Field.Pen", Scale.Free.Within(0.25d, 6d) with { Step = 0.05d },
                static edits => edits.Pen,
                static (edits, value) => edits with { Pen = value },
                static edits => edits.Pen.IsSome,
                static edits => edits with { Pen = None }),
            Track("ShadowStrength", "Style.Field.ShadowStrength", Scale.Count.Within(0d, 100d) with { Step = 1d },
                static edits => edits.Shade.Map(static shade => shade.Strength),
                (edits, value) => WithShade(edits, shade => shade with { Strength = value }),
                edits => edits.Shade.Exists(shade => shade.Strength != defaultShade.Strength),
                edits => WithShade(edits, shade => shade with { Strength = defaultShade.Strength })),
            Track("ShadowSoftness", "Style.Field.ShadowSoftness", Scale.Free.Within(0d, 16d) with { Step = 0.5d },
                static edits => edits.Shade.Map(static shade => shade.Softness),
                (edits, value) => WithShade(edits, shade => shade with { Softness = value }),
                edits => edits.Shade.Exists(shade => !shade.Softness.Equals(defaultShade.Softness)),
                edits => WithShade(edits, shade => shade with { Softness = defaultShade.Softness })),
            Swatch("ShadowColor", "Style.Field.ShadowColor",
                static edits => edits.ShadowColor,
                static (edits, value) => edits with { ShadowColor = Some(value) },
                static edits => edits.ShadowColor.IsSome,
                static edits => edits with { ShadowColor = None }),
            Track("SkylightQuality", "Style.Field.SkylightQuality", Scale.Count.Within(0d, 10d) with { Step = 1d },
                static edits => edits.SkylightQuality,
                static (edits, value) => edits with { SkylightQuality = value },
                static edits => edits.SkylightQuality.IsSome,
                static edits => edits with { SkylightQuality = None }),
            Flag("ClippedCasts", "Style.Field.ClippedCasts",
                static edits => edits.ClippedGeometryCasts,
                static (edits, value) => edits with { ClippedGeometryCasts = value },
                static edits => edits.ClippedGeometryCasts.IsSome,
                static edits => edits with { ClippedGeometryCasts = None }),
        ]) {
            Key = new Key.Named("Linework").Under(scopeKey),
            Name = DarkroomWords.Write(culture, "Style.Section.Linework"),
            Folded = false,
        };

        Group<DarkroomState> surfaceGroup = new([
            Choice("Face", "Style.Field.Face", s_faces,
                static edits => edits.Face,
                static (edits, value) => edits with { Face = value },
                static edits => edits.Face.IsSome,
                static edits => edits with { Face = None }),
            Track("Gloss", "Style.Field.Gloss", Scale.Percent,
                static edits => edits.Gloss,
                static (edits, value) => edits with { Gloss = value },
                static edits => edits.Gloss.IsSome,
                static edits => edits with { Gloss = None }),
            Track("Transparency", "Style.Field.Transparency", Scale.Percent,
                static edits => edits.Transparency,
                static (edits, value) => edits with { Transparency = value },
                static edits => edits.Transparency.IsSome,
                static edits => edits with { Transparency = None }),
            Track("Reflectivity", "Style.Field.Reflectivity", Scale.Percent,
                static edits => edits.Reflectivity,
                static (edits, value) => edits with { Reflectivity = value },
                static edits => edits.Reflectivity.IsSome,
                static edits => edits with { Reflectivity = None }),
            Track("Ior", "Style.Field.Ior", Scale.Free.Within(1d, 2.5d) with { Step = 0.05d },
                static edits => edits.IndexOfRefraction,
                static (edits, value) => edits with { IndexOfRefraction = value },
                static edits => edits.IndexOfRefraction.IsSome,
                static edits => edits with { IndexOfRefraction = None }),
            Flag("FlatShaded", "Style.Field.FlatShaded",
                static edits => edits.FlatShaded,
                static (edits, value) => edits with { FlatShaded = value },
                static edits => edits.FlatShaded.IsSome,
                static edits => edits with { FlatShaded = None }),
            Track("Dither", "Style.Field.Dither", Scale.Percent,
                static edits => edits.Dither,
                static (edits, value) => edits with { Dither = value },
                static edits => edits.Dither.IsSome,
                static edits => edits with { Dither = None }),
        ]) {
            Key = new Key.Named("Surface").Under(scopeKey),
            Name = DarkroomWords.Write(culture, "Style.Section.Surface"),
            Folded = isTechnical,
        };

        Group<DarkroomState> sectionGroup = new([
            Flag("SectionObjects", "Style.Field.SectionObjects",
                static edits => edits.Section.Bind(static cut => cut.FromObjects),
                (edits, value) => WithSection(edits, cut => cut with { FromObjects = value }),
                static edits => edits.Section.Exists(static cut => cut.FromObjects.IsSome),
                edits => WithSection(edits, static cut => cut with { FromObjects = None })),
            Flag("SectionEdges", "Style.Field.SectionEdges",
                static edits => edits.Section.Bind(static cut => cut.DrawEdges),
                (edits, value) => WithSection(edits, cut => cut with { DrawEdges = value }),
                static edits => edits.Section.Exists(static cut => cut.DrawEdges.IsSome),
                edits => WithSection(edits, static cut => cut with { DrawEdges = None })),
            Flag("SectionFill", "Style.Field.SectionFill",
                static edits => edits.Section.Bind(static cut => cut.DrawFill),
                (edits, value) => WithSection(edits, cut => cut with { DrawFill = value }),
                static edits => edits.Section.Exists(static cut => cut.DrawFill.IsSome),
                edits => WithSection(edits, static cut => cut with { DrawFill = None })),
            Track("SectionPixels", "Style.Field.SectionPixels", Scale.Count.Within(1d, 8d) with { Step = 1d },
                static edits => edits.Section.Bind(static cut => cut.EdgePixels),
                (edits, value) => WithSection(edits, cut => cut with { EdgePixels = value }),
                static edits => edits.Section.Exists(static cut => cut.EdgePixels.IsSome),
                edits => WithSection(edits, static cut => cut with { EdgePixels = None })),
        ]) {
            Key = new Key.Named("Section").Under(scopeKey),
            Name = DarkroomWords.Write(culture, "Style.Section.Section"),
            Folded = true,
        };

        Group<DarkroomState> lightingGroup = new([
            Choice("LightScheme", "Style.Field.LightScheme", s_lights,
                static edits => edits.Lighting.Bind(static light => light.Scheme),
                (edits, value) => WithLighting(edits, light => light with { Scheme = value }),
                static edits => edits.Lighting.Exists(static light => light.Scheme.IsSome),
                edits => WithLighting(edits, static light => light with { Scheme = None })),
            Flag("LinkAmbient", "Style.Field.LinkAmbient",
                static edits => edits.Lighting.Bind(static light => light.LinkAmbient),
                (edits, value) => WithLighting(edits, light => light with { LinkAmbient = value }),
                static edits => edits.Lighting.Exists(static light => light.LinkAmbient.IsSome),
                edits => WithLighting(edits, static light => light with { LinkAmbient = None })),
            Swatch("Ambient", "Style.Field.Ambient",
                static edits => edits.Lighting.Bind(static light => light.Ambient),
                (edits, value) => WithLighting(edits, light => light with { Ambient = Some(value) }),
                static edits => edits.Lighting.Exists(static light => light.Ambient.IsSome),
                edits => WithLighting(edits, static light => light with { Ambient = None }),
                state => !LinkedAmbient(state)),
            Flag("PerPixel", "Style.Field.PerPixel",
                static edits => edits.Lighting.Bind(static light => light.PerPixel),
                (edits, value) => WithLighting(edits, light => light with { PerPixel = value }),
                static edits => edits.Lighting.Exists(static light => light.PerPixel.IsSome),
                edits => WithLighting(edits, static light => light with { PerPixel = None })),
            Flag("GroundVisible", "Style.Field.GroundVisible",
                static edits => edits.Ground.Bind(static plane => plane.Visible),
                (edits, value) => WithGround(edits, plane => plane with { Visible = value }),
                static edits => edits.Ground.Exists(static plane => plane.Visible.IsSome),
                edits => WithGround(edits, static plane => plane with { Visible = None })),
            Flag("GroundShadowOnly", "Style.Field.GroundShadowOnly",
                static edits => edits.Ground.Bind(static plane => plane.ShadowOnly),
                (edits, value) => WithGround(edits, plane => plane with { ShadowOnly = value }),
                static edits => edits.Ground.Exists(static plane => plane.ShadowOnly.IsSome),
                edits => WithGround(edits, static plane => plane with { ShadowOnly = None })),
        ]) {
            Key = new Key.Named("Lighting").Under(scopeKey),
            Name = DarkroomWords.Write(culture, "Style.Section.Lighting"),
            Folded = true,
        };

        Group<DarkroomState> contextGroup = new([
            Flag("LockedGhost", "Style.Field.LockedGhost",
                static edits => edits.Locked.Bind(static locked => locked.Ghost),
                (edits, value) => WithLocked(edits, locked => locked with { Ghost = value }),
                static edits => edits.Locked.Exists(static locked => locked.Ghost.IsSome),
                edits => WithLocked(edits, static locked => locked with { Ghost = None })),
            Track("LockedTransparency", "Style.Field.LockedTransparency", Scale.Count.Within(0d, 100d) with { Step = 1d },
                static edits => edits.Locked.Bind(static locked => locked.Transparency),
                (edits, value) => WithLocked(edits, locked => locked with { Transparency = value }),
                static edits => edits.Locked.Exists(static locked => locked.Transparency.IsSome),
                edits => WithLocked(edits, static locked => locked with { Transparency = None }),
                LockedGhosted),
            Flag("LockedBehind", "Style.Field.LockedBehind",
                static edits => edits.Locked.Bind(static locked => locked.Behind),
                (edits, value) => WithLocked(edits, locked => locked with { Behind = value }),
                static edits => edits.Locked.Exists(static locked => locked.Behind.IsSome),
                edits => WithLocked(edits, static locked => locked with { Behind = None }),
                LockedGhosted),
            Flag("LockedLayers", "Style.Field.LockedLayers",
                static edits => edits.Locked.Bind(static locked => locked.IncludeLayers),
                (edits, value) => WithLocked(edits, locked => locked with { IncludeLayers = value }),
                static edits => edits.Locked.Exists(static locked => locked.IncludeLayers.IsSome),
                edits => WithLocked(edits, static locked => locked with { IncludeLayers = None }),
                LockedGhosted),
            Flag("DrawGrid", "Style.Field.DrawGrid",
                static edits => edits.Grid.Bind(static grid => grid.DrawGrid),
                (edits, value) => WithGrid(edits, grid => grid with { DrawGrid = value }),
                static edits => edits.Grid.Exists(static grid => grid.DrawGrid.IsSome),
                edits => WithGrid(edits, static grid => grid with { DrawGrid = None })),
            Track("GridFade", "Style.Field.GridFade", Scale.Percent,
                static edits => edits.Grid.Bind(static grid => grid.Fade),
                (edits, value) => WithGrid(edits, grid => grid with { Fade = value }),
                static edits => edits.Grid.Exists(static grid => grid.Fade.IsSome),
                edits => WithGrid(edits, static grid => grid with { Fade = None }),
                GridShown),
            Track("GridCornerRadius", "Style.Field.GridCornerRadius", Scale.Percent,
                static edits => edits.Grid.Bind(static grid => grid.CornerRadius),
                (edits, value) => WithGrid(edits, grid => grid with { CornerRadius = value }),
                static edits => edits.Grid.Exists(static grid => grid.CornerRadius.IsSome),
                edits => WithGrid(edits, static grid => grid with { CornerRadius = None }),
                GridShown),
            Choice("WorkflowSource", "Style.Field.WorkflowSource", s_workflows,
                static edits => edits.Workflow.Bind(static workflow => workflow.Source),
                (edits, value) => WithWorkflow(edits, workflow => workflow with { Source = value }),
                static edits => edits.Workflow.Exists(static workflow => workflow.Source.IsSome),
                edits => WithWorkflow(edits, static workflow => workflow with { Source = None })),
            Track("OutputGamma", "Style.Field.OutputGamma", Scale.Free.Within(1d, 2.6d) with { Step = 0.1d },
                static edits => edits.Workflow.Bind(static workflow => workflow.OutputGamma),
                (edits, value) => WithWorkflow(edits, workflow => workflow with { OutputGamma = value }),
                static edits => edits.Workflow.Exists(static workflow => workflow.OutputGamma.IsSome),
                edits => WithWorkflow(edits, static workflow => workflow with { OutputGamma = None }),
                CustomWorkflow),
            Flag("HonorDrawOrder", "Style.Field.HonorDrawOrder",
                static edits => edits.Scene.Bind(static scene => scene.HonorDrawOrder),
                (edits, value) => WithScene(edits, scene => scene with { HonorDrawOrder = value }),
                static edits => edits.Scene.Exists(static scene => scene.HonorDrawOrder.IsSome),
                edits => WithScene(edits, static scene => scene with { HonorDrawOrder = None })),
            Flag("Xray", "Style.Field.Xray",
                static edits => edits.Scene.Bind(static scene => scene.Xray),
                (edits, value) => WithScene(edits, scene => scene with { Xray = value }),
                static edits => edits.Scene.Exists(static scene => scene.Xray.IsSome),
                edits => WithScene(edits, static scene => scene with { Xray = None })),
            Choice("PointCloudStyle", "Style.Field.PointCloudStyle", s_pointStyles,
                static edits => edits.Scene.Bind(static scene => scene.PointCloudStyle),
                (edits, value) => WithScene(edits, scene => scene with { PointCloudStyle = value }),
                static edits => edits.Scene.Exists(static scene => scene.PointCloudStyle.IsSome),
                edits => WithScene(edits, static scene => scene with { PointCloudStyle = None })),
            Track("PointCloudRadius", "Style.Field.PointCloudRadius", Scale.Free.Within(1d, 16d) with { Step = 0.5d },
                static edits => edits.Scene.Bind(static scene => scene.PointCloudRadius),
                (edits, value) => WithScene(edits, scene => scene with { PointCloudRadius = value }),
                static edits => edits.Scene.Exists(static scene => scene.PointCloudRadius.IsSome),
                edits => WithScene(edits, static scene => scene with { PointCloudRadius = None })),
        ]) {
            Key = new Key.Named("Context").Under(scopeKey),
            Name = DarkroomWords.Write(culture, "Style.Section.Context"),
            Folded = true,
        };

        Group<DarkroomState> painterlyGroup = new([
            Flag("PaintEnabled", "Style.Field.PaintEnabled",
                static edits => edits.Painting.Bind(static paint => paint.Enabled),
                (edits, value) => WithPainting(edits, paint => paint with { Enabled = value }),
                static edits => edits.Painting.Exists(static paint => paint.Enabled.IsSome),
                edits => WithPainting(edits, static paint => paint with { Enabled = None })),
            Choice("PaintMedium", "Style.Field.PaintMedium", s_mediums,
                static edits => edits.Painting.Bind(static paint => paint.Medium),
                (edits, value) => WithPainting(edits, paint => paint with { Medium = value }),
                static edits => edits.Painting.Exists(static paint => paint.Medium.IsSome),
                edits => WithPainting(edits, static paint => paint with { Medium = None }),
                PaintingOn),
            Choice("PaintTone", "Style.Field.PaintTone", s_tones,
                static edits => edits.Painting.Bind(static paint => paint.Tone),
                (edits, value) => WithPainting(edits, paint => paint with { Tone = value }),
                static edits => edits.Painting.Exists(static paint => paint.Tone.IsSome),
                edits => WithPainting(edits, static paint => paint with { Tone = None }),
                PaintingOn),
            Flag("PaintOutlines", "Style.Field.PaintOutlines",
                static edits => edits.Painting.Bind(static paint => paint.Outlines),
                (edits, value) => WithPainting(edits, paint => paint with { Outlines = value }),
                static edits => edits.Painting.Exists(static paint => paint.Outlines.IsSome),
                edits => WithPainting(edits, static paint => paint with { Outlines = None }),
                PaintingOn),
            Flag("PaintDetails", "Style.Field.PaintDetails",
                static edits => edits.Painting.Bind(static paint => paint.Details),
                (edits, value) => WithPainting(edits, paint => paint with { Details = value }),
                static edits => edits.Painting.Exists(static paint => paint.Details.IsSome),
                edits => WithPainting(edits, static paint => paint with { Details = None }),
                PaintingOn),
            Flag("PaintColor", "Style.Field.PaintColor",
                static edits => edits.Painting.Bind(static paint => paint.Color),
                (edits, value) => WithPainting(edits, paint => paint with { Color = value }),
                static edits => edits.Painting.Exists(static paint => paint.Color.IsSome),
                edits => WithPainting(edits, static paint => paint with { Color = None }),
                PaintingOn),
            Track("PaintPigment", "Style.Field.PaintPigment", Scale.Free.Within(0d, 2d) with { Step = 0.05d },
                static edits => edits.Painting.Bind(static paint => paint.Pigment),
                (edits, value) => WithPainting(edits, paint => paint with { Pigment = value }),
                static edits => edits.Painting.Exists(static paint => paint.Pigment.IsSome),
                edits => WithPainting(edits, static paint => paint with { Pigment = None }),
                state => PaintMedium(state, PaintingMedium.Watercolor)),
            Track("PaintBleed", "Style.Field.PaintBleed", Scale.Free.Within(0d, 2d) with { Step = 0.05d },
                static edits => edits.Painting.Bind(static paint => paint.Bleed),
                (edits, value) => WithPainting(edits, paint => paint with { Bleed = value }),
                static edits => edits.Painting.Exists(static paint => paint.Bleed.IsSome),
                edits => WithPainting(edits, static paint => paint with { Bleed = None }),
                state => PaintMedium(state, PaintingMedium.Watercolor)),
            Track("PaintBrush", "Style.Field.PaintBrush", Scale.Free.Within(0d, 2d) with { Step = 0.05d },
                static edits => edits.Painting.Bind(static paint => paint.Brush),
                (edits, value) => WithPainting(edits, paint => paint with { Brush = value }),
                static edits => edits.Painting.Exists(static paint => paint.Brush.IsSome),
                edits => WithPainting(edits, static paint => paint with { Brush = None }),
                state => PaintMedium(state, PaintingMedium.Oil)),
            Track("PaintHatching", "Style.Field.PaintHatching", Scale.Free.Within(0d, 2d) with { Step = 0.05d },
                static edits => edits.Painting.Bind(static paint => paint.Hatching),
                (edits, value) => WithPainting(edits, paint => paint with { Hatching = value }),
                static edits => edits.Painting.Exists(static paint => paint.Hatching.IsSome),
                edits => WithPainting(edits, static paint => paint with { Hatching = None }),
                state => PaintMedium(state, PaintingMedium.Charcoal)),
            Track("PaintSmudge", "Style.Field.PaintSmudge", Scale.Free.Within(0d, 2d) with { Step = 0.05d },
                static edits => edits.Painting.Bind(static paint => paint.Smudge),
                (edits, value) => WithPainting(edits, paint => paint with { Smudge = value }),
                static edits => edits.Painting.Exists(static paint => paint.Smudge.IsSome),
                edits => WithPainting(edits, static paint => paint with { Smudge = None }),
                state => PaintMedium(state, PaintingMedium.Charcoal)),
            Track("PaintLineStrength", "Style.Field.PaintLineStrength", Scale.Free.Within(0d, 2d) with { Step = 0.05d },
                static edits => edits.Painting.Bind(static paint => paint.LineStrength),
                (edits, value) => WithPainting(edits, paint => paint with { LineStrength = value }),
                static edits => edits.Painting.Exists(static paint => paint.LineStrength.IsSome),
                edits => WithPainting(edits, static paint => paint with { LineStrength = None }),
                state => PaintMedium(state, PaintingMedium.Watercolor) || PaintMedium(state, PaintingMedium.Charcoal)),
            Track("PaintPaper", "Style.Field.PaintPaper", Scale.Free.Within(0d, 2d) with { Step = 0.05d },
                static edits => edits.Painting.Bind(static paint => paint.Paper),
                (edits, value) => WithPainting(edits, paint => paint with { Paper = value }),
                static edits => edits.Painting.Exists(static paint => paint.Paper.IsSome),
                edits => WithPainting(edits, static paint => paint with { Paper = None }),
                PaintingOn),
            Track("PaintLooseness", "Style.Field.PaintLooseness", Scale.Free.Within(0d, 2d) with { Step = 0.05d },
                static edits => edits.Painting.Bind(static paint => paint.Looseness),
                (edits, value) => WithPainting(edits, paint => paint with { Looseness = value }),
                static edits => edits.Painting.Exists(static paint => paint.Looseness.IsSome),
                edits => WithPainting(edits, static paint => paint with { Looseness = None }),
                PaintingOn),
            Track("PaintTexture", "Style.Field.PaintTexture", Scale.Free.Within(0d, 2d) with { Step = 0.05d },
                static edits => edits.Painting.Bind(static paint => paint.Texture),
                (edits, value) => WithPainting(edits, paint => paint with { Texture = value }),
                static edits => edits.Painting.Exists(static paint => paint.Texture.IsSome),
                edits => WithPainting(edits, static paint => paint with { Texture = None }),
                PaintingOn),
            Swatch("PaintSkyTop", "Style.Field.PaintSkyTop",
                static edits => edits.Painting.Bind(static paint => paint.SkyTop),
                (edits, value) => WithPainting(edits, paint => paint with { SkyTop = Some(value) }),
                static edits => edits.Painting.Exists(static paint => paint.SkyTop.IsSome),
                edits => WithPainting(edits, static paint => paint with { SkyTop = None }),
                state => PaintMedium(state, PaintingMedium.Watercolor)),
            Swatch("PaintSkyBottom", "Style.Field.PaintSkyBottom",
                static edits => edits.Painting.Bind(static paint => paint.SkyBottom),
                (edits, value) => WithPainting(edits, paint => paint with { SkyBottom = Some(value) }),
                static edits => edits.Painting.Exists(static paint => paint.SkyBottom.IsSome),
                edits => WithPainting(edits, static paint => paint with { SkyBottom = None }),
                state => PaintMedium(state, PaintingMedium.Watercolor)),
            Flag("ParallelEnabled", "Style.Field.ParallelEnabled",
                static edits => edits.Parallel.Bind(static held => held.Enabled),
                (edits, value) => WithParallel(edits, held => held with { Enabled = value }),
                static edits => edits.Parallel.Exists(static held => held.Enabled.IsSome),
                edits => WithParallel(edits, static held => held with { Enabled = None })),
            Track("ParallelWidth", "Style.Field.ParallelWidth", Scale.Count.Within(1d, 8d) with { Step = 1d },
                static edits => edits.Parallel.Bind(static held => held.Width),
                (edits, value) => WithParallel(edits, held => held with { Width = value }),
                static edits => edits.Parallel.Exists(static held => held.Width.IsSome),
                edits => WithParallel(edits, static held => held with { Width = None }),
                ParallelOn),
            Track("ParallelSeparation", "Style.Field.ParallelSeparation", Scale.Count.Within(1d, 20d) with { Step = 1d },
                static edits => edits.Parallel.Bind(static held => held.Separation),
                (edits, value) => WithParallel(edits, held => held with { Separation = value }),
                static edits => edits.Parallel.Exists(static held => held.Separation.IsSome),
                edits => WithParallel(edits, static held => held with { Separation = None }),
                ParallelOn),
            Track("ParallelRotation", "Style.Field.ParallelRotation", Scale.Count.Within(-180d, 180d) with { Step = 5d },
                static edits => edits.Parallel.Bind(static held => held.Rotation),
                (edits, value) => WithParallel(edits, held => held with { Rotation = value }),
                static edits => edits.Parallel.Exists(static held => held.Rotation.IsSome),
                edits => WithParallel(edits, static held => held with { Rotation = None }),
                ParallelOn),
        ]) {
            Key = new Key.Named("Painterly").Under(scopeKey),
            Name = DarkroomWords.Write(culture, "Style.Section.Painterly"),
            Folded = !profile.Painted && !profile.Halftone,
        };

        View header = Header(room, comparison, active, shown, profile, saved, scopeKey, form);
        Seq<Group<DarkroomState>> leftGroups = [paletteGroup, lineworkGroup, surfaceGroup];
        Seq<Group<DarkroomState>> rightGroups = [sectionGroup, lightingGroup, contextGroup, painterlyGroup];
        Seq<Group<DarkroomState>> allGroups = leftGroups + rightGroups;
        View narrow = Column([header, FormOf(allGroups)], Sizing.Fill);
        Sizing columnWidth = Sizing.Fill with { Limits = new(new Metric.Controls(7f), None) };
        View sideBySide = new View.Flex(PhysicalAxis.Horizontal,
            Column([FormOf(leftGroups)], columnWidth),
            Column([FormOf(rightGroups)], columnWidth)) { Gap = Gap.Group }.Grown();
        View wide = new View.Flex(PhysicalAxis.Vertical, header, sideBySide) { Gap = Gap.Group }.Grown();
        View content = axis == PhysicalAxis.Vertical ? narrow : new View.Fitted(wide, narrow).Grown();
        View footer = new View.Flex(PhysicalAxis.Horizontal, [
            Form.Button(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Strip.Cancel"),
                state => comparison.Cancel(state.Document)), form.State),
            new View.Layers().Stretched(PhysicalAxis.Horizontal),
            .. active.HasEdits
                ? Seq(Form.Button(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Style.Reset"),
                    state => ViewportComparison.Reset(state, active)), form.State))
                : [],
            Form.Button(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Style.Keep"),
                state => comparison.Save(state, active)) with { Emphasis = Emphasis.Primary }, form.State),
        ]) {
            Align = UnitPoint.Center,
            Gap = Gap.Float,
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
        };
        return new View.Flex(PhysicalAxis.Vertical, content, DarkroomInterface.Rule(PhysicalAxis.Horizontal), footer) {
            Gap = Gap.Row,
        }.Grown();

        Form<DarkroomState> FormOf(Seq<Group<DarkroomState>> groups) => new(form.State, groups) {
            Layout = form.Layout,
            Relaid = form.Relaid,
            Pictures = form.Pictures,
            Divided = true,
        };

        static View.Scroll Column(Seq<View> children, Sizing width)
            => new(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, children) { Gap = Gap.Group }) {
                BoxSizing = new BoxSizing(width, Sizing.Fill),
            };
    }

    // --- [HEADER]

    private static View.Flex Header(DarkroomState room, ViewportComparison comparison, StyleVariation active,
        StyleEdits shown, StyleProfile profile, bool saved, Key scopeKey, Form<DarkroomState> form) {
        CultureInfo culture = form.State.Format.Culture;
        Seq<Unicolour> swatches = shown.Palette.Map<Seq<Unicolour>>(static palette => [
            palette.Paper,
            .. palette.Horizon.ToSeq(),
            .. palette.Surface.ToSeq(),
            palette.Ink,
            .. palette.Accent.ToSeq()]).IfNone([]);
        Property<DarkroomState, string> nameProperty = new(new Key.Named(nameof(StyleEdits.Name)).Under(scopeKey),
            DarkroomWords.Write(culture, "Style.Field.Name"),
            state => state.View.ViewportComparison.Bind(styles => styles.Active(state)).Filter(draft => draft.Id == active.Id)
                .Map(static draft => draft.Edits.Name)) {
            Write = Some<Func<DarkroomState, string, Fin<DarkroomState>>>((state, next) => state with {
                View = state.View with {
                    StyleVariations = state.View.StyleVariations.Exists(draft => draft.Id == active.Id)
                        ? state.View.StyleVariations.Map(draft => draft.Id == active.Id ? draft.Revise(edits => edits with { Name = next }) : draft).Strict()
                        : active.Revise(edits => edits with { Name = next }).Cons(state.View.StyleVariations),
                },
            }),
            Domain = _ => new Domain<string>.Text(new TextRules { Placeholder = active.Source.Name }),
        };
        Seq<Row<DarkroomState>> actions = [
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Style.Duplicate"), state => comparison.Duplicate(state, active)),
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Style.Export"), state => ViewportComparison.Export(state, active)),
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Style.Import"), state => comparison.Import(state)),
            .. active.HasEdits
                ? Seq<Row<DarkroomState>>(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Style.Reset"),
                    state => ViewportComparison.Reset(state, active)))
                : [],
            .. active.HasEdits || !saved
                ? Seq<Row<DarkroomState>>(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Style.Discard"),
                    state => comparison.Discard(state, active)))
                : [],
            .. saved
                ? Seq<Row<DarkroomState>>(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Style.Forget"),
                    state => comparison.Forget(state, active)))
                : [],
        ];
        string moreLabel = DarkroomWords.Write(culture, "Style.More");
        View menu = new View.Opening(
            new View.Flex(PhysicalAxis.Horizontal, [
                .. DarkroomPanes.IconFor("Down").Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
            ]) {
                Style = new(StyleRole.Button),
                Align = UnitPoint.Center,
                BoxSizing = new BoxSizing(DarkroomInterface.Fixed(28f), DarkroomInterface.Fixed(28f)),
                Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = moreLabel },
            },
            new Lazy<View>(() => new Menu<DarkroomState>(actions, form.State))) {
            Key = new Key.Named("StyleActions").Under(scopeKey),
            Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = moreLabel },
        };
        string summary = active.HasEdits
            ? DarkroomWords.Write(culture, "Style.BasisChanged", ("basis", active.Source.Name), ("count", active.EditCount))
            : DarkroomWords.Write(culture, "Style.Basis", ("basis", active.Source.Name));
        Seq<string> facts = [
            DarkroomWords.Write(culture, profile.Technical ? "Style.Cap.Technical" : "Style.Cap.Shaded"),
            .. shown.Face.Bind(face => Label(culture, s_faces, face)).ToSeq(),
            .. shown.Lighting.Bind(static light => light.Scheme).Bind(scheme => Label(culture, s_lights, scheme)).ToSeq(),
            .. profile.Painted ? Seq(DarkroomWords.Write(culture, "Style.Cap.Painted")) : [],
            .. profile.Halftone ? Seq(DarkroomWords.Write(culture, "Style.Cap.Halftone")) : [],
            .. profile.DocumentSections ? Seq(DarkroomWords.Write(culture, "Style.Cap.DocSections")) : [],
            .. profile.LockedGhost ? Seq(DarkroomWords.Write(culture, "Style.Cap.LockedGhost")) : [],
        ];
        string capabilities = string.Join(" · ", facts);
        return new View.Flex(PhysicalAxis.Vertical, [
            .. swatches.IsEmpty ? [] : Seq<View>(new View.Flex(PhysicalAxis.Horizontal, swatches.Map(static color =>
                ColorBar.Patch(color) with { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(12f)) })) {
                Gap = Gap.Inner,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            }),
            new View.Flex(PhysicalAxis.Horizontal,
                new TextField(nameProperty.In(form.State)) {
                    Submitted = Some<Func<string, IO<Unit>>>(text => comparison.Save(room, active.Revise(edits => edits with { Name = text }))),
                }.Stretched(PhysicalAxis.Horizontal),
                menu) {
                Align = UnitPoint.Center,
                Gap = Gap.Inner,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            },
            new View.Text(summary) { Role = TypeRole.Note, MaxLines = 1 },
            new View.Text(capabilities) { Role = TypeRole.Note, MaxLines = 2 },
            new View.Text(DarkroomWords.Write(culture, "Style.Distinction")) { Role = TypeRole.Note },
        ]) {
            Gap = Gap.Inner,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }
    private static Option<string> Label<T>(CultureInfo culture, Seq<(T Value, string Label)> options, T selected) where T : notnull
        => options.Find(option => Equals(option.Value, selected)).Map(option => DarkroomWords.Write(culture, option.Label));
}
