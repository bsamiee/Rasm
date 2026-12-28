using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.Linq.Expressions;
using Darkroom.Grading;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom.Styles;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewportStyleEditor {
    private sealed record SettingRow(Property<ViewportStyle> Setting, Option<string> Name) : IShapeReader<Option<Field<StyleVariation>>> {
        internal static Option<Field<StyleVariation>> Of(Property<ViewportStyle> setting, Option<string> name = default)
            => setting.Shape is StateShape.Maybe { Inner: var inner } ? inner.Read(new SettingRow(setting, name)) : None;

        public Option<Field<StyleVariation>> Read<T>() where T : notnull
            => Setting is not Property<ViewportStyle, Option<T>> held ? None : held.Inside() switch {
                Property<ViewportStyle, Color> color => Row(color.Mapped<Unicolour>(RhinoTheme.ToUnicolour, static drawn => RhinoTheme.ToColor(drawn)))
                    .Drawn(static bound => new ColorPicker(bound) { Alpha = false }),
                Property<ViewportStyle, bool> flag => Row(flag).Styled(control: ControlKind.ToggleSwitch),
                { Shape: StateShape.Choice } choice => Row(choice).Styled(control: ControlKind.Menu),
                var number when number.Measure(s_none).Exists(static scale => double.IsFinite(scale.Ends.Low) && double.IsFinite(scale.Ends.High)) => Tracked(Row(number)),
                var value when typeof(T).IsPrimitive || typeof(T) == typeof(string) => Row(value),
                _ => None,
            };

        private Field<StyleVariation, T> Row<T>(Property<ViewportStyle, T> value) where T : notnull {
            Property<StyleVariation, T> member = value.Under<StyleVariation>(static held => Some(held.Look.Shown), static (held, next) => held.Restyled(next));
            return Resettable(member with { Name = Name.IfNone(member.Name) }, held => value.Read(held.Look.Settled),
                held => held.Cleared(Setting.Key), held => held.Look.Stated.Contains(Setting.Key)) with {
                Terms = Setting.Section,
                Shown = held => !held.Look.Idle.Contains(Setting.Key),
            };
        }
    }

    private sealed record StyleStep(StyleVariation Style, string Section);

    private static readonly ViewportStyle s_none = new();

    // --- [ROWS]

    private static readonly Seq<Group<StyleVariation>> s_groups = [
        Section("Style.Section.Palette", folded: false, [
            Swatch("Style.Field.Paper", static palette => palette.Paper, static (palette, color) => palette with { Paper = color.IfNone(palette.Paper) }),
            Resettable(new Property<StyleVariation, bool>(new Key.Named("Style.Field.UseHorizon"), "Style.Field.UseHorizon", static held => held.Palette.Horizon.IsSome) {
                Write = Some<Func<StyleVariation, bool, Fin<StyleVariation>>>(static (held, on) =>
                    held.Repainted(held.Palette with { Horizon = on ? held.Palette.Horizon || Some(held.Palette.Paper) : None })),
            }, static held => held.Source.Style.Palette().Horizon.IsSome, static held => held.Repainted(held.Palette with { Horizon = held.Source.Style.Palette().Horizon }),
                static held => held.Palette.Horizon.IsSome != held.Source.Style.Palette().Horizon.IsSome).Styled(control: ControlKind.ToggleSwitch),
            Swatch("Style.Field.Horizon", static palette => palette.Horizon, static (palette, color) => palette with { Horizon = color }) with {
                Shown = static held => held.Palette.Horizon.IsSome,
            },
            Swatch("Style.Field.Surface", static palette => palette.Surface, static (palette, color) => palette with { Surface = color }) with {
                Shown = static held => held.Look.Shown.Front.Source.Exists(static source => source is ViewportFaceSource.Solid or ViewportFaceSource.Material),
            },
            Swatch("Style.Field.Ink", static palette => palette.Ink, static (palette, color) => palette with { Ink = color.IfNone(palette.Ink) }),
            Swatch("Style.Field.Accent", static palette => palette.Accent, static (palette, color) => palette with { Accent = color }),
        ]),
        Section("Style.Section.Linework", folded: false, [
            Tracked(Edited(static edits => edits.Pen, "Style.Field.Pen", static _ => 1d, static edits => edits with { Pen = None })),
            .. Setting(static style => style.Shadows.Visible, "Style.Field.Shadows"),
            .. Setting(static style => style.Shadows.Intensity, "Style.Field.ShadowStrength"),
            .. Setting(static style => style.Shadows.Blur, "Style.Field.ShadowSoftness"),
            .. Setting(static style => style.Shadows.Color, "Style.Field.ShadowColor"),
            .. Setting(static style => style.Shadows.SkylightQuality),
            .. Setting(static style => style.Shadows.ClippedGeometryCasts, "Style.Field.ClippedCasts"),
        ]),
        Section("Style.Section.Surface", folded: false, [
            .. Setting(static style => style.Front.Source, "Style.Field.Face"),
            .. Setting(static style => style.Front.Material.Gloss),
            .. Setting(static style => style.Front.Material.Transparency),
            .. Setting(static style => style.Front.Material.Reflectivity),
            .. Setting(static style => style.Front.Material.IndexOfRefraction),
            .. Setting(static style => style.Front.Material.FlatShaded),
            .. Setting(static style => style.Effects.Dither),
        ]),
        Section("Style.Section.Section", folded: true, [
            .. Setting(static style => style.Section.FromObjects, "Style.Field.SectionObjects"),
            .. Setting(static style => style.Section.DrawEdges, "Style.Field.SectionEdges"),
            .. Setting(static style => style.Section.DrawFill, "Style.Field.SectionFill"),
            .. Setting(static style => style.Section.EdgePixels, "Style.Field.SectionPixels"),
        ]),
        Section("Style.Section.Lighting", folded: true, [
            .. Setting(static style => style.Lighting.Scheme, "Style.Field.LightScheme"),
            Edited(static edits => edits.LinkAmbient, "Style.Field.LinkAmbient", static held => held.Source.LinkAmbient, static edits => edits with { LinkAmbient = None })
                .Styled(control: ControlKind.ToggleSwitch),
            .. Setting(static style => style.Lighting.Ambient, "Style.Field.Ambient"),
            .. Setting(static style => style.Lighting.PerPixel, "Style.Field.PerPixel"),
            .. Setting(static style => style.Ground.Visible, "Style.Field.GroundVisible"),
            .. Setting(static style => style.Ground.ShadowOnly, "Style.Field.GroundShadowOnly"),
        ]),
        Section("Style.Section.Context", folded: true, [
            .. Setting(static style => style.Locked.Ghost, "Style.Field.LockedGhost"),
            .. Setting(static style => style.Locked.Transparency, "Style.Field.LockedTransparency"),
            .. Setting(static style => style.Locked.Behind, "Style.Field.LockedBehind"),
            .. Setting(static style => style.Locked.IncludeLayers, "Style.Field.LockedLayers"),
            .. Setting(static style => style.Grid.DrawGrid, "Style.Field.DrawGrid"),
            .. Setting(static style => style.Grid.Fade, "Style.Field.GridFade"),
            .. Setting(static style => style.Grid.CornerRadius, "Style.Field.GridCornerRadius"),
            .. Setting(static style => style.Workflow.Source, "Style.Field.WorkflowSource"),
            .. Setting(static style => style.Workflow.OutputGamma),
            .. Setting(static style => style.Scene.HonorDrawOrder),
            .. Setting(static style => style.Scene.Xray, "Style.Field.Xray"),
            .. Setting(static style => style.Points.CloudStyle, "Style.Field.PointCloudStyle"),
            .. Setting(static style => style.Points.CloudRadius, "Style.Field.PointCloudRadius"),
        ]),
        Section("Style.Section.Painterly", folded: true, [
            .. Setting(static style => style.Painting.Enabled, "Style.Field.PaintEnabled"),
            .. Setting(static style => style.Painting.Medium),
            .. Setting(static style => style.Painting.Tone),
            .. Setting(static style => style.Painting.Outlines),
            .. Setting(static style => style.Painting.Details),
            .. Setting(static style => style.Painting.Color),
            .. Setting(static style => style.Painting.Watercolor),
            .. Setting(static style => style.Painting.Oil),
            .. Setting(static style => style.Painting.Charcoal),
            .. Setting(static style => style.Painting.Pastel),
            .. Setting(static style => style.ParallelLines.Enabled, "Style.Field.ParallelEnabled"),
            .. Setting(static style => style.ParallelLines.Pixels, "Style.Field.ParallelWidth"),
            .. Setting(static style => style.ParallelLines.Separation, "Style.Field.ParallelSeparation"),
            .. Setting(static style => style.ParallelLines.RotationDegrees, "Style.Field.ParallelRotation"),
        ]),
    ];

    private static readonly Group<StyleVariation> s_rest = Section("Style.Section.All", folded: true, Placed(new Key.Named("Style.Section.All"),
        ViewportStyle.Fields.Filter(static setting => !s_groups.Exists(group => group.Rows.Exists(row => row.Key == Some(setting.Key))))
            .Choose(static setting => SettingRow.Of(setting).Map(row => (Place: setting.Section, Row: row))).Strict()));

    private static Group<StyleVariation> Section(string name, bool folded, Seq<Row<StyleVariation>> rows, Option<Key> key = default)
        => new(rows.Strict()) { Key = key.IfNone(() => new Key.Named(name)), Name = name, Folded = folded, Shown = held => rows.Exists(row => row.Shown(held)) };

    private static Seq<Row<StyleVariation>> Placed(Key owner, Seq<(Seq<string> Place, Field<StyleVariation> Row)> settings)
        => settings.Filter(static held => held.Place.IsEmpty).Map<Row<StyleVariation>>(static held => held.Row)
            + toSeq(settings.Filter(static held => !held.Place.IsEmpty).GroupBy(static held => held.Place[0], StringComparer.Ordinal)).Map<Row<StyleVariation>>(named => {
                Key key = new Key.Named(named.Key).Under(owner);
                return Section(named.Key, folded: true, Placed(key, toSeq(named).Map(static held => (held.Place.Tail, held.Row)).Strict()), key);
            });

    private static Seq<Row<StyleVariation>> Setting<T>(Expression<Func<ViewportStyle, T>> member, Option<string> name = default) {
        Key key = Property.Keyed(member);
        return ViewportStyle.Fields.Filter(field => field.Key.Within(key)).Choose(field => SettingRow.Of(field, name)).Map<Row<StyleVariation>>(static row => row).Strict();
    }

    private static Field<StyleVariation, Unicolour> Swatch(string name, Func<StylePalette, Option<Unicolour>> read, Func<StylePalette, Option<Unicolour>, StylePalette> write) {
        return Resettable(new Property<StyleVariation, Unicolour>(new Key.Named(name), name, held => read(held.Palette)) {
            Write = Some<Func<StyleVariation, Unicolour, Fin<StyleVariation>>>((held, color) => held.Repainted(write(held.Palette, color))),
        }, Rest, held => held.Repainted(write(held.Palette, Rest(held))), held => read(held.Palette) != Rest(held)).Drawn(static bound => new ColorPicker(bound) { Alpha = false });

        Option<Unicolour> Rest(StyleVariation held) => read(held.Source.Style.Palette());
    }

    private static Field<StyleVariation, T> Edited<T>(Expression<Func<StyleEdits, Option<T>>> member, string name, Func<StyleVariation, T> rest, Func<StyleEdits, StyleEdits> clear)
        where T : notnull {
        Property<StyleEdits, Option<T>> stated = Property.Of(member);
        return Resettable(stated.Inside().Under<StyleVariation>(
                held => stated.Read(held.Edits).Flatten().IsSome ? held.Edits : stated.Written(held.Edits, rest(held)).ToOption(), static (held, next) => held.Revise(_ => next)) with { Name = name },
            held => rest(held), held => held.Revise(clear), held => stated.Read(held.Edits).Flatten().IsSome);
    }

    private static Field<StyleVariation, T> Resettable<T>(Property<StyleVariation, T> member, Func<StyleVariation, Option<T>> rest,
        Func<StyleVariation, StyleVariation> clear, Func<StyleVariation, bool> stated) where T : notnull
        => new(member with { Default = Some(rest) }) {
            Action = Some<(Command<StyleVariation>, Func<StyleVariation, bool>)>((Row.Change<StyleVariation>("Style.FieldReset", held => clear(held))
                .Styled(icon: Overlays.IconFor("Undo")) with { Name = None, Help = "Style.FieldReset", Shown = stated }, static _ => false)),
        };

    private static Workspace Drafted(Workspace state, StyleVariation style)
        => state with { View = state.View with { StyleVariations = style.In(state.View.StyleVariations) } };

    private static Field<StyleVariation, T> Tracked<T>(Field<StyleVariation, T> field) where T : notnull
        => field.Drawn(static bound => GradeTrack.Of(bound));

    // --- [EDITOR]

    internal static Option<View> Body(Workspace workspace, (PhysicalAxis Axis, float Height) layout, Form<Workspace> form)
        => from comparison in workspace.View.ViewportComparison
           from active in comparison.Active(workspace)
           select Drawn(workspace, comparison, active, layout.Axis, form);

    private static View Drawn(Workspace workspace, ViewportComparison comparison, StyleVariation active, PhysicalAxis axis, Form<Workspace> form) {
        CultureInfo culture = form.State.Format.Culture;
        StateScope<Workspace, StyleVariation> scope = new(state => state.View.ViewportComparison.Bind(styles => styles.Active(state)).Filter(draft => draft.Id == active.Id)) {
            Key = PanelInterface.KeyOf(active.Id),
            Language = (Wording.Catalog, culture),
            Write = Some<Func<Workspace, StyleVariation, Fin<Workspace>>>(static (state, next) => Drafted(state, next)),
        };
        View settings = new Form<Workspace>(form.State, [
            .. s_groups.Map(group => group.Under(scope)),
            .. comparison.CurrentLook.Map(look => Differing(look, comparison.Current.Name, active, form.State.Format)).ToSeq(),
            s_rest.Under(scope),
        ]) {
            Key = new Key.Named(nameof(ViewportStyleEditor)),
            Searchable = Some(value: true),
        }.Styled(new FormStyle { Sections = [static section => section with { Divided = true }] });
        View header = Header(workspace, comparison, active, scope, form);
        View narrow = Column([header, settings], Sizing.Fill);
        Sizing half = Sizing.Fill with { Limits = new(new StyleLength { Controls = 7f }, None) };
        View content = axis == PhysicalAxis.Vertical ? narrow
            : new View.Fitted(new View.Flex(PhysicalAxis.Horizontal, Column([header], half), Column([settings], half)) { Gap = Gap.Group }.Grown(), narrow).Grown();
        View footer = new View.Flex(PhysicalAxis.Horizontal, [
            Row.Run<Workspace>(Wording.Write(culture, "Strip.Cancel"), state => comparison.Cancel(state.Document)).Button(form.State),
            new View.Layers().Stretched(PhysicalAxis.Horizontal),
            .. active.HasEdits ? Seq(Row.Change<Workspace>(Wording.Write(culture, "Style.Reset"), state => Drafted(state, active.Reset())).Button(form.State)) : [],
            (Row.Run<Workspace>(Wording.Write(culture, "Style.Keep"), state => comparison.Save(state, active)) with { Emphasis = Emphasis.Primary }).Button(form.State),
        ]) {
            Align = UnitPoint.Center,
            Gap = Gap.Float,
            Width = Sizing.Fill,
        };
        return new View.Flex(PhysicalAxis.Vertical, content, PanelInterface.Rule(PhysicalAxis.Horizontal), footer) { Gap = Gap.Row }.Grown();

        static View.Scroll Column(Seq<View> children, Sizing width)
            => new(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, children) { Gap = Gap.Group }) { Width = width, Height = Sizing.Fill };
    }

    private static Group<Workspace> Differing(ViewportStyle current, string name, StyleVariation active, QuantityFormat format)
        => new(Row.Show<Workspace>(nameof(Differing), _ => new View.Flex(PhysicalAxis.Vertical, Differences.Between(current, active.Look.Shown).Rows switch {
            { IsEmpty: true } => [Note(Wording.Write(format.Culture, "Style.Same"))],
            var rows => rows.Map<View>(row => Note(row.Said(format))).Strict(),
        }) { Gap = Gap.Inner })) {
            Key = new Key.Named(nameof(Differing)),
            Name = Wording.Write(format.Culture, "Style.Section.Differences", ("name", name)),
            Folded = true,
        };

    private static View.Text Note(string text) => new(text) { Role = TypeRole.Note };

    // --- [HEADER]

    private static View.Flex Header(Workspace workspace, ViewportComparison comparison, StyleVariation active, StateScope<Workspace, StyleVariation> scope, Form<Workspace> form) {
        QuantityFormat format = form.State.Format;
        CultureInfo culture = format.Culture;
        bool saved = comparison.SavedStyles.Exists(style => style.Id == active.Id);
        Property<Workspace, string> name = scope.Lift(new Property<StyleVariation, string>(new Key.Named(nameof(StyleEdits.Name)), "Style.Field.Name", static held => held.Edits.Name) {
            Write = Some<Func<StyleVariation, string, Fin<StyleVariation>>>(static (held, next) => held.Revise(edits => edits with { Name = next })),
            Domain = _ => new Domain<string>.Text(new TextRules { Placeholder = active.Source.Name }),
        });
        Seq<Row<Workspace>> actions = [
            Row.Run<Workspace>(Wording.Write(culture, "Style.Duplicate"), state => ViewportComparison.Duplicate(state.Document, active)),
            Row.Run<Workspace>(Wording.Write(culture, "Style.Export"), state => ViewportComparison.Export(state.Document, comparison.Choice(active))),
            Row.Run<Workspace>(Wording.Write(culture, "Style.Import"), state => comparison.Import(state)),
            Row.Run<Workspace>(Wording.Write(culture, "Style.Discard"), state => ViewportComparison.Discard(state.Document, active)) with { Shown = _ => active.HasEdits || !saved },
            Row.Run<Workspace>(Wording.Write(culture, "Style.Forget"), state => comparison.Forget(state.Document, active)) with { Shown = _ => saved },
            new Group<Workspace>(comparison.Registered.Map<Row<Workspace>>(mode => Row.Run<Workspace>(mode.Name, _ => DisplayModes.Remove(comparison.Owner, mode.Id)) with {
                Key = PanelInterface.KeyOf(mode.Id),
                Emphasis = Emphasis.Destructive,
            })) {
                Name = Wording.Write(culture, "Style.Registered"),
                Folded = true,
                Shown = _ => !comparison.Registered.IsEmpty,
            },
        ];
        View menu = new Group<Workspace>(actions) {
            Key = scope.Qualify(new Key.Named("StyleActions")),
            Name = Wording.Write(culture, "Style.More"),
            Folded = true,
        }.Button(form.State, face: Overlays.IconFor("Down").Map<View>(static icon => new View.Flex(PhysicalAxis.Horizontal, new View.Glyph(icon)) {
            Align = UnitPoint.Center,
            Width = PanelInterface.Fixed(28f), Height = PanelInterface.Fixed(28f),
        }));
        ViewportStyle shown = active.Look.Shown;
        Seq<string> facts = [
            Wording.Write(culture, comparison.Styles.Exists(held => held.Id == active.Source.Basis && held.IsTechnical) ? "Style.Cap.Technical" : "Style.Cap.Shaded"),
            .. Worded(shown.Front.Source).ToSeq(),
            .. Worded(shown.Lighting.Scheme).ToSeq(),
            .. Seq(
                (On: shown.Painting.Enabled, Fact: "Style.Cap.Painted"),
                (On: shown.ParallelLines.Enabled, Fact: "Style.Cap.Halftone"),
                (On: shown.Section.FromObjects, Fact: "Style.Cap.DocSections"),
                (On: shown.Locked.Ghost, Fact: "Style.Cap.LockedGhost")).Filter(static held => held.On == Some(value: true)).Map(held => Wording.Write(culture, held.Fact)),
        ];
        return new View.Flex(PhysicalAxis.Vertical, [
            new View.Flex(PhysicalAxis.Horizontal, Seq(Some(active.Palette.Paper), active.Palette.Horizon, active.Palette.Surface, Some(active.Palette.Ink), active.Palette.Accent).Somes()
                .Map<View>(static color => ColorPicker.Patch(color) with { Width = Sizing.Fill, Height = PanelInterface.Fixed(12f) })) {
                Gap = Gap.Inner,
                Width = Sizing.Fill,
            },
            new View.Flex(PhysicalAxis.Horizontal,
                new TextField(name.In(form.State)) {
                    Submitted = Some<Func<string, IO<Unit>>>(text => comparison.Save(workspace, active.Revise(edits => edits with { Name = text }))),
                }.Stretched(PhysicalAxis.Horizontal),
                menu) {
                Align = UnitPoint.Center,
                Gap = Gap.Inner,
                Width = Sizing.Fill,
            },
            Note(active.HasEdits
                ? Wording.Write(culture, "Style.BasisChanged", ("basis", active.Source.Name), ("count", active.EditCount))
                : Wording.Write(culture, "Style.Basis", ("basis", active.Source.Name))) with { MaxLines = 1 },
            Note(string.Join(" · ", facts)) with { MaxLines = 2 },
            Note(Wording.Write(culture, "Style.Distinction")),
        ]) {
            Gap = Gap.Inner,
            Width = Sizing.Fill,
        };

        Option<string> Worded<T>(Option<T> value) where T : notnull => value.Bind(held => new Domain<T>.Any().Worded(format, held));
    }

    // --- [OPTIONS]

    private static readonly Seq<(string Name, Func<StyleVariation, bool> Shown, Seq<(Field<StyleVariation> Row, string Word)> Settings)> s_sections =
        s_groups.Add(s_rest).Bind(static group => toSeq(group.Preorder().OfType<Group<StyleVariation>>()))
            .Map(static group => (Name: WordOf(group.Key.ToSeq()), group.Shown, Settings: WordsOf(toSeq(group.Rows.OfType<Field<StyleVariation>>()).Strict())))
            .Filter(static section => !section.Settings.IsEmpty).Strict();

    private static string WordOf(Seq<Key> keys, int most = int.MaxValue) {
        Seq<Key> segments = keys.Bind(static key => new Key.Path([key]).Segments).Strict();
        return string.Concat(segments.Skip(int.Max(0, segments.Count - most)).Map(static key => key is Key.Named { Name: var name } ? name.Split('.')[^1] : key.Identifier));
    }

    [Description("Settings of a section by one word each. Settings that share a word carry the name of the part they belong to before it")]
    private static Seq<(Field<StyleVariation> Row, string Word)> WordsOf(Seq<Field<StyleVariation>> rows) {
        Seq<(Field<StyleVariation> Row, string Word)> words = rows.Map(static row =>
            (row, row.Property.Name.Split('.') is [_, .., var word] ? word : WordOf([row.Property.Key], most: 1))).Strict();
        return words.Map(entry => words.Count(other => string.Equals(other.Word, entry.Word, StringComparison.OrdinalIgnoreCase)) is 1
            ? entry : (entry.Row, WordOf([entry.Row.Property.Key], most: 2))).Strict();
    }

    private static Seq<Property<StyleStep>> Settings(StyleStep step) => [
        Property.Of(static (StyleStep held) => held.Section) with {
            Domain = static held => new Domain<string>.Offered(s_sections.Filter(section => section.Shown(held.Style)).Map(static section => section.Name).Strict()),
        },
        .. s_sections.Filter(section => string.Equals(section.Name, step.Section, StringComparison.Ordinal)).Bind(static section => section.Settings)
            .Filter(setting => setting.Row.Shown(step.Style))
            .Map(static setting => (setting.Row.Property with { Key = new Key.Named(setting.Word), Name = Wording.Write(LocalText.Culture, setting.Row.Property.Name) })
                .Under<StyleStep>(static held => held.Style, static (held, style) => held with { Style = style })),
    ];

    // --- [COMMAND]

    internal static CommandDefinition Command { get; } = new("DarkroomViewportStyle", static run => {
        RhinoDoc doc = run.Document;
        return GradeCommands.Worked(run, "Command.Style",
            ("Set", Offered(doc, static (workspace, styles, choice) => styles.Apply(workspace, choice))),
            ("Compare", Workspace.Read(doc).Bind(static workspace => ViewportComparison.Open(workspace))),
            ("Edit", Offered(doc, Asked)),
            ("Copy", Offered(doc, static (workspace, styles, choice) =>
                from style in styles.Variation(workspace, choice)
                from name in Named(workspace.Document, style.CopyName)
                from kept in styles.Keep(workspace.Document, style.Copied(name))
                select unit)),
            ("Rename", Saved(doc, static (document, styles, style) => Named(document, style.Edits.Name)
                .Bind(name => styles.Keep(document, style.Revise(edits => edits with { Name = name }))).Map(static _ => unit))),
            ("Restore", Saved(doc, static (document, styles, style) => styles.Keep(document, style.Reset()).Map(static _ => unit))),
            ("Delete", Saved(doc, static (document, styles, style) => styles.Forget(document, style))),
            ("RemoveFromRhino", from styles in ViewportComparison.Read(doc)
                                from mode in GradeCommands.Chosen(doc, "Command.WhichStyle", styles.Registered, static mode => mode.Name)
                                from removed in DisplayModes.Remove(styles.Owner, mode.Id)
                                select removed),
            ("Import", ViewportComparison.Imported(doc).Map(static _ => unit)),
            ("Export", Offered(doc, static (workspace, _, choice) => ViewportComparison.Export(workspace.Document, choice))));
    }) { Refusal = GradeCommands.Refused };

    private static IO<Unit> Offered(RhinoDoc doc, Func<Workspace, ViewportComparison, ViewportStyleChoice, IO<Unit>> act)
        => from workspace in Workspace.Read(doc)
           from styles in ViewportComparison.Read(doc)
           from choice in GradeCommands.Chosen(doc, "Command.WhichStyle", styles.Current.Cons(styles.List(workspace)), static choice => choice.Name)
           from done in act(workspace, styles, choice)
           select done;

    private static IO<Unit> Saved(RhinoDoc doc, Func<RhinoDoc, ViewportComparison, StyleVariation, IO<Unit>> act)
        => from styles in ViewportComparison.Read(doc)
           from style in GradeCommands.Chosen(doc, "Command.WhichStyle", styles.SavedStyles, static style => style.Edits.Name)
           from done in act(doc, styles, style)
           select done;

    private static IO<string> Named(RhinoDoc doc, string current)
        => Prompt.Of(Wording.Write(LocalText.Culture, "Style.Field.Name"), new ValueRequest<string>(new Domain<string>.Text(new TextRules())) {
            Default = current,
            Entry = TextEntry.Literal,
        }).Ask(doc).Map(static entered => entered.Value.Trim());

    [Description("Edits a style in the prompt through the draft an open panel shows. Enter keeps the style, and a cancel puts back what the panel held")]
    private static IO<Unit> Asked(Workspace workspace, ViewportComparison styles, ViewportStyleChoice choice) {
        RhinoDoc doc = workspace.Document;
        return (from opened in styles.Opened(workspace, choice)
                from style in new Stages<StyleStep, StyleVariation>(new(opened.Draft, s_sections[0].Name), static step =>
                    Prompt.Choose(Wording.Write(LocalText.Culture, "Command.Set"), IO.pure<StageStep<StyleStep, StyleVariation>>(new StageStep<StyleStep, StyleVariation>.Done(step.Style)))) {
                    Properties = Settings,
                    Changed = (step, commit) =>
                        from next in IO.lift(commit.Change(step))
                        from drawn in Workspace.Write(doc, view => view with { StyleVariations = next.Style.In(view.StyleVariations) })
                        select (StageStep<StyleStep, StyleVariation>)new StageStep<StyleStep, StyleVariation>.Next(next) { Undoable = false },
                }.Ask(doc)
                from kept in opened.Comparison.Save(workspace, style)
                select kept).Ensuring(ended => ended.IsFail
                    ? Workspace.Write(doc, view => view with { ViewportComparison = workspace.View.ViewportComparison, StyleVariations = workspace.View.StyleVariations }) : unitIO);
    }
}
