using System.Globalization;
using Darkroom.Cameras;
using Darkroom.Looks;
using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Panels;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rhino;
using UnitsNet.Units;

namespace Darkroom.Grading;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GradePanel {
    internal static Property<Workspace, float> Contrast { get; } =
        LightPoint.Base<ContrastGrade, float>(Effect.Setting(static (ContrastGrade state) => state.Amount));

    private static readonly Limits s_graph = new(new StyleLength { Controls = 2f }, new StyleLength { Controls = 3f });

    private static IO<Unit> Saved(Workspace workspace, LookDraft draft)
        => EffectGallery.Updated(workspace, new LookEdit.Saved(new Looks.Look.Stack(draft.Id, draft.Name.Trim(), draft.Place, draft.Stack) { Basis = draft.Basis }), LocalText.Culture)
            >> Workspace.Write(workspace.Document, view => view with { Naming = view.Naming.Filter(active => active.Id != draft.Id) });

    internal static View Of(Workspace workspace, Form<Workspace> form, PhysicalAxis axis) {
        CultureInfo culture = form.State.Format.Culture;
        Seq<Effect> listed = EffectRows.Visible(workspace.Stack).Strict();
        View line = PanelInterface.Rule(PhysicalAxis.Horizontal);
        View space = new View.Layers().Stretched(PhysicalAxis.Horizontal);
        Key toneKey = new Key.Named(nameof(Tone));
        bool advanced = form.Layout.Unfolded.Contains(toneKey);
        View Section(string name, Seq<View> tail)
            => new View.Flex(PhysicalAxis.Vertical, line,
                new View.Flex(PhysicalAxis.Horizontal, Seq<View>(new View.Text(name) { Role = TypeRole.Heading, MaxLines = 1 }) + tail) {
                    Align = UnitPoint.Center,
                    Gap = Gap.Inset,
                }.Stretched(PhysicalAxis.Horizontal)) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
        View Tool<TTool>(string icon, string label, string empty, TTool tool) where TTool : PictureTool {
            View button = Form.Button(Row.Change<Workspace>(label, state => (state.Picture.Frame.IsSome, state.Walking) switch {
                _ when state.View.Held<TTool>().IsSome => state.Tooled(None),
                (false, _) => Error.New(Wording.Write(culture, empty)),
                (true, true) => Error.New(Wording.Write(culture, "Picture.ReturnToCamera")),
                (true, false) => state with { View = Overlays.OpenTool(state, tool) },
            }).Styled(icon: Overlays.IconFor(icon)) with {
                Name = None,
                Help = label,
            }, form.State);
            return workspace.View.Held<TTool>().IsSome ? button.WithState(StyleState.Chosen) : button;
        }

        static Scale KelvinScale(Domain<double> domain)
            => Measured(domain, Measured(Property.Of(static (WhiteBalance balance) => balance.White.Cct).Domain(WhiteBalance.Default), Scale.Free)) with {
                Notation = new Notation.Physical(TemperatureUnit.Kelvin),
                Step = 1d,
            };

        Bound<float> light = LightPoint.Light.In(form.State);
        Option<string> unmeasured = workspace.View.Proof.Exists(static proof => proof is PicturePreview.Layer { Mode: LayerProof.Difference })
            ? Some("Levels.InspectingDifference") : Conversions.Present(workspace.ShowingModel || workspace.View.ViewportComparison.IsSome, "Levels.InspectingModel");
        View histogram = unmeasured.Map(key => ToneScope.Status(culture, key)).IfNone(() => workspace.Picture.Levels.Map<View>(levels =>
            ToneScope.Histogram(levels, light, compact: true, activated: Conversions.Present(!workspace.Walking, Workspace.Write(workspace.Document,
                view => Overlays.OpenTool(workspace with { View = view }, new PictureTool.Stops())))) with {
                Behavior = Behavior.None with { Help = new View.Text(Wording.Write(culture, workspace.Walking ? "Picture.ReturnToCamera" : "Picture.Graph")) },
            }).IfNone(() => ToneScope.Status(workspace.Picture, culture))) with { BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Limits = s_graph }) };
        string toneSettings = Wording.Write(culture, "Picture.ToneSettings");
        Form<Workspace> toneFields = form with {
            Key = None,
            Arrangement = new Arrangement.List(),
            Groups = [new Group<Workspace>([
                Tone(LightPoint.Light with { Name = Wording.Write(culture, "Picture.Light") }, ToneScope.ExposureScale, pictured: true),
                Tone(LightPoint.Kelvin with { Name = Wording.Write(culture, "Picture.Warmth") }, KelvinScale, pictured: true),
                Tone(Contrast with { Name = Wording.Write(culture, "Picture.Contrast") }, static domain => Measured(domain, Scale.Percent) with {
                    Notation = Scale.Percent.Notation, Step = Scale.Percent.Step,
                }, pictured: true),
                .. advanced ? Seq<Row<Workspace>>(
                    Tone(LightPoint.Base<ToneZones, float>(Effect.Setting(static (ToneZones grade) => grade.Zones.Highlights.Master))
                        with { Name = Wording.Write(culture, "Picture.Highlights") }),
                    Tone(LightPoint.Base<ToneZones, float>(Effect.Setting(static (ToneZones grade) => grade.Zones.Shadows.Master))
                        with { Name = Wording.Write(culture, "Picture.Shadows") }),
                    Tone(LightPoint.Tint with { Name = Wording.Write(culture, "Picture.Tint") }),
                    Tone(LightPoint.Base<ContrastGrade, float>(Effect.Setting(static (ContrastGrade grade) => grade.Pivot))),
                    Tone(LightPoint.Base<ContrastGrade, float>(Effect.Setting(static (ContrastGrade grade) => grade.Vibrance))),
                    Tone(LightPoint.Base<ContrastGrade, float>(Effect.Setting(static (ContrastGrade grade) => grade.Saturation)))) : [],
            ])],
        };
        View tone = new View.Flex(PhysicalAxis.Vertical, [
            Section(Wording.Write(culture, "Picture.Tone"), [
                new View.Layers {
                    Key = toneKey,
                    Style = new(StyleRole.Chevron) { States = advanced ? [StyleState.Chosen] : [] },
                    Spoken = Accessible.Derived with { Role = AccessRole.Disclosure, Expanded = advanced, Label = toneSettings },
                    Behavior = Behavior.None with {
                        Help = new View.Text(toneSettings),
                        Part = new Part.Press(_ => form.Relaid(layout => layout with { Unfolded = layout.Unfolded.SymmetricExcept([toneKey]) })),
                    },
                },
                space,
                Tool("Levels", Wording.Write(culture, "Rail.Stops"), "Levels.NoPicture", new PictureTool.Stops()),
                Tool("Aim", Wording.Write(culture, "Rail.Light"), "Picture.EmptyHint", new PictureTool.Light()),
            ]),
            histogram,
            .. workspace.Picture.Levels.IsSome && unmeasured.IsNone ? ToneScope.ClippingRows(workspace.Picture, culture, compact: true) : [],
            toneFields,
            .. workspace.BaseLook.Map(active => LookFields(workspace, form, active)).ToSeq(),
            .. workspace.View.Held<PictureTool.Light>().Map<View>(_ => new View.Opening(
                new View.Text(Wording.Write(culture, "Light.Actions")) { Role = TypeRole.Label },
                new Lazy<View>(() => new Menu<Workspace>(LightPoint.Actions(culture).Filter(action => action.Shown(workspace))
                    .Map(static action => (Row<Workspace>)action), form.State))) {
                Key = new Key.Named(nameof(LightPoint.Actions)),
            }).ToSeq(),
        ]) { Gap = Gap.Inset }.Stretched(PhysicalAxis.Horizontal);
        string add = Wording.Write(culture, listed.IsEmpty ? "Picture.First" : "Picture.AddEffect");
        View effects = new View.Flex(PhysicalAxis.Vertical, [
            Section(Wording.Write(culture, "Picture.Effects"), [
                new View.Text(listed.Count.ToString(culture)) { Role = TypeRole.Note },
                space,
                .. Some(workspace).Filter(_ => !listed.IsEmpty)
                    .Map(_ => Tool("Layers", Wording.Write(culture, "Picture.Layers"), "Layers.NoPicture", new PictureTool.Layers())).ToSeq(),
                Form.Button(PanelInterface.Find.Styled(icon: Overlays.IconFor("Add")) with { Name = None, Help = add }, form.State),
            ]),
            .. listed.IsEmpty ? [] : Seq(Form.Button(EffectRows.Films(form.State, new Arrangement.List(), Some(Detail)),
                form.State).Stretched(PhysicalAxis.Horizontal)),
        ]) { Gap = Gap.Inset }.Stretched(PhysicalAxis.Horizontal);
        View Detail(Effect effect) {
            Option<MeasuredValue.Reach> reach = workspace.Picture.Reaches.Find(effect.Id);
            Key film = EffectRows.FilmKey(effect);
            bool near = form.State.Hovered.Exists(key => key.Within(film));
            Seq<GuideRole> missing = EffectRows.MissingGuides(workspace, effect);
            bool available = workspace.Picture.Frame.IsSome && missing.IsEmpty;
            bool comparable = available && !workspace.Walking;
            bool emphasized = near || effect.Kind.Scale == EffectScale.Fine;
            Option<string> formation = EffectLayers.Formation(effect, culture);
            string note = Wording.FilmCaption(effect, reach, emphasized, culture);
            Seq<View> plate = workspace.Picture.Frame.Filter(_ => available && formation.IsNone).Map<View>(frame => new EffectPlate(
                new View.Flex(PhysicalAxis.Vertical,
                    new View.Text(Wording.Write(culture, "Picture.EffectDifference")) { Role = TypeRole.Label },
                    new View.Text(note) { Role = TypeRole.Note }) { Gap = Gap.Inner },
                Some<View>(new Film(workspace, effect, emphasized)), RenderPicture.Aspect(frame.Extent), effect.On, near) { Key = film }).ToSeq();
            Form<Workspace> fields = form with {
                Key = PanelInterface.KeyOf(effect.Id),
                Groups = effect.Read(new EffectParameters(Some(workspace))).Map(group =>
                    group.Under<Workspace>(state => state.Stack.Find(effect.Id), static (state, held) =>
                        state.Stack.Applied(new EffectEdit.Replace(held)).Map(stack => state with { Stack = stack }))),
            };
            Seq<View> proof = effect.Kind.Strength.Filter(_ => comparable).Map<View>(main => {
                string test = Wording.Write(culture, "Picture.Test");
                IO<Unit> run = EffectRows.Test(workspace, effect, main.Key);
                return new View.Flex(PhysicalAxis.Horizontal, [
                    new LivePicture(EffectRows.Proof(workspace, effect)) {
                        Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = effect.Kind.Name },
                        BoxSizing = new BoxSizing(PanelInterface.Fixed(EffectRows.PatchSize.Width), PanelInterface.Fixed(EffectRows.PatchSize.Height)),
                        Style = new(None) { Opacity = effect.On ? Fraction.MaxValue : Fraction.Create(0.55f) },
                    },
                    new View.Flex(PhysicalAxis.Vertical,
                        new View.Text(test) { Role = TypeRole.Label },
                        new View.Text(Wording.Write(culture, "Picture.Detail")) { Role = TypeRole.Note }) { Gap = Gap.Inner }
                        .Stretched(PhysicalAxis.Horizontal),
                    .. Overlays.IconFor("Steps").Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                ]) {
                    Key = EffectRows.ProofKey(effect),
                    Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = test },
                    Behavior = Behavior.None with { Part = new Part.Press(_ => run) },
                    Align = UnitPoint.Center, Gap = Gap.Inset, Style = StyleRole.Button,
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                };
            }).ToSeq();
            Seq<View> tools = (comparable, missing.IsEmpty, workspace.CanRender, workspace.Walking) switch {
                (true, _, _, _) => [EffectLayers.Comparison(workspace, effect, culture)],
                (false, false, true, _) => [Form.Button(RenderRows.RenderAction(workspace, culture) with { Name = Wording.Write(culture, "Picture.RenderChannels") }, form.State)],
                (false, true, _, true) => [Form.Button(Row.Run<Workspace>(Wording.Write(culture, "Pill.Back"),
                    static held => held.Picture.Approach(held.Document)) with { Help = Wording.Write(culture, "Picture.ReturnToCamera") }, form.State)],
                (false, true, _, false) => [new View.Text(Wording.Write(culture, "Layers.NoPicture")) { Role = TypeRole.Note }],
                _ => [],
            };
            return new View.Flex(PhysicalAxis.Vertical, [.. proof, fields, .. plate, .. tools]) { Gap = Gap.Row };
        }

        View title = Title(workspace, form.State);
        View identity = (workspace.View.Naming.IsSome ? title : Identity(workspace, title, form.State.Hovered)).Stretched(PhysicalAxis.Horizontal);
        View footer = new View.Flex(PhysicalAxis.Horizontal, [
            Original(),
            space,
            History(Wording.Write(LocalText.Culture, "Picture.Undo"), Overlays.IconFor("Undo"), static doc => UndoRecords.Undo(doc)),
            History(Wording.Write(LocalText.Culture, "Picture.Redo"), Overlays.IconFor("Redo"), static doc => UndoRecords.Redo(doc)),
            line with { BoxSizing = new BoxSizing(PanelInterface.Fixed(1f), PanelInterface.Fixed(16f)) },
            .. workspace.BaseLook.Filter(look => workspace.LookChanged && look.Place.Writable).Map(look => Form.Button(
                Row.Run<Workspace>(Wording.Write(culture, "Look.Update"), state =>
                    EffectGallery.Updated(state, new LookEdit.Updated(look.Id, state.Stack), culture)), form.State)).ToSeq(),
            Form.Button(Row.Change<Workspace>(Wording.Write(culture, "Picture.Save"), static state =>
                state with { View = state.View with { Naming = state.View.Naming || Some(LookDraft.Suggested(state)) } }).Styled(icon: Overlays.IconFor("Save")) with {
                Help = Wording.Write(culture, "Picture.SaveLook"),
            }, form.State)]) {
            Align = UnitPoint.Leading, Gap = Gap.Float, BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
        };
        View narrow = Column([identity, tone, effects], Sizing.Fill);
        Sizing columnWidth = Sizing.Fill with { Limits = new(new StyleLength { Controls = 7f }, None) };
        View sideBySide = new View.Flex(PhysicalAxis.Horizontal, Column([tone], columnWidth), Column([effects], columnWidth)) { Gap = Gap.Group }.Grown();
        View wide = new View.Flex(PhysicalAxis.Vertical, identity, sideBySide) { Gap = Gap.Group }.Grown();
        View content = axis == PhysicalAxis.Vertical ? narrow : new View.Fitted(wide, narrow).Grown();
        return new View.Flex(PhysicalAxis.Vertical, content, line, footer) { Gap = Gap.Row }.Grown();

        View Original() {
            string name = Wording.Write(culture, "Picture.Original");
            Bound<bool> shown = Property.Of(static (Workspace state) => state.View.Plain).In(form.State) with {
                Name = name,
                Settable = workspace.Picture.Frame.IsSome,
            };
            Toggle button = new(shown) {
                Form = ControlKind.Momentary, Icon = Overlays.IconFor("Original"),
                Behavior = Behavior.None with { Help = new View.Text(workspace.Picture.Frame.IsSome ? name : Wording.Write(culture, "Layers.NoPicture")) },
            };
            return new View.Fitted(button with { Content = [new View.Text(name)] }, button) { Along = PhysicalAxis.Horizontal };
        }

        static View.Scroll Column(Seq<View> children, Sizing width)
            => new(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, children) { Gap = Gap.Group }) {
                BoxSizing = new BoxSizing(width, Sizing.Fill),
            };

        View History(string label, Option<Icon> icon, Func<RhinoDoc, IO<Unit>> run)
            => Form.Button(Row.Run<Workspace>(label, state => run(state.Document)).Styled(icon: icon) with { Name = None, Help = label }, form.State);

        Field<Workspace, T> Tone<T>(Property<Workspace, T> property, Func<Domain<T>, Scale>? scale = null, bool pictured = false) where T : notnull
            => GradeTrack.WithSamples(scale is null ? property : property with { Domain = state => new Domain<T>.Measured(scale(property.Domain(state))) },
                pictured && workspace.Picture.Frame.IsSome)
                .Styled(arrangement: new Arrangement.List()).Drawn(bound => GradeTrack.Of(bound, proof: pictured && workspace.Picture.Frame.IsSome));
    }

    private static Form<Workspace> LookFields(Workspace workspace, Form<Workspace> form, Looks.Look.Stack active) {
        LookControls controls = workspace.Looks.Controls(active);
        Seq<Row<Workspace>> settings = controls.Settings.Map<Row<Workspace>>(setting => Row.Of(
            setting.Under<Workspace>(static state => Some(state.Stack), static (state, grade) => state with { Stack = grade })));
        Seq<Row<Workspace>> resets = controls.Edits(workspace.Stack).ToOption().Map(change => change.Steps.Map<Row<Workspace>>(step =>
            Row.Change<Workspace>(string.Equals(step.Name, step.Effect.Kind.Name, StringComparison.Ordinal) ? step.Name
                : Wording.Write(form.State.Format.Culture, "Picture.EffectSetting", ("effect", step.Effect.Kind.Name), ("setting", step.Name)),
                state => step.Without(state.Stack).Map(grade => state with { Stack = grade })))).IfNone([]);
        return new Form<Workspace>(form.State, [
            new Group<Workspace>(settings) { Name = active.DisplayName(form.State.Format.Culture) },
            .. resets.IsEmpty ? [] : Seq(new Group<Workspace>(resets) {
                Name = Wording.Write(form.State.Format.Culture, "Picture.History"), Folded = true,
            }),
        ]) { Layout = form.Layout, Relaid = form.Relaid, Pictures = form.Pictures };
    }

    private static Scale Measured<T>(Domain<T> domain, Scale fallback) where T : notnull
        => domain is Domain<T>.Measured measured ? measured.Scale : fallback;

    private static View Title(Workspace workspace, Snapshot<Workspace> snapshot) {
        CultureInfo culture = snapshot.Format.Culture;
        return workspace.View.Naming.Match<View>(
            Some: draft => {
                Bound<string> name = Row.Of(static (Workspace state) => state.View.Naming, static held => held.Name).Member.In(snapshot);
                return new View.Flex(PhysicalAxis.Vertical,
                    new TextField(name with {
                        Edited = edit => edit.Phase == EditPhase.Cancel
                            ? name.Edited(edit) >> Workspace.Write(workspace.Document, static view => view with { Naming = None })
                            : name.Edited(edit),
                    }) { Submitted = Some<Func<string, IO<Unit>>>(text => Saved(workspace, draft with { Name = text })) },
                    new View.Flex(PhysicalAxis.Horizontal,
                        Form.Button(Row.Choose<Workspace, LookPlace>(Wording.Place(draft.Place, culture), static state => state.Looks.SavePlaces,
                            static (state, place) => state with { View = state.View with { Naming = state.View.Naming.Map(held => held with { Place = place }) } }) with {
                            Face = static (_, place) => new Item<LookPlace>(Wording.Place(place, LocalText.Culture)),
                        }, snapshot),
                        Form.Button(Row.Change<Workspace>(Wording.Write(culture, "Picture.Cancel"), static state =>
                            state with { View = state.View with { Naming = None } }), snapshot),
                        Form.Button(Row.Run<Workspace>(Wording.Write(culture, "Picture.Keep"), static state =>
                            state.View.Naming.ToFin(Fault.Of(FinishingReason.Missing, nameof(LookDraft)))
                                .Map(held => Saved(state, held))) with { Emphasis = Emphasis.Primary }, snapshot)));
            },
            None: () => new View.Opening(new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text(workspace.LookHeading(culture)) {
                    Role = TypeRole.Title, MaxLines = 1,
                },
                .. Overlays.IconFor("Down").Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                .. Some(workspace).Filter(static state => state.LookChanged).Map<View>(static _ =>
                    new View.Text(Wording.Write(LocalText.Culture, "Picture.Changed")) { Role = TypeRole.Label }).ToSeq(),
            ]) { Align = UnitPoint.Leading }, new Lazy<View>(() => new Menu<Workspace>(workspace.Looks.Stacks.Map(look =>
                (Row<Workspace>)Row.Run<Workspace>(look.DisplayName(culture), state =>
                    EffectGallery.ApplyLook(state, look, culture)
                    >> Workspace.Write(state.Document, static view => view with { Preview = None }))), snapshot))) {
                Key = new Key.Named(nameof(Title)),
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = Wording.Write(LocalText.Culture, "Picture.Choose") },
            });
    }

    private static View.Flex Identity(Workspace workspace, View title, Option<Key> hover) {
        string cameras = Wording.Write(LocalText.Culture, "Picture.All");
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Flex(PhysicalAxis.Vertical, [
                title,
                new View.Text(Overlays.CameraName(workspace)) { Role = TypeRole.Label, MaxLines = 1 },
                .. workspace.Picture.Frame.Map<View>(frame => new View.Text(Wording.Write(LocalText.Culture, "Picture.Dimensions",
                    ("width", frame.Extent.Width), ("height", frame.Extent.Height))) { Role = TypeRole.Note }).ToSeq(),
            ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal),
            new CameraPlan(workspace) {
                Hover = hover,
                Behavior = Behavior.None with {
                    Part = new Part.Press(_ => Workspace.Write(workspace.Document, static view => view with { Wall = new WallState.Every(view.Wall.Seen) })),
                    Help = new View.Text(cameras),
                },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = cameras },
            }) { Align = UnitPoint.Leading };
    }
}
