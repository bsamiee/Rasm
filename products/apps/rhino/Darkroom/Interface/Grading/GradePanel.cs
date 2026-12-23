using Rasm.RhinoCommon.Documents.Host;
using Darkroom.Interface.Cameras;
using Darkroom.Interface.Picture;
using Darkroom.Looks;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rhino;
using System.Globalization;
using UnitsNet.Units;

namespace Darkroom.Interface.Grading;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GradePanel {
    internal static Property<DarkroomState, float> Contrast { get; } =
        LightPoint.Base<ContrastGrade, float>(Effect.Setting(static (ContrastGrade state) => state.Amount));

    private static readonly Limits s_graph = new(new Metric.Controls(2f), new Metric.Controls(3f));

    private static IO<Unit> Saved(DarkroomState room, LookDraft draft)
        => EffectGallery.Updated(room, new LookEdit.Saved(new Looks.Look.Stack(draft.Id, draft.Name.Trim(), draft.Place, draft.Stack) { Basis = draft.Basis }), LocalText.Culture)
            >> DarkroomState.Write(room.Document, view => view with { Naming = view.Naming.Filter(active => active.Id != draft.Id) });

    internal static View Of(DarkroomState room, Form<DarkroomState> form, PhysicalAxis axis) {
        CultureInfo culture = form.State.Format.Culture;
        Seq<Effect> listed = EffectRows.Visible(room.Stack).Strict();
        View line = DarkroomInterface.Rule(PhysicalAxis.Horizontal);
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
            View button = Form.Button(Row.Change<DarkroomState>(label, state => (state.Picture.Frame.IsSome, state.Walking) switch {
                _ when state.View.Held<TTool>().IsSome => state.Tooled(None),
                (false, _) => Error.New(DarkroomWords.Write(culture, empty)),
                (true, true) => Error.New(DarkroomWords.Write(culture, "Picture.ReturnToCamera")),
                (true, false) => state with { View = DarkroomPanes.OpenTool(state, tool) },
            }) with {
                Name = None,
                Help = label,
                Icon = DarkroomPanes.IconFor(icon),
            }, form.State);
            return room.View.Held<TTool>().IsSome ? button.WithState(StyleState.Chosen) : button;
        }

        static Scale KelvinScale(Domain<double> domain)
            => Measured(domain, Measured(Property.Of(static (WhiteBalance balance) => balance.White.Cct).Domain(WhiteBalance.Default), Scale.Free)) with {
                Notation = new Notation.Physical(TemperatureUnit.Kelvin),
                Step = 1d,
            };

        Bound<float> light = LightPoint.Light.In(form.State);
        Option<string> unmeasured = room.View.Proof.Exists(static proof => proof is PicturePreview.Layer { Mode: LayerProof.Difference })
            ? Some("Levels.InspectingDifference") : Conversions.Present(room.ShowingModel || room.View.ViewportComparison.IsSome, "Levels.InspectingModel");
        View histogram = unmeasured.Map(key => ToneScope.Status(culture, key)).IfNone(() => room.Picture.Levels.Map<View>(levels =>
            ToneScope.Histogram(levels, light, compact: true, activated: Conversions.Present(!room.Walking, DarkroomState.Write(room.Document,
                view => DarkroomPanes.OpenTool(room with { View = view }, new PictureTool.Stops())))) with {
                Behavior = Behavior.None with { Help = new View.Text(DarkroomWords.Write(culture, room.Walking ? "Picture.ReturnToCamera" : "Picture.Graph")) },
            }).IfNone(() => ToneScope.Status(room.Picture, culture))) with { BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Limits = s_graph }) };
        string toneSettings = DarkroomWords.Write(culture, "Picture.ToneSettings");
        Form<DarkroomState> toneFields = form with {
            Key = None,
            Arrangement = new Arrangement.List(),
            Groups = [new Group<DarkroomState>([
                Tone(LightPoint.Light with { Name = DarkroomWords.Write(culture, "Picture.Light") }, ToneScope.ExposureScale, pictured: true),
                Tone(LightPoint.Kelvin with { Name = DarkroomWords.Write(culture, "Picture.Warmth") }, KelvinScale, pictured: true),
                Tone(Contrast with { Name = DarkroomWords.Write(culture, "Picture.Contrast") }, static domain => Measured(domain, Scale.Percent) with {
                    Notation = Scale.Percent.Notation, Step = Scale.Percent.Step,
                }, pictured: true),
                .. advanced ? Seq<Row<DarkroomState>>(
                    Tone(LightPoint.Base<ToneZones, float>(Effect.Setting(static (ToneZones grade) => grade.Zones.Highlights.Master))
                        with { Name = DarkroomWords.Write(culture, "Picture.Highlights") }),
                    Tone(LightPoint.Base<ToneZones, float>(Effect.Setting(static (ToneZones grade) => grade.Zones.Shadows.Master))
                        with { Name = DarkroomWords.Write(culture, "Picture.Shadows") }),
                    Tone(LightPoint.Tint with { Name = DarkroomWords.Write(culture, "Picture.Tint") }),
                    Tone(LightPoint.Base<ContrastGrade, float>(Effect.Setting(static (ContrastGrade grade) => grade.Pivot))),
                    Tone(LightPoint.Base<ContrastGrade, float>(Effect.Setting(static (ContrastGrade grade) => grade.Vibrance))),
                    Tone(LightPoint.Base<ContrastGrade, float>(Effect.Setting(static (ContrastGrade grade) => grade.Saturation)))) : [],
            ])],
        };
        View tone = new View.Flex(PhysicalAxis.Vertical, [
            Section(DarkroomWords.Write(culture, "Picture.Tone"), [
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
                Tool("Levels", DarkroomWords.Write(culture, "Rail.Stops"), "Levels.NoPicture", new PictureTool.Stops()),
                Tool("Aim", DarkroomWords.Write(culture, "Rail.Light"), "Picture.EmptyHint", new PictureTool.Light()),
            ]),
            histogram,
            .. room.Picture.Levels.IsSome && unmeasured.IsNone ? ToneScope.ClippingRows(room.Picture, culture, compact: true) : [],
            toneFields,
            .. room.BaseLook.Map(active => LookFields(room, form, active)).ToSeq(),
            .. room.View.Held<PictureTool.Light>().Map<View>(_ => new View.Opening(
                new View.Text(DarkroomWords.Write(culture, "Light.Actions")) { Role = TypeRole.Label },
                new Lazy<View>(() => new Menu<DarkroomState>(LightPoint.Actions(culture).Filter(action => action.Shown(room))
                    .Map(static action => (Row<DarkroomState>)action), form.State))) {
                Key = new Key.Named(nameof(LightPoint.Actions)),
            }).ToSeq(),
        ]) { Gap = Gap.Inset }.Stretched(PhysicalAxis.Horizontal);
        string add = DarkroomWords.Write(culture, listed.IsEmpty ? "Picture.First" : "Picture.AddEffect");
        View effects = new View.Flex(PhysicalAxis.Vertical, [
            Section(DarkroomWords.Write(culture, "Picture.Effects"), [
                new View.Text(listed.Count.ToString(culture)) { Role = TypeRole.Note },
                space,
                .. Some(room).Filter(_ => !listed.IsEmpty)
                    .Map(_ => Tool("Layers", DarkroomWords.Write(culture, "Picture.Layers"), "Layers.NoPicture", new PictureTool.Layers())).ToSeq(),
                Form.Button(DarkroomInterface.Find with { Name = None, Help = add, Icon = DarkroomPanes.IconFor("Add") }, form.State),
            ]),
            .. listed.IsEmpty ? [] : Seq(Form.Button(EffectRows.Films(form.State, new Arrangement.List(), Some<Func<Effect, View>>(Detail)),
                form.State).Stretched(PhysicalAxis.Horizontal)),
        ]) { Gap = Gap.Inset }.Stretched(PhysicalAxis.Horizontal);
        View Detail(Effect effect) {
            Option<MeasuredValue.Reach> reach = room.Picture.Reaches.Find(effect.Id);
            Key film = EffectRows.FilmKey(effect);
            bool near = form.State.Hovered.Exists(key => key.Within(film));
            Seq<GuideRole> missing = EffectRows.MissingGuides(room, effect);
            bool available = room.Picture.Frame.IsSome && missing.IsEmpty;
            bool comparable = available && !room.Walking;
            bool emphasized = near || effect.Kind.Scale == EffectScale.Fine;
            Option<string> formation = EffectLayers.Formation(effect, culture);
            string note = DarkroomWords.FilmCaption(effect, reach, emphasized, culture);
            Seq<View> plate = room.Picture.Frame.Filter(_ => available && formation.IsNone).Map<View>(frame => new EffectPlate(
                new View.Flex(PhysicalAxis.Vertical,
                    new View.Text(DarkroomWords.Write(culture, "Picture.EffectDifference")) { Role = TypeRole.Label },
                    new View.Text(note) { Role = TypeRole.Note }) { Gap = Gap.Inner },
                Some<View>(new Film(room, effect, emphasized)), RenderPicture.Aspect(frame.Extent), effect.On, near) { Key = film }).ToSeq();
            Form<DarkroomState> fields = form with {
                Key = DarkroomInterface.KeyOf(effect.Id),
                Groups = effect.Read(new EffectParameters(Some(room))).Map(group =>
                    group.Under<DarkroomState>(state => state.Stack.Find(effect.Id), static (state, held) =>
                        state.Stack.Applied(new EffectEdit.Replace(held)).Map(stack => state with { Stack = stack }))),
            };
            Seq<View> proof = effect.Kind.Strength.Filter(_ => comparable).Map<View>(main => {
                string test = DarkroomWords.Write(culture, "Picture.Test");
                IO<Unit> run = EffectRows.Test(room, effect, main.Key);
                return new View.Flex(PhysicalAxis.Horizontal, [
                    new LivePicture(EffectRows.Proof(room, effect)) {
                        Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = effect.Kind.Name },
                        BoxSizing = new BoxSizing(DarkroomInterface.Fixed(EffectRows.PatchSize.Width), DarkroomInterface.Fixed(EffectRows.PatchSize.Height)),
                        Style = new(None) { Opacity = effect.On ? Fraction.MaxValue : Fraction.Create(0.55f) },
                    },
                    new View.Flex(PhysicalAxis.Vertical,
                        new View.Text(test) { Role = TypeRole.Label },
                        new View.Text(DarkroomWords.Write(culture, "Picture.Detail")) { Role = TypeRole.Note }) { Gap = Gap.Inner }
                        .Stretched(PhysicalAxis.Horizontal),
                    .. DarkroomPanes.IconFor("Steps").Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                ]) {
                    Key = EffectRows.ProofKey(effect),
                    Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = test },
                    Behavior = Behavior.None with { Part = new Part.Press(_ => run) },
                    Align = UnitPoint.Center, Gap = Gap.Inset, Style = new(StyleRole.Button),
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                };
            }).ToSeq();
            Seq<View> tools = (comparable, missing.IsEmpty, room.CanRender, room.Walking) switch {
                (true, _, _, _) => [EffectLayers.Comparison(room, effect, culture)],
                (false, false, true, _) => [Form.Button(RenderRows.RenderAction(room, culture) with { Name = DarkroomWords.Write(culture, "Picture.RenderChannels") }, form.State)],
                (false, true, _, true) => [Form.Button(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Pill.Back"),
                    static held => held.Picture.Approach(held.Document)) with { Help = DarkroomWords.Write(culture, "Picture.ReturnToCamera") }, form.State)],
                (false, true, _, false) => [new View.Text(DarkroomWords.Write(culture, "Layers.NoPicture")) { Role = TypeRole.Note }],
                _ => [],
            };
            return new View.Flex(PhysicalAxis.Vertical, [.. proof, fields, .. plate, .. tools]) { Gap = Gap.Row };
        }

        View title = Title(room, form.State);
        View identity = (room.View.Naming.IsSome ? title : Identity(room, title, form.State.Hovered)).Stretched(PhysicalAxis.Horizontal);
        View footer = new View.Flex(PhysicalAxis.Horizontal, [
            Original(),
            space,
            History(DarkroomWords.Write(LocalText.Culture, "Picture.Undo"), DarkroomPanes.IconFor("Undo"), static doc => UndoRecords.Undo(doc)),
            History(DarkroomWords.Write(LocalText.Culture, "Picture.Redo"), DarkroomPanes.IconFor("Redo"), static doc => UndoRecords.Redo(doc)),
            line with { BoxSizing = new BoxSizing(DarkroomInterface.Fixed(1f), DarkroomInterface.Fixed(16f)) },
            .. room.BaseLook.Filter(look => room.LookChanged && look.Place.Writable).Map<View>(look => Form.Button(
                Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Look.Update"), state =>
                    EffectGallery.Updated(state, new LookEdit.Updated(look.Id, state.Stack), culture)), form.State)).ToSeq(),
            Form.Button(Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Picture.Save"), static state =>
                state with { View = state.View with { Naming = state.View.Naming || Some(LookDraft.Suggested(state)) } }) with {
                Icon = DarkroomPanes.IconFor("Save"),
                Help = DarkroomWords.Write(culture, "Picture.SaveLook"),
            }, form.State)]) {
            Align = UnitPoint.Leading, Gap = Gap.Float, BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
        };
        View narrow = Column([identity, tone, effects], Sizing.Fill);
        Sizing columnWidth = Sizing.Fill with { Limits = new(new Metric.Controls(7f), None) };
        View sideBySide = new View.Flex(PhysicalAxis.Horizontal, Column([tone], columnWidth), Column([effects], columnWidth)) { Gap = Gap.Group }.Grown();
        View wide = new View.Flex(PhysicalAxis.Vertical, identity, sideBySide) { Gap = Gap.Group }.Grown();
        View content = axis == PhysicalAxis.Vertical ? narrow : new View.Fitted(wide, narrow).Grown();
        return new View.Flex(PhysicalAxis.Vertical, content, line, footer) { Gap = Gap.Row }.Grown();

        View Original() {
            string name = DarkroomWords.Write(culture, "Picture.Original");
            Bound<bool> shown = Property.Of(static (DarkroomState state) => state.View.Plain).In(form.State) with {
                Name = name,
                Settable = room.Picture.Frame.IsSome,
            };
            Toggle button = new(shown) {
                Form = ControlForm.Momentary, Icon = DarkroomPanes.IconFor("Original"),
                Behavior = Behavior.None with { Help = new View.Text(room.Picture.Frame.IsSome ? name : DarkroomWords.Write(culture, "Layers.NoPicture")) },
            };
            return new View.Fitted(button with { Content = [new View.Text(name)] }, button) { Along = PhysicalAxis.Horizontal };
        }

        static View.Scroll Column(Seq<View> children, Sizing width)
            => new(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, children) { Gap = Gap.Group }) {
                BoxSizing = new BoxSizing(width, Sizing.Fill),
            };

        View History(string label, Option<Icon> icon, Func<RhinoDoc, IO<Unit>> run)
            => Form.Button(Row.Run<DarkroomState>(label, state => run(state.Document)) with { Icon = icon, Name = None, Help = label }, form.State);

        Field<DarkroomState, T> Tone<T>(Property<DarkroomState, T> property, Func<Domain<T>, Scale>? scale = null, bool pictured = false) where T : notnull
            => GradeTrack.WithSamples(scale is null ? property : property with { Domain = state => new Domain<T>.Measured(scale(property.Domain(state))) },
                pictured && room.Picture.Frame.IsSome) with {
                Arrangement = new Arrangement.List(),
                Control = new FieldForm<T>.Drawn(bound => GradeTrack.Of(bound, proof: pictured && room.Picture.Frame.IsSome)),
            };
    }

    private static Form<DarkroomState> LookFields(DarkroomState room, Form<DarkroomState> form, Looks.Look.Stack active) {
        LookControls controls = room.Looks.Controls(active);
        Seq<Row<DarkroomState>> settings = controls.Settings.Map<Row<DarkroomState>>(setting => Row.Of(
            setting.Under<DarkroomState>(static state => Some(state.Stack), static (state, grade) => state with { Stack = grade })));
        Seq<Row<DarkroomState>> resets = controls.Edits(room.Stack).ToOption().Map(change => change.Steps.Map<Row<DarkroomState>>(step =>
            Row.Change<DarkroomState>(step.Name, state => step.Reset(state.Stack).Map(grade => state with { Stack = grade })))).IfNone([]);
        return new Form<DarkroomState>(form.State, [
            new Group<DarkroomState>(settings) { Name = active.DisplayName(form.State.Format.Culture) },
            .. resets.IsEmpty ? [] : Seq(new Group<DarkroomState>(resets) {
                Name = DarkroomWords.Write(form.State.Format.Culture, "Picture.History"), Folded = true,
            }),
        ]) { Layout = form.Layout, Relaid = form.Relaid, Pictures = form.Pictures };
    }

    private static Scale Measured<T>(Domain<T> domain, Scale fallback) where T : notnull
        => domain is Domain<T>.Measured measured ? measured.Scale : fallback;

    private static View Title(DarkroomState room, Snapshot<DarkroomState> snapshot) {
        CultureInfo culture = snapshot.Format.Culture;
        return room.View.Naming.Match<View>(
            Some: draft => {
                Bound<string> name = Row.Of(static (DarkroomState state) => state.View.Naming, static held => held.Name).Member.In(snapshot);
                return new View.Flex(PhysicalAxis.Vertical,
                    new TextField(name with {
                        Edited = edit => edit.Phase == EditPhase.Cancel
                            ? name.Edited(edit) >> DarkroomState.Write(room.Document, static view => view with { Naming = None })
                            : name.Edited(edit),
                    }) { Submitted = Some<Func<string, IO<Unit>>>(text => Saved(room, draft with { Name = text })) },
                    new View.Flex(PhysicalAxis.Horizontal,
                        Form.Button(Row.Choose<DarkroomState, LookPlace>(DarkroomWords.Place(draft.Place, culture), static state => state.Looks.SavePlaces,
                            static (state, place) => state with { View = state.View with { Naming = state.View.Naming.Map(held => held with { Place = place }) } }) with {
                            Face = static (_, place) => new Item<LookPlace>(DarkroomWords.Place(place, LocalText.Culture)),
                        }, snapshot),
                        Form.Button(Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Picture.Cancel"), static state =>
                            state with { View = state.View with { Naming = None } }), snapshot),
                        Form.Button(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Picture.Keep"), static state =>
                            state.View.Naming.ToFin(Fault.Of(DarkroomReason.Missing, nameof(LookDraft)))
                                .Map(held => Saved(state, held))) with { Emphasis = Emphasis.Primary }, snapshot)));
            },
            None: () => new View.Opening(new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text(room.LookHeading(culture)) {
                    Role = TypeRole.Title, MaxLines = 1,
                },
                .. DarkroomPanes.IconFor("Down").Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                .. Some(room).Filter(static state => state.LookChanged).Map<View>(static _ =>
                    new View.Text(DarkroomWords.Write(LocalText.Culture, "Picture.Changed")) { Role = TypeRole.Label }).ToSeq(),
            ]) { Align = UnitPoint.Leading }, new Lazy<View>(() => new Menu<DarkroomState>(room.Looks.Stacks.Map(look =>
                (Row<DarkroomState>)Row.Run<DarkroomState>(look.DisplayName(culture), state =>
                    EffectGallery.ApplyLook(state, look, culture)
                    >> DarkroomState.Write(state.Document, static view => view with { Preview = None }))), snapshot))) {
                Key = new Key.Named(nameof(Title)),
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = DarkroomWords.Write(LocalText.Culture, "Picture.Choose") },
            });
    }

    private static View.Flex Identity(DarkroomState room, View title, Option<Key> hover) {
        string cameras = DarkroomWords.Write(LocalText.Culture, "Picture.All");
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Flex(PhysicalAxis.Vertical, [
                title,
                new View.Text(DarkroomPanes.CameraName(room)) { Role = TypeRole.Label, MaxLines = 1 },
                .. room.Picture.Frame.Map<View>(frame => new View.Text(DarkroomWords.Write(LocalText.Culture, "Picture.Dimensions",
                    ("width", frame.Extent.Width), ("height", frame.Extent.Height))) { Role = TypeRole.Note }).ToSeq(),
            ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal),
            new CameraPlan(room) {
                Hover = hover,
                Behavior = Behavior.None with {
                    Part = new Part.Press(_ => DarkroomState.Write(room.Document, static view => view with { Wall = new WallState.Every(view.Wall.Seen) })),
                    Help = new View.Text(cameras),
                },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = cameras },
            }) { Align = UnitPoint.Leading };
    }
}
