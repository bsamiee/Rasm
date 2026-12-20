using System.Globalization;
using System.Numerics;
using Darkroom.Looks;
using Darkroom.Queue;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Metal.Passes;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Presentation;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Controls;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Rhino;
using SkiaSharp;
using UnitsNet.Units;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class EffectRows {
    internal static SKSizeI PatchSize { get; } = new(66, 36);

    private const int ProofSteps = 9;
    private static readonly Notation.Number s_stops = PicturePart.Stops with { Decimals = 2 };

    private static readonly Property<DarkroomState, float> s_contrast =
        LightPoint.Base<ContrastGrade, float>(Effect.Setting(static (ContrastGrade state) => state.Amount));

    // --- [LOOKS]

    private static IO<Unit> Saved(DarkroomState room, LookDraft draft)
        => Updated(room, new LookEdit.Saved(new Looks.Look.Stack(draft.Id, draft.Name.Trim(), draft.Place, draft.Stack)), LocalText.Culture)
            >> DarkroomState.Write(room.Document, view => view with { Naming = view.Naming.Filter(active => active.Id != draft.Id) });

    public static Seq<Group<DarkroomState>> Groups { get; } = [
        new() {
            Content = static (snapshot, _, _, query) => snapshot.Targets.Head.ToSeq().Bind(room =>
                room.RenderingPreview ? Rendering(room, snapshot.Format.Culture) : query.Value.Match(
                    Some: text => Gallery(room, query, text, snapshot.Format.Culture),
                    None: static () => [])),
        },
    ];

    internal static View Picture(DarkroomState room, Form<DarkroomState> form, PhysicalAxis axis) {
        CultureInfo culture = form.State.Format.Culture;
        Seq<Effect> listed = Visible(room.Stack).Strict();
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
                Tone(s_contrast with { Name = DarkroomWords.Write(culture, "Picture.Contrast") }, static domain => Measured(domain, Scale.Percent) with {
                    Notation = Scale.Percent.Notation, Step = Scale.Percent.Step,
                }, pictured: true),
                .. advanced ? Seq<Row<DarkroomState>>(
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
            .. room.Picture.Levels.IsSome && unmeasured.IsNone ? ToneScope.Clipping(room.Picture, culture, compact: true) : [],
            toneFields,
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
            .. listed.IsEmpty ? [] : Seq(Form.Button(Films(form.State, new Arrangement.List(), Some<Func<Effect, View>>(Detail)),
                form.State).Stretched(PhysicalAxis.Horizontal)),
        ]) { Gap = Gap.Inset }.Stretched(PhysicalAxis.Horizontal);
        View Detail(Effect effect) {
            Option<MeasuredValue.Reach> reach = room.Picture.Reaches.Find(effect.Id);
            Key film = FilmKey(effect);
            bool near = form.State.Hovered.Exists(key => key.Within(film));
            Seq<GuideRole> missing = MissingGuides(room, effect);
            bool available = room.Picture.Frame.IsSome && missing.IsEmpty;
            bool comparable = available && !room.Walking;
            bool emphasized = near || effect.Kind.Scale == EffectScale.Fine;
            Option<string> formation = Formation(effect, culture);
            string note = DarkroomWords.FilmCaption(effect, reach, emphasized, culture);
            Seq<View> plate = room.Picture.Frame.Filter(_ => available && formation.IsNone).Map<View>(frame => new EffectPlate(
                new View.Flex(PhysicalAxis.Vertical,
                    new View.Text(DarkroomWords.Write(culture, "Picture.EffectDifference")) { Role = TypeRole.Label },
                    new View.Text(note) { Role = TypeRole.Note }) { Gap = Gap.Inner },
                Some<View>(new Film(room, effect, emphasized)), FrameAspect(frame.Extent), effect.On, near) { Key = film }).ToSeq();
            Form<DarkroomState> fields = form with {
                Key = DarkroomInterface.KeyOf(effect.Id),
                Groups = effect.Read(new Settings(Some(room))).Map(group =>
                    group.Under<DarkroomState>(state => state.Stack.Find(effect.Id), static (state, held) =>
                        state.Stack.Applied(new EffectEdit.Replace(held)).Map(stack => state with { Stack = stack }))),
            };
            Seq<View> proof = effect.Kind.Strength.Filter(_ => comparable).Map<View>(main => {
                string test = DarkroomWords.Write(culture, "Picture.Test");
                IO<Unit> run = Test(room, effect, main.Key);
                return new View.Flex(PhysicalAxis.Horizontal, [
                    new LivePicture(Proof(room, effect)) {
                        Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = effect.Kind.Name },
                        BoxSizing = new BoxSizing(DarkroomInterface.Fixed(PatchSize.Width), DarkroomInterface.Fixed(PatchSize.Height)),
                        Style = new(None) { Opacity = effect.On ? Fraction.MaxValue : Fraction.Create(0.55f) },
                    },
                    new View.Flex(PhysicalAxis.Vertical,
                        new View.Text(test) { Role = TypeRole.Label },
                        new View.Text(DarkroomWords.Write(culture, "Picture.Detail")) { Role = TypeRole.Note }) { Gap = Gap.Inner }
                        .Stretched(PhysicalAxis.Horizontal),
                    .. DarkroomPanes.IconFor("Steps").Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                ]) {
                    Key = ProofKey(effect),
                    Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = test },
                    Behavior = Behavior.None with { Part = new Part.Press(_ => run) },
                    Align = UnitPoint.Center, Gap = Gap.Inset, Style = new(StyleRole.Button),
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                };
            }).ToSeq();
            Seq<View> tools = (comparable, missing.IsEmpty, room.CanRender, room.Walking) switch {
                (true, _, _, _) => [Comparison(room, effect, culture)],
                (false, false, true, _) => [Form.Button(RenderAction(room, culture) with { Name = DarkroomWords.Write(culture, "Picture.RenderChannels") }, form.State)],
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
                    Updated(state, new LookEdit.Updated(look.Id, state.Stack), culture)), form.State)).ToSeq(),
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
            => WithSamples(scale is null ? property : property with { Domain = state => new Domain<T>.Measured(scale(property.Domain(state))) },
                pictured && room.Picture.Frame.IsSome) with {
                Arrangement = new Arrangement.List(),
                Control = new FieldForm<T>.Drawn(bound => Track(bound, proof: pictured && room.Picture.Frame.IsSome)),
            };
    }

    private static Scale Measured<T>(Domain<T> domain, Scale fallback) where T : notnull
        => domain is Domain<T>.Measured measured ? measured.Scale : fallback;

    private static readonly Limits s_graph = new(new Metric.Controls(2f), new Metric.Controls(3f));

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
                    ApplyLook(state, look, culture)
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
            new ViewRows.Plan(room) {
                Hover = hover,
                Behavior = Behavior.None with {
                    Part = new Part.Press(_ => DarkroomState.Write(room.Document, static view => view with { Wall = new WallState.Every(view.Wall.Seen) })),
                    Help = new View.Text(cameras),
                },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = cameras },
            }) { Align = UnitPoint.Leading };
    }

    // --- [BARS]

    private static readonly StyleRole s_bed = new();
    private static readonly StyleRole s_open = new();
    private static readonly StyleSheet s_proofTrack = TrackStyle(proof: true);
    private static readonly StyleSheet s_numericTrack = TrackStyle(proof: false);

    private static readonly StyleSheet s_openStyle = new([(s_open, ViewStyle.Unpainted with {
        Shape = new Shape.Rounded(),
        Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.10f)))),
        Lengths = [(StyleLength.Inset, Gap.Inset), (StyleLength.Radius, new Metric.Points(4f))],
    })]);

    private static Bar<T> Track<T>(Bound<T> bound, bool proof = false, Option<View> label = default) where T : notnull {
        float height = proof ? 26f : 15f;
        float inset = proof ? 0f : 4f / height;
        AxisRange band = AxisRange.Validated(inset, 1f - inset).ThrowIfFail();
        View caption = bound.Refused.Match<View>(
            Some: static error => new View.Text(error.Message) { Style = new(StyleRole.Caption) { States = [StyleState.Refused] }, MaxLines = 1 },
            None: () => label.IfNone(() => new View.Text(bound.Name) { Role = TypeRole.Label, MaxLines = 1 }));
        return new Bar<T>(bound) {
            Key = bound.Key,
            Spoken = Accessible.Derived with { LabelledBy = caption.Key || Some(bound.Key.Caption()) },
            Neutral = bound.Default.Bind(static value => Domain.Number(value)),
            Band = band,
            Thumb = new BoxSizing(DarkroomInterface.Fixed(2f), DarkroomInterface.Fixed(height)),
            Behind = [new View.Mark(new Figure.Region { Second = band }) { Style = new(s_bed) }],
            Presentation = Some<Func<(View Track, View Entry), View>>(parts => new View.Flex(PhysicalAxis.Vertical,
                new View.Flex(PhysicalAxis.Horizontal, caption.Stretched(PhysicalAxis.Horizontal) with { Key = caption.Key || Some(bound.Key.Caption()) }, parts.Entry) {
                    Align = UnitPoint.Leading, Gap = Gap.Inner,
                }.Stretched(PhysicalAxis.Horizontal),
                parts.Track with { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(height)) }) {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Gap = Gap.Inner,
                Style = new(None) { Rules = proof ? s_proofTrack : s_numericTrack },
            }),
        };
    }

    private static StyleSheet TrackStyle(bool proof) => new([
        (s_bed, ViewStyle.Unpainted with { Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.145f)))) }),
        (StyleRole.Grid, TrackLine(DarkroomInterface.Inked(Fraction.Create(proof ? 0.16f : 0.27f)))),
        (StyleRole.Needle, TrackLine(DarkroomInterface.Inked(Fraction.Create(proof ? 0.80f : 0.67f)))),
        (StyleRole.Handle, TrackLine(new ColorValue.Ground()) with {
            Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.MaxValue))),
            States = [(StyleState.Hovered, ViewStyle.Unpainted with {
                Fills = Seq<Material>(new Material.Solid(new ColorValue.Hue(PaletteHue.Mark))),
            })],
        }),
        (StyleRole.Span, ViewStyle.Unpainted with {
            Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(proof ? 0.15f : 0.55f)))),
        }),
    ]);

    private static ViewStyle TrackLine(ColorValue ink) => ViewStyle.Unpainted with {
        Strokes = Seq(new Stroke(ink)),
        Lengths = [(StyleLength.Stroke, new Metric.Stems(1f))],
    };

    // --- [RENDER]

    internal static Group<DarkroomState> Render { get; } = new() {
        Content = static (snapshot, _, _, _) => snapshot.Targets.Head.ToSeq().Bind(room => Rendering(room, snapshot.Format.Culture)),
    };

    internal static Seq<Row<DarkroomState>> Rendering(DarkroomState room, CultureInfo culture)
        => room.Picture.Active.Filter(_ => room.RenderingPreview).Match(
            Some: active => DarkroomPanes.ActiveRender(room, culture) + Some(room.Picture)
                .Filter(picture => picture.SourceId == active.Id && picture.Frame.IsSome)
                .Map<Row<DarkroomState>>(_ => RenderSource(culture, Some(DarkroomWords.FormatSpan(active.State.Elapsed, culture)))).ToSeq(),
            None: () => room.Picture.Frame.Match(_ => Rendered(room, culture), static () => []));

    private static Display<DarkroomState> RenderSource(CultureInfo culture, Option<string> note)
        => new((room, _) => room.Picture.Frame.Map<View>(source => {
            string camera = DarkroomPanes.CameraName(room);
            string dimensions = DarkroomWords.Write(culture, "Picture.Dimensions", ("width", source.Extent.Width), ("height", source.Extent.Height));
            View proof = new LivePicture(new ItemPicture.Live((source, room.Picture.Revision), size =>
                RenderPicture.Frame(PictureCache.Of(room.Document), room, EffectChain.Empty, None, size))) {
                BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Controls(3f)), new Sizing.Fixed(new Metric.Controls(2f))),
                Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = camera },
            };
            View details = new View.Flex(PhysicalAxis.Vertical, [
                new View.Text(camera) { Role = TypeRole.Heading },
                new View.Text(dimensions) { Role = TypeRole.Note },
                .. note.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note }).ToSeq(),
            ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
            return new View.Fitted(
                new View.Flex(PhysicalAxis.Horizontal, proof, details) { Gap = Gap.Group, Align = UnitPoint.Leading },
                new View.Flex(PhysicalAxis.Vertical, proof, details) { Gap = Gap.Inner }) {
                Key = new Key.Named(nameof(RenderSource)),
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content),
            };
        }));

    internal static Operation<DarkroomState> RenderAction(DarkroomState room, CultureInfo culture)
        => Row.Run<DarkroomState>(DarkroomWords.Write(culture, room.Picture.Frame.IsSome ? "Picture.Again" : "Picture.RenderEmpty"),
            static state => QueueRun.Act(state.Document, new RunAct.Now(state.Now))) with {
            Shown = static state => state.CanRender,
        };

    private static Option<string> RenderTiming(DarkroomState room, CultureInfo culture) {
        QueuedRender entry = room.Now;
        Option<string> span = room.Run.Time(entry).Map(time => DarkroomWords.FormatSpan(time, culture))
            .Map(text => entry.Clay.IsSome ? DarkroomWords.Write(culture, "Picture.ClaySpan", ("span", text)) : text);
        Option<string> clock = room.Run.TakeOf(entry.Id).Bind(static take => take.FinishedAt).Map(at => DarkroomWords.FormatClock(at, DarkroomPlugIn.Zone, culture));
        return (from length in span
                from at in clock
                select DarkroomWords.Write(culture, "Picture.SpanClock", ("span", length), ("clock", at))) || span || clock;
    }

    private static Factor FrameAspect(PixelExtent extent) => Factor.Clamped((float)extent.Width / extent.Height);

    private static Seq<Row<DarkroomState>> Rendered(DarkroomState room, CultureInfo culture)
        => [
            RenderSource(culture, RenderTiming(room, culture)),
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Picture.Return"), static state => ViewRows.Page(state, DarkroomInterface.Picture)),
            new Group<DarkroomState>(WithSamples(LightPoint.Light), WithSamples(LightPoint.Kelvin),
                WithSamples(s_contrast with { Name = DarkroomWords.Write(culture, "Picture.Contrast") })) {
                Name = DarkroomWords.Write(culture, "Picture.Test"), Folded = true,
            },
            .. Some(room.Picture.Changes.Count).Filter(static count => count > 0).Map(count => (Row<DarkroomState>)Row.Change<DarkroomState>(
                DarkroomWords.Write(culture, "Picture.ChangesCount", ("count", count)),
                static state => state.Tooled(state.View.Held<PictureTool.Changes>().IsSome ? None : Some<PictureTool>(new PictureTool.Changes())))).ToSeq(),
        ];

    private static Field<DarkroomState, T> WithSamples<T>(Property<DarkroomState, T> property, bool pictured = true) where T : notnull
        => new(property) {
            Steps = Conversions.Present<(int, Func<DarkroomState, Option<ItemPicture>>)>(pictured, (ProofSteps, static stepped =>
                Patch(stepped, stepped.Stack, EffectScale.Broad, stepped.View.Spot))),
        };

    private static Seq<GuideRole> MissingGuides(DarkroomState room, Seq<GuideRole> required)
        => room.Picture.Frame.Map(frame => {
            HashSet<RenderChannel> available = toHashSet(frame.Channels);
            return required.Distinct().Filter(role => !available.Contains(role.Channel));
        }).IfNone([]);

    private static Seq<GuideRole> MissingGuides(DarkroomState room, Effect effect)
        => MissingGuides(room, (effect with { On = true, Mix = effect.Mix is 0f ? 1f : effect.Mix }).Needs.Guides);

    private static Option<string> MissingNote(Seq<GuideRole> guides, CultureInfo culture)
        => Some(guides).Filter(static needed => !needed.IsEmpty).Map(needed => DarkroomWords.Write(culture, "Picture.NeedsChannels", ("channels",
            DarkroomWords.FormatList(needed.Map(role => GuideName(role, culture)), culture))));

    private static string GuideName(GuideRole role, CultureInfo culture)
        => DarkroomWords.Write(culture, role.Map(depth: "Files.Layer.Distance", normal: "Compare.Normal", albedo: "Files.Layer.Albedo",
            objectId: "Files.Layer.Objects", materialId: "Files.Layer.Materials"));

    private static Option<ItemPicture> Patch(DarkroomState room, EffectChain stack, EffectScale scale, UnitPoint spot)
        => room.Picture.Frame.Map<ItemPicture>(frame => new ItemPicture.Live((frame, room.Picture.Revision, stack, scale, spot),
            size => RenderPicture.Patch(PictureCache.Of(room.Document), room, stack, scale, spot, size)));

    internal static UnitPoint Spot(DarkroomState room, Effect effect)
        => effect.Kind.Scale == EffectScale.Fine ? room.View.Spot : room.Picture.SpotFor(effect.Id, room.View.Spot).IfNone(room.View.Spot);

    private static Option<(int Count, Func<Effect, Option<ItemPicture>> Picture)> Samples(DarkroomState room, Effect effect, Key setting)
        => Some<(int, Func<Effect, Option<ItemPicture>>)>((ProofSteps, stepped =>
            (PicturePart.Offers(effect, setting) ? PicturePart.Flattened(stepped, setting) : stepped)
                .Bind(flat => room.Stack.Applied(new EffectEdit.Replace(flat with { On = true })))
                .ToOption().Bind(stack => Patch(room, stack, effect.Kind.Scale, Spot(room, effect)))))
            .Filter(_ => room.Picture.Frame.IsSome && MissingGuides(room, effect).IsEmpty);

    // --- [FILMS]

    private static Seq<Effect> Visible(EffectChain stack) => stack.Effects.Filter(effect => !stack.IsBase(effect)).Rev();

    private static Key EffectNameKey(Effect effect) => new Key.Named(nameof(EffectKind.Name)).Under(DarkroomInterface.KeyOf(effect.Id));

    private static Key FilmKey(Effect effect) => new Key.Named(nameof(Films)).Under(DarkroomInterface.KeyOf(effect.Id));

    internal static Key ProofKey(Effect effect) => new Key.Named(nameof(RenderPicture.Proof)).Under(DarkroomInterface.KeyOf(effect.Id));

    private static ItemPicture.Live Proof(DarkroomState room, Effect effect)
        => new((room.Picture.SourceId, room.Picture.Revision, room.Stack, effect.Id, room.View.Spot), size => {
            Effect enabled = effect with { On = true };
            return RenderPicture.Proof(PictureCache.Of(room.Document), room,
                room.Stack.Applied(new EffectEdit.Replace(enabled)), enabled, size);
        });

    private static Fin<EffectChain> Edited(EffectChain stack, Seq<Effect> before, Seq<Effect> after) {
        HashMap<Guid, Effect> next = toHashMap(after.Map(static effect => (effect.Id, effect)));
        Seq<EffectEdit> edits = before.Bind(effect => next.Find(effect.Id).Match<Seq<EffectEdit>>(
            Some: changed => effect == changed ? [] : [new EffectEdit.Replace(changed)],
            None: () => [new EffectEdit.Remove(effect.Id)]));
        HashSet<Guid> existing = toHashSet(before.Map(static effect => effect.Id));
        Seq<EffectEdit> added = after.Filter(effect => !existing.Contains(effect.Id)).Map<EffectEdit>(static effect => new EffectEdit.Insert(effect));
        return Fault.Unless(after.Count == next.Count, ImagingReason.Repeated, nameof(Effect.Id)).Bind(_ => stack.Applied(edits + added)).Bind(updated => {
            Seq<Guid> order = after.Map(static film => film.Id);
            Seq<Guid> slots = updated.Effects.Filter(effect => next.ContainsKey(effect.Id)).Map(static effect => effect.Id);
            HashMap<Guid, Guid> positions = toHashMap(slots.Zip(order));
            return slots.SequenceEqual(order) ? updated : updated.Applied(updated.Effects.Map<EffectEdit>((effect, index) =>
                new EffectEdit.Move(positions.Find(effect.Id).IfNone(effect.Id), index)));
        });
    }

    private static Fin<DarkroomState> Written(DarkroomState room, Seq<Effect> films)
        => Edited(room.Stack, room.Stack.Effects.Filter(effect => !room.Stack.IsBase(effect)).Strict(), films.Rev()).Map(stack => room with {
            Stack = stack,
            View = room.View with {
                Open = room.View.Open.Filter(id => stack.Find(id).IsSome),
                Preview = room.View.Preview.Filter(preview => preview is not PicturePreview.Layer layer || stack.Find(layer.Id).IsSome),
            },
        });

    private static readonly Property<Effect, float> s_mix = Property.Of(static (Effect held) => held.Mix);

    extension(EffectKind kind) {
        internal Option<Property<Effect>> Strength => kind.Main || Some<Property<Effect>>(s_mix).Filter(_ => kind.Mixes);
    }

    private static (Property<Effect> Value, bool Varied) DisplayedStrength(Effect effect, Property<Effect> main) {
        Property<Effect, (double First, double Second)> endpoints = PicturePart.Endpoints(main);
        return endpoints.Read(effect).IsSome ? (endpoints, true) : (main, false);
    }

    private static Operation<Effect> Variation(DarkroomState room, Key setting)
        => Row.Run<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.Two"), held => PicturePart.OpenVariation(room, held, setting)) with {
            Icon = DarkroomPanes.IconFor("Two"),
        };

    internal static Items<DarkroomState, Effect> Films(Snapshot<DarkroomState> snapshot, Arrangement.List layout, Option<Func<Effect, View>> detail = default) {
        CultureInfo culture = snapshot.Format.Culture;
        Property<DarkroomState, Seq<Key>> opened = Property.Of(static (DarkroomState room) => room.View.Open)
            .Mapped(static open => open.Map(DarkroomInterface.KeyOf), static keys => keys.Traverse(DarkroomInterface.IdOf).As());
        return new(new Property<DarkroomState, Seq<Effect>>(new Key.Named(nameof(EffectChain.Effects)), DarkroomWords.Write(LocalText.Culture, "Picture.Effects"),
            static room => Some(Visible(room.Stack))) {
            Write = Some(Written),
        }) {
            Arrangement = layout with {
                ExpandSelection = true,
                RowHeight = Sizing.Content with { Limits = new(new Metric.Controls(1.5f), None) },
            },
            Removable = false,
            Identity = Some<Func<Effect, Key>>(static effect => DarkroomInterface.KeyOf(effect.Id)),
            Selected = Some<Field<DarkroomState>>(new Field<DarkroomState, Seq<Key>>(opened)),
            Face = (room, effect) => {
                bool open = room.View.Open.Exists(id => id == effect.Id);
                Seq<GuideRole> missing = MissingGuides(room, effect);
                string power = DarkroomWords.Write(culture, effect.On ? "Picture.ToggleOff" : "Picture.ToggleOn", ("effect", effect.Kind.Name));
                string disclosure = DarkroomWords.Write(culture, open ? "Picture.Shut" : "Picture.Open");
                IO<Unit> ToggleSettings(Effect held)
                    => DarkroomState.Write(room.Document, view => view with {
                        Open = view.Open.Exists(id => id == held.Id) ? view.Open.Filter(id => id != held.Id) : view.Open.Add(held.Id),
                        Preview = view.Preview.Filter(preview => preview is not PicturePreview.Layer layer || layer.Id != held.Id),
                    });
                Option<Property<Effect>> strength = effect.Kind.Strength;
                Option<Operation<Effect>> test = strength.Filter(_ => missing.IsEmpty && room.Picture.Frame.IsSome).Map(main => Row.Run<Effect>(DarkroomWords.Write(culture, "Picture.Test"),
                    held => Test(room, held, main.Key)) with { Icon = DarkroomPanes.IconFor("Steps") });
                Option<Operation<Effect>> vary = effect.Kind.Main.Filter(main => PicturePart.Offers(effect, main.Key)).Map(main => Variation(room, main.Key));
                Fraction ink = effect.On ? Fraction.MaxValue : Fraction.Create(0.55f);
                View name = new View.Flex(PhysicalAxis.Horizontal,
                    new View.Layers { Style = new(StyleRole.Chevron) { States = open ? [StyleState.Chosen] : [] } },
                    new View.Text(effect.Kind.Name) { Role = TypeRole.Label }) {
                    Key = EffectNameKey(effect),
                    Align = UnitPoint.Leading,
                    Gap = Gap.Inner,
                    Style = new(None) { Opacity = ink },
                    Behavior = Behavior.None with { Part = new Part.Press(_ => ToggleSettings(effect)), Help = new View.Text(disclosure) },
                    Spoken = Accessible.Derived with { Role = AccessRole.Disclosure, Expanded = open, Label = effect.Kind.Name },
                };
                return new Item<Effect>(effect.Kind.Name) {
                    Section = Some(DarkroomWords.Stage(effect.Kind.Stage, culture)),
                    On = Some(Row.Of(static (Effect held) => held.On) with {
                        Control = new FieldForm<bool>.Drawn(bound => new Toggle(bound with { Name = power }) {
                            Form = ControlForm.Button,
                            Icon = DarkroomPanes.IconFor("Power"),
                            Style = new(None) { Opacity = ink },
                            Behavior = Behavior.None with { Help = new View.Text(power) },
                        }),
                    }),
                    Value = strength.Map(main => {
                        (Property<Effect> shown, bool varied) = DisplayedStrength(effect, main);
                        return shown.Open(new Readout(shown, effect.Kind.Name, name, open, varied, ink));
                    }),
                    Presentation = Some<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>>(parts => {
                        Seq<View> placement = MissingNote(missing, culture).Map<View>(static note => new View.Text(note) {
                            Role = TypeRole.Note, Style = new(StyleRole.Caption) { States = [StyleState.Refused] },
                        }).ToSeq() + Formation(effect, culture).Map<View>(summary => new View.Text(summary) {
                            Role = TypeRole.Note, MaxLines = 2,
                            Behavior = Behavior.None with { Help = new View.Text(DarkroomWords.Write(culture, "Picture.FormationHint")) },
                        }).ToSeq() + Some(effect).Filter(held => open && held.On && held.Kind.Mixes)
                            .Map(held => PicturePart.Title(room, held.Where, brief: true)).Filter(static place => place.Length > 0)
                            .Map<View>(static place => new View.Text(place) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq();
                        View settings = new View.Flex(PhysicalAxis.Vertical, parts.Value.IfNone(name).Stretched(PhysicalAxis.Horizontal).Cons(placement)) {
                            Gap = Gap.Inner,
                        }.Stretched(PhysicalAxis.Horizontal);
                        View caption = new View.Flex(PhysicalAxis.Horizontal, parts.Toggle.ToSeq().Add(settings)) {
                            Gap = Gap.Inner, Align = UnitPoint.Leading,
                        }.Stretched(PhysicalAxis.Horizontal);
                        return open
                            ? new View.Flex(PhysicalAxis.Vertical, caption.Cons(detail.Map(draw => draw(effect).Stretched(PhysicalAxis.Horizontal)).ToSeq())) {
                                Gap = Gap.Inset,
                                Style = new(s_open) { Rules = s_openStyle },
                            }.Stretched(PhysicalAxis.Horizontal)
                            : caption;
                    }),
                    Actions = [
                        .. test.ToSeq(), .. vary.ToSeq(),
                        Row.Change<Effect>(power, static held => held with { On = !held.On }),
                        Row.Run<Effect>(disclosure, held => ToggleSettings(held)),
                        .. Some(effect).Filter(static held => held.Kind is not EffectKind<ImageFormation>).Map<Command<Effect>>(_ =>
                            Row.Run<Effect>(DarkroomWords.Write(culture, "Views.Duplicate"), held => room.Apply(new EffectEdit.Insert(
                                held with { Id = Guid.CreateVersion7() }, Some(room.Stack.Effects.TakeWhile(film => film.Id != held.Id).Count + 1))))).ToSeq(),
                        Row.Change<Effect>(DarkroomWords.Write(culture, "Picture.Reset"), static held => held.Kind.First with { Id = held.Id, On = held.On }),
                        Row.Run<Effect>(DarkroomWords.Write(culture, "Picture.SaveEffect"), held =>
                            DarkroomPanel.Asked(room.Document, new Question<Looks.Look.Single>(DarkroomWords.Write(culture, "Picture.SaveEffect"),
                                new Looks.Look.Single(Guid.CreateVersion7(), held.Kind.Name, LookPlace.Document, held),
                                new Group<Looks.Look.Single>(Row.Of(static (Looks.Look.Single draft) => draft.Name),
                                    Row.Choose<Looks.Look.Single, LookPlace>(DarkroomWords.Write(culture, "Command.Place"), _ => room.Looks.SavePlaces,
                                        static (draft, place) => draft with { Place = place }) with {
                                        Face = (_, place) => new Item<LookPlace>(DarkroomWords.Place(place, culture)),
                                    })), draft => Updated(room, new LookEdit.Saved(draft with { Name = draft.Name.Trim() }), culture))),
                        Remove(room),
                    ],
                };
            },
        };
    }

    internal sealed record Exploded(DarkroomState Room, Form<DarkroomState> Panel) : View.Component {
        private static readonly StyleRole s_dot = new();

        private closed record Layer {
            internal sealed record Film(Effect Effect) : Layer;
            internal sealed record Channel(GuideRole Guide) : Layer;
            internal sealed record Render : Layer;

            internal Key Identity => this switch {
                Film { Effect.Id: var id } => DarkroomInterface.KeyOf(id),
                Channel channel => DarkroomInterface.KeyOf(channel.Guide.Channel.Id).Under(new Key.Named(nameof(Channel))),
                Render => DarkroomInterface.Picture,
            };
        }

        public override View Drawn(Context context) {
            Snapshot<DarkroomState> snapshot = Panel.State;
            CultureInfo culture = snapshot.Format.Culture;
            string name = Room.LookHeading(culture);
            EffectChain stack = Room.Stack;
            Seq<Effect> effects = Visible(stack).Strict();
            Seq<GuideRole> guides = Room.Picture.Frame.Map(frame => toSeq(GuideRole.Items)
                .Filter(role => frame.Channels.Exists(channel => channel == role.Channel))).IfNone([]);
            Key key = new Key.Named(nameof(Exploded));
            Seq<Layer> layers = [.. effects.Map<Layer>(static effect => new Layer.Film(effect)), new Layer.Render(),
                .. guides.Map<Layer>(static guide => new Layer.Channel(guide))];
            Bound<Seq<Layer>> rows = new(key, name, Some(layers), static _ => unitIO) { Format = snapshot.Format };
            PictureCache cache = PictureCache.Of(Room.Document);
            HashSet<Key> hidden = Room.View.Held<PictureTool.Layers>().Map(static tool => tool.Hidden).IfNone([]);
            Option<RenderChannel> channelHeld = Room.View.Held<PictureTool.Layers>().Bind(static tool => tool.Channel);
            Factor aspect = Room.Picture.Frame.Map(static frame => FrameAspect(frame.Extent)).IfNone(Factor.Unit);
            bool light = !context.Theme.Dark;
            Fin<EffectChain> baseline = EffectChain.Validated(stack.Effects.Filter(stack.IsBase));
            Option<PicturePreview> sourceProof = baseline.ToOption().Map<PicturePreview>(static grade => new PicturePreview.Chain(grade));
            View proofs = new CollectionView<Layer>(rows, Face, static layer => layer.Identity) {
                Key = key,
                Arrangement = new Arrangement.List { Height = Sizing.Fill },
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
                Hover = snapshot.Hovered,
                Ordered = false,
                Removable = false,
                Pictures = Panel.Pictures,
                Activated = Some<Func<Layer, IO<Unit>>>(layer => layer switch {
                    Layer.Film { Effect.Id: var id } => Edit(id),
                    Layer.Channel channel when !hidden.Contains(layer.Identity) => InspectChannel(channel.Guide.Channel),
                    Layer.Render when !hidden.Contains(layer.Identity) => InspectProof(sourceProof),
                    Layer.Channel or Layer.Render => unitIO,
                }),
            };
            View title = new View.Flex(PhysicalAxis.Vertical,
                new View.Text(name) { Role = TypeRole.Title },
                new View.Text(DarkroomWords.Write(culture, "Layers.Order", ("count", effects.Count))) { Role = TypeRole.Note }) {
                Gap = Gap.Inner,
            }.Stretched(PhysicalAxis.Horizontal);
            View done = Form.Button(Row.Change<DarkroomState>(DarkroomWords.Write(culture, "Pill.Done"), static room => room.Tooled(None)), snapshot);
            return new View.Flex(PhysicalAxis.Vertical,
                new View.Flex(PhysicalAxis.Horizontal, title, done) { Align = UnitPoint.Center, Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal),
                proofs) { Gap = Gap.Group }.Grown();

            Item<Layer> Face(Layer layer) {
                Key id = layer.Identity;
                bool visible = !hidden.Contains(id);
                bool near = snapshot.Hovered.Exists(hover => hover.Within(id));
                return layer switch {
                    Layer.Film { Effect: var effect } => EffectProof(effect),
                    Layer.Channel { Guide: var guide } => Plate(layer, GuideName(guide, culture), None, Room.Picture.Frame.Map<ItemPicture>(frame =>
                        new ItemPicture.Live((frame, Room.Picture.Revision, guide), size => RenderPicture.Channel(frame, guide.Channel, size))),
                        visible, enabled: true, near, channelHeld == Some((RenderChannel)guide.Channel), Some(InspectChannel(guide.Channel))) with {
                        Section = DarkroomWords.Write(culture, "Layers.CapturedChannels"),
                    },
                    Layer.Render => Plate(layer, DarkroomWords.Write(culture, "Files.Layer.Render"),
                        Room.Chosen.Filter(entry => entry.Id == Room.Picture.SourceId).Bind(_ => RenderTiming(Room, culture))
                            || Some(DarkroomWords.Write(culture, "Layers.Base")),
                        Room.Picture.Frame.Map<ItemPicture>(_ => new ItemPicture.Live((Room.Picture.SourceId, Room.Picture.Revision, sourceProof),
                            size => RenderPicture.Frame(cache, Room, baseline, None, size))), visible, enabled: true, near,
                        sourceProof.IsSome && Room.View.Preview == sourceProof, sourceProof.Map(_ => InspectProof(sourceProof))),
                };

                Item<Layer> EffectProof(Effect effect) {
                    Option<string> formation = Formation(effect, culture);
                    Option<string> missing = MissingNote(MissingGuides(Room, effect), culture);
                    Option<PicturePreview> proof = Some<PicturePreview>(new PicturePreview.Layer(effect.Id,
                        formation.IsSome ? LayerProof.Enabled : LayerProof.Difference));
                    bool chosen = Room.View.Preview == proof;
                    bool emphasized = chosen || effect.Kind.Scale == EffectScale.Fine;
                    Option<ItemPicture> image = Room.Picture.Frame.Filter(_ => missing.IsNone).Map<ItemPicture>(frame => formation.IsSome
                        ? new ItemPicture.Live((frame, Room.Picture.Revision, stack, effect.Id), size =>
                            RenderPicture.Frame(cache, Room, stack.Applied(new EffectEdit.Replace(effect with { On = true })), None, size))
                        : Film.Pictured(Room, effect, emphasized, light));
                    string note = (missing || formation || effect.Kind.Strength.Filter(_ => visible && effect.On && !chosen)
                            .Map(main => DisplayedStrength(effect, main).Value.Said(effect, snapshot.Format)))
                        .IfNone(() => visible ? DarkroomWords.FilmCaption(effect, Room.Picture.Reaches.Find(effect.Id), emphasized, culture)
                            : DarkroomWords.Write(culture, "Layers.ProofHidden"));
                    return Plate(layer, effect.Kind.Name, Some(note), image, visible, effect.On, near, chosen,
                        Conversions.Present(image.IsSome, InspectProof(proof)));
                }
            }

            IO<Unit> Edit(Guid effect) => DarkroomState.Write(Room.Document, view => view with {
                Open = view.Open.Filter(id => id != effect).Add(effect),
                Tool = None,
                Preview = None,
            });

            IO<Unit> InspectChannel(RenderChannel channel) => DarkroomState.Write(Room.Document, view => view.Held<PictureTool.Layers>().Map(tool => view with {
                Tool = Some<PictureTool>(tool with { Channel = tool.Channel == Some(channel) ? None : Some(channel) }),
                Preview = None,
            }).IfNone(view));

            IO<Unit> InspectProof(Option<PicturePreview> proof) => DarkroomState.Write(Room.Document, view => view.Held<PictureTool.Layers>().Map(tool => view with {
                Tool = Some<PictureTool>(tool with { Channel = None }),
                Preview = view.Preview == proof ? None : proof,
            }).IfNone(view));

            Item<Layer> Plate(Layer layer, string label, Option<string> note, Option<ItemPicture> picture, bool shown, bool enabled, bool near,
                bool selected, Option<IO<Unit>> inspection) {
                Key id = layer.Identity;
                string show = DarkroomWords.Write(culture, shown ? "Layers.Hide" : "Layers.Show", ("layer", label));
                string inspect = DarkroomWords.Write(culture, selected ? "Layers.LeaveInspection" : "Layers.Inspect", ("layer", label));
                Bound<bool> visibility = new(new Key.Named(nameof(PictureTool.Layers.Hidden)).Under(id), show, Some(shown),
                    edit => IO.lift(edit.Change(shown)).Bind(display => DarkroomState.Write(Room.Document, view =>
                        view.Held<PictureTool.Layers>().Map(tool => view with {
                            Tool = Some<PictureTool>(tool with {
                                Hidden = display ? tool.Hidden.Remove(id) : tool.Hidden.Add(id),
                                Channel = tool.Channel.Filter(channel => display || layer is not Layer.Channel hiddenChannel || hiddenChannel.Guide.Channel != channel),
                            }),
                            Preview = view.Preview.Filter(current => display || ((layer, current) switch {
                                (Layer.Render, PicturePreview.Chain) => false,
                                (Layer.Film { Effect.Id: var effect }, PicturePreview.Layer held) => effect != held.Id,
                                _ => true,
                            }))
                        }).IfNone(view)))) { Settable = picture.IsSome };
                return new(label) {
                    Picture = picture.Filter(_ => shown),
                    Presentation = Some<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>>(parts =>
                        new EffectPlate(Caption(label, note, enabled, visibility, Open(layer, label).ToSeq()),
                            parts.Picture, aspect, enabled, near, selected) {
                            Inspection = inspection.Filter(_ => shown).Map(run => (run, inspect)),
                        }),
                };
            }

            Option<View> Open(Layer layer, string label)
                => layer switch {
                    Layer.Film { Effect.Id: var id } => Some(Button(DarkroomWords.Write(culture, "Layers.Edit", ("layer", label)), "Grading", Edit(id))),
                    Layer.Channel or Layer.Render => None,
                };

            View Button(string label, string icon, IO<Unit> run)
                => Form.Button(Row.Run<DarkroomState>(label, _ => run) with { Name = None, Help = label, Icon = DarkroomPanes.IconFor(icon) }, snapshot);
        }

        private static View Caption(string label, Option<string> note, bool enabled, Bound<bool> visibility, Seq<View> tools) {
            ColorValue ink = new ColorValue.Ink(Ink.Strong);
            Sizing dot = new Sizing.Fixed(Gap.Inset);
            return new View.Flex(PhysicalAxis.Horizontal,
                new View.Layers {
                    BoxSizing = new BoxSizing(dot, dot),
                    Style = new(s_dot) {
                        Rules = new([(s_dot, ViewStyle.Unpainted with {
                        Shape = new Shape.Capsule(),
                        Strokes = enabled ? [] : Seq(new Stroke(ink)),
                        Fills = enabled ? Seq<Material>(new Material.Solid(ink)) : [],
                        Lengths = [(StyleLength.Stroke, new Metric.Stems(1f))],
                    })])
                    },
                },
                new View.Flex(PhysicalAxis.Vertical, [
                    new View.Text(label) { Role = TypeRole.Label, MaxLines = 2 },
                    .. note.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note, MaxLines = 3 }).ToSeq(),
                    new View.Flex(PhysicalAxis.Horizontal, Conversions.Present<View>(visibility.Settable, new Toggle(visibility) {
                        Key = visibility.Key, Form = ControlForm.Check,
                        Behavior = Behavior.None with { Help = new View.Text(visibility.Name) },
                    }).ToSeq() + tools) { Gap = Gap.Inner },
                ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal)) {
                Align = UnitPoint.Center,
                Gap = Gap.Inner,
            }.Stretched(PhysicalAxis.Horizontal);
        }
    }

    private static View.Fitted Comparison(DarkroomState room, Effect effect, CultureInfo culture) {
        Seq<View> choices = Seq((Mode: LayerProof.Enabled, Message: "Picture.With"), (Mode: LayerProof.Bypassed, Message: "Picture.Without"),
            (Mode: LayerProof.Difference, Message: "Picture.Difference"))
            .Filter(row => row.Mode is not LayerProof.Difference || effect is not Effect<ImageFormation>)
            .Map<View>(row => ProofControl(room, effect, row.Mode, DarkroomWords.Write(culture, row.Message))).Strict();
        return new View.Fitted(new View.Flex(PhysicalAxis.Horizontal, choices) { Gap = Gap.Inset },
            new View.Flex(PhysicalAxis.Vertical, choices) { Gap = Gap.Inner });
    }

    private static Toggle ProofControl(DarkroomState room, Effect effect, LayerProof mode, string label) {
        Option<PicturePreview> preview = Some<PicturePreview>(new PicturePreview.Layer(effect.Id, mode));
        Key key = new Key.Named(mode.ToString()).Under(DarkroomInterface.KeyOf(effect.Id));
        Bound<bool> current = new(key, label, Some(room.View.Preview == preview),
            edit => IO.lift(edit.Change(room.View.Preview == preview)).Bind(selected => DarkroomState.Write(room.Document, view => view with {
                Preview = selected ? preview : view.Preview == preview ? None : view.Preview,
                Tool = selected ? None : view.Tool,
                ViewportComparison = selected ? None : view.ViewportComparison,
            }))) { Settable = true };
        return new Toggle(current) {
            Key = current.Key, Form = ControlForm.Button,
            Content = [new View.Text(label)],
            Behavior = Behavior.None with { Help = new View.Text(label) },
        };
    }

    private static Option<string> Formation(Effect effect, CultureInfo culture)
        => effect is Effect<ImageFormation> formation ? Some(DarkroomWords.Write(culture, "Picture.FormationSummary",
            ("transform", formation.State.View switch {
                ToneMapping.AgXView { Look: var look } => Named("AgX", look.Map(static item => StateShape.Worded(item.Key))),
                ToneMapping.AgXFalseColor => DarkroomWords.Write(culture, "Picture.AgXFalseColor"),
                ToneMapping.FilmicView { Look: var look } => Named("Filmic", Some(StateShape.Worded(look.Key))),
                ToneMapping.FilmPrint { Stock: var stock } => Named(DarkroomWords.Write(culture, "Picture.FilmPrint"),
                    stock == FilmStock.Nostalgia ? Some(nameof(FilmStock.Nostalgia)) : stock == FilmStock.Silver ? Some(nameof(FilmStock.Silver)) : None),
                ToneMapping.AcesOutput => "ACES Output",
                ToneMapping.AcesFitted => "ACES Fitted",
                ToneMapping.PbrNeutral => "PBR Neutral",
                ToneMapping.TonyMcMapface or ToneMapping.Sigmoid or ToneMapping.HablePiecewise or ToneMapping.Logarithmic
                    or ToneMapping.Photoreceptor or ToneMapping.Reinhard or ToneMapping.ReinhardExtended or ToneMapping.Hable
                    => StateShape.Worded(formation.State.View.GetType().Name),
            }), ("device", formation.State.Shown(DisplayDevice.Srgb) switch {
                var device when device == DisplayDevice.Srgb => "sRGB",
                var device when device.Encoding.Transfer is Rasm.Imaging.Color.Transfer.Pq => "Rec. 2100 PQ",
                var device when device.Encoding.Transfer is Rasm.Imaging.Color.Transfer.Hlg => "Rec. 2100 HLG",
                var device => device.Encoding.Gamut.Configuration.Rgb.Name,
            }))) : None;

    private static string Named(string name, Option<string> variant) => variant.Map(value => string.Join(' ', name, value)).IfNone(name);

    private static IO<Unit> Test(DarkroomState room, Effect effect, Key setting)
        => DarkroomState.Write(room.Document, view => view with {
            Tool = Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Strengths(effect.Id, setting)))),
            Preview = None,
        });

    private static Operation<Effect> Remove(DarkroomState room)
        => Row.Run<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.Remove"), held => room.Apply(new EffectEdit.Remove(held.Id))
            >> DarkroomState.Write(room.Document, view => view with {
                Open = view.Open.Filter(id => id != held.Id),
                Preview = view.Preview.Filter(current => current is not PicturePreview.Layer layer || layer.Id != held.Id),
            })) with {
            Icon = DarkroomPanes.IconFor("Remove"),
            Emphasis = Emphasis.Destructive,
        };

    private static Field<Effect, (double First, double Second)> Endpoints(Property<Effect, (double First, double Second)> pair)
        => new(pair) {
            Arrangement = new Arrangement.List(),
            Control = new FieldForm<(double First, double Second)>.Drawn(static bound => Track(bound) with { Ends = true }),
        };

    private sealed record Readout(Property<Effect> Property, string Name, View Caption, bool Expanded, bool Ends, Fraction Ink) : IShapeReader<Field<Effect>> {
        public Field<Effect> Read<T>() where T : notnull
            => Property is Property<Effect, T> member
                ? new Field<Effect, T>(member) {
                    Control = new FieldForm<T>.Drawn(bound => !Expanded && bound.Domain is Domain<T>.Measured
                        ? Track(bound with { Name = Name }, label: Caption) with { Ends = Ends }
                        : new View.Flex(PhysicalAxis.Horizontal, Caption.Stretched(PhysicalAxis.Horizontal),
                            new Reading<T>(bound) { Style = new(None) { Opacity = Ink } }) { Gap = Gap.Row }),
                }
                : Fault.Of(PresentationReason.Derived, Property.Key).Throw<Field<Effect>>();
    }

    private sealed record Parameter(DarkroomState Room, Property<Effect> Property, Effect Effect, Field<Effect> Field, bool Proof) : IShapeReader<Field<Effect>> {
        public Field<Effect> Read<T>() where T : notnull
            => (Property, Field) is (Property<Effect, T> member, Field<Effect, T> row) && member.Domain(Effect) is Domain<T>.Measured
                ? row with {
                    Arrangement = new Arrangement.List(),
                    Control = new FieldForm<T>.Drawn(bound => Track(bound with { Name = row.Name.IfNone(bound.Name) }, proof: Proof)),
                    Actions = row.Actions + Some(member).Filter(property => Proof && property.Read(Effect).Bind(static value => Domain.Number(value)).IsSome)
                        .Map<Command<Effect>>(property => Row.Run<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.TestValues"),
                            held => Test(Room, held, property.Key)) with { Icon = DarkroomPanes.IconFor("Steps") }).ToSeq(),
                } : Field;
    }

    // --- [SETTINGS]

    private sealed record Settings(Option<DarkroomState> Room) : EffectReader<Seq<Group<Effect>>> {
        private static readonly Property<Effect, Option<float>> s_threshold = Effect.Setting(static (Bloom state) => state.Threshold);
        private static readonly Property<Effect, ShortSideLength> s_spread = Effect.Setting(static (Bloom state) => state.Size);

        private static readonly Seq<Group<Motion>> s_motion =
            Group.Derived<MotionCurve>().Map(static group => group.Under<Motion>(static held => Some(held.Curve), static (held, curve) => held with { Curve = curve }))
            + Group.Derived<EffectClock>().Map(static group => group.Under<Motion>(static held => Some(held.Clock), static (held, clock) => held with { Clock = clock }));

        public override Seq<Group<Effect>> Read<T>(Effect<T> effect) {
            Seq<(Key Setting, string Name)> settings = effect.Kind.Mixes ? Motion.Settings(effect.State) : [];
            Seq<Group<Effect>> comparisons = Room.ToSeq().Map(room => new Group<Effect>(
                Row.Show<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.ApplyEffectLook"), held => EffectLooks(room, held))) {
                Shown = held => !room.Looks.Fitting(held.Kind).IsEmpty,
            });
            Seq<Group<Effect>> derived = Group.Derived<T>().Map(group => Fields(group.Under<Effect>(
                    static held => held is Effect<T> own ? Some(own.State) : None,
                    static (held, state) => held is Effect<T> own ? own with { State = state } : Fault.Of(DarkroomReason.Missing, held.Id)))).Strict();
            bool bloom = Room.IsSome && effect is Effect<Bloom>;
            Seq<Key> bloomSettings = [s_threshold.Key, s_spread.Key, .. effect.Kind.Main.Map(static property => property.Key).ToSeq()];
            Seq<Row<Effect>> rows = derived.Bind(static group => group.Rows).Strict();
            Seq<Group<Effect>> groups = bloom
                ? [new Group<Effect>(bloomSettings.Choose(key => rows.Find(row => row.Key == Some(key)))
                    .Bind(row => row.Key == Some(s_threshold.Key) ? Seq<Row<Effect>>(AllLight(), row) : Seq(row)))]
                : derived;
            Seq<Row<Effect>> rest = bloom ? rows.Filter(row => !row.Key.Exists(key => bloomSettings.Exists(setting => setting == key))) : [];
            Seq<Group<Effect>> advanced = rest.IsEmpty ? [] : [new Group<Effect>(rest) { Name = DarkroomWords.Write(LocalText.Culture, "Picture.Advanced"), Folded = true }];
            return effect.Kind.Mixes ? [
                .. groups,
                new([
                    Room.Match<Row<Effect>>(
                        Some: _ => Mix(s_mix),
                        None: () => new Field<Effect, float>(s_mix)),
                    new Group<Effect>([
                        .. Room.Filter(static room => room.Picture.Frame.IsSome).ToSeq().Map(room => (Row<Effect>)Row.Run<Effect>(DarkroomWords.Write(LocalText.Culture,
                            "Picture.Placement", ("place", PicturePart.Title(room, effect.Where))),
                            held => DarkroomState.Write(room.Document, _ => PicturePart.Open(room, held)))),
                        Row.Show<Effect>(nameof(Effect.Blend), static _ => new View.Text(DarkroomWords.Write(LocalText.Culture, "Picture.Blend")) { Role = TypeRole.Label }),
                        Row.Of(static (Effect held) => held.Blend), .. Room.Map(Remove).ToSeq(),
                    ]) { Arrangement = new Arrangement.Sentence() },
                    Row.Of(static (Effect held) => held.Exposure) with { Shown = static held => held.Kind.Exposure.IsSome },
                ]),
                .. advanced,
                new([
                    Row.Choose<Effect, (string Name, Coverage Place)>(DarkroomWords.Write(LocalText.Culture, "Command.Where"),
                        static _ => Coverage.Named, static (held, named) => held with { Where = named.Place }) with {
                        Face = static (_, named) => new Item<(string Name, Coverage Place)>(StateShape.Worded(named.Name)),
                    },
                    CoverageLayers(Property.Of(static (Effect held) => held.Where)),
                ]) { Name = DarkroomWords.Write(LocalText.Culture, "Picture.Where"), Folded = true },
                new Group<Effect>(CoverageLayers(Property.Of(static (Effect held) => held.Modulation))) {
                    Name = DarkroomWords.Write(LocalText.Culture, "Picture.Modulation"),
                    Folded = true,
                    Shown = static held => !held.Modulation.Layers.IsEmpty,
                },
                new(Row.Each(static (Effect held) => held.Motions) with {
                    Ordered = false,
                    Identity = Some<Func<Motion, Key>>(static motion => motion.Setting),
                    Face = (_, motion) => new Item<Motion>(settings.Find(setting => setting.Setting == motion.Setting)
                        .Map(static setting => setting.Name).IfNone(motion.Setting.Identifier)) { Body = s_motion },
                }) { Name = DarkroomWords.Write(LocalText.Culture, "Picture.Motions"), Folded = true, Shown = static held => !held.Motions.IsEmpty },
                .. comparisons,
            ] : [.. groups, .. Room.Map(room => new Group<Effect>(Remove(room))).ToSeq(), .. advanced, .. comparisons];

            Group<Effect> Fields(Group<Effect> group)
                => group with {
                    Rows = group.Rows.Choose(Option<Row<Effect>> (row) => row switch {
                        Group<Effect> inner => Some<Row<Effect>>(Fields(inner)),
                        Field<Effect, float> { Member.Key: Key.Path { Segments.IsEmpty: true } } when Room.IsSome && effect is Effect<Bloom> => None,
                        Field<Effect, float> {
                            Member.Key: Key.Named { Name: nameof(Vignette.Outline.Roundness) }
                                or Key.Path { Segments: [.., Key.Named { Name: nameof(Vignette.Outline.Roundness) }] },
                        } when effect is Effect<Vignette> { State: Vignette.Outline { Elliptical: true } } => None,
                        Field<Effect, Option<string>> font when effect is Effect<GlyphCells> && font.Member.Key == new Key.Named(nameof(GlyphCells.Font))
                            => Some<Row<Effect>>(font with {
                                Member = font.Member with { Domain = static _ => new Domain<Option<string>>.Offered([None, .. GlyphFonts.Installed.Map(Some)]) },
                                Face = static (_, face) => new Item<Option<string>>(face.IfNone(() => DarkroomWords.Write(LocalText.Culture, "Picture.Font.System"))),
                            }),
                        Field<Effect, string> { Member.Key: Key.Path { Segments.IsEmpty: true } } when effect is Effect<GlyphCells> => None,
                        Field<Effect> field => Decorated(field with {
                            Folded = field.Folded.Map(Fields),
                            Actions = settings.Filter(setting => setting.Setting == field.Property.Key && !effect.Motions.Exists(motion => motion.Setting == setting.Setting))
                                .Map(static setting => (Command<Effect>)Row.Change<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.Animate"), held =>
                                    held with { Motions = held.Motions.Add(new Motion(setting.Setting, MotionCurve.Wander.Default)) })),
                        }),
                        Command<Effect> or Display<Effect> => row,
                    }),
                };

            Field<Effect> Decorated(Field<Effect> field)
                => Room.Map(room => {
                    Key setting = field.Property.Key;
                    bool hue = (effect is Effect<SelectiveColor> or Effect<HueIsolation> && setting == s_range) || (effect is Effect<HueCurveGrade> && setting == s_curves);
                    bool vary = PicturePart.Offers(effect, setting);
                    Property<Effect, (double First, double Second)> pair = PicturePart.Endpoints(field.Property);
                    bool Active(Effect held) => pair.Read(held).IsSome;
                    bool paired = vary && Active(effect);
                    Option<(int Count, Func<Effect, Option<ItemPicture>> Picture)> samples = paired ? None : Samples(room, effect, setting);
                    Field<Effect> control = field switch {
                        _ when paired => Endpoints(pair) with { Name = field.Name, Folded = field.Folded, Actions = field.Actions },
                        Field<Effect, Option<float>> when effect is Effect<Bloom> && setting == s_threshold.Key => new Field<Effect, float>(s_cutoff) {
                            Help = s_threshold.Help,
                            Shown = static held => s_cutoff.Read(held).IsSome,
                            Arrangement = new Arrangement.List(),
                            Control = new FieldForm<float>.Drawn(bound => Track(bound, proof: samples.IsSome)),
                        },
                        Field<Effect, ShortSideLength> when effect is Effect<Bloom> && setting == s_spread.Key => new Field<Effect, float>(s_radius) {
                            Arrangement = new Arrangement.List(),
                            Control = new FieldForm<float>.Drawn(bound => Track(bound, proof: samples.IsSome)),
                        },
                        _ => field.Property.Open(new Parameter(room, field.Property, effect, field, samples.IsSome)),
                    };
                    return control with {
                        Steps = samples,
                        Action = hue && room.Picture.Frame.IsSome
                            ? Some<(Command<Effect>, Func<Effect, bool>)>((Tool(room, DarkroomWords.Write(LocalText.Culture,
                                "Picture.PickHue"), new PictureTool.HuePick(effect.Id, setting)),
                                _ => room.View.Held<PictureTool.HuePick>().Exists(pick => pick.Effect == effect.Id)))
                            : vary ? Some<(Command<Effect>, Func<Effect, bool>)>((Variation(room, setting), Active)) : None,
                    };
                }).IfNone(field);
        }

        private static View.Opening EffectLooks(DarkroomState room, Effect target) {
            CultureInfo culture = LocalText.Culture;
            string label = DarkroomWords.Write(culture, "Picture.ApplyEffectLook");
            return new View.Opening(new View.Text(label) { Role = TypeRole.Label },
                new Lazy<View>(() => new Menu<Unit>(room.Looks.Fitting(target.Kind).Map(look => (Row<Unit>)Row.Run<Unit>(
                    DarkroomWords.Write(culture, "Command.LookChoice", ("name", look.DisplayName(culture)), ("place", DarkroomWords.Place(look.Place, culture))),
                    _ => LookLibrary.Apply(room.Document, look, target.Id, DarkroomWords.AppliedLook(look.DisplayName(culture), culture)))),
                    new Snapshot<Unit>(Seq(unit), static (_, _) => unitIO)))) {
                Key = new Key.Named(nameof(EffectLooks)).Under(DarkroomInterface.KeyOf(target.Id)),
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = label },
            };
        }

        private static readonly Key s_range = Property.Of(static (SelectiveColor state) => state.Range).Key;
        private static readonly Key s_curves = Property.Of(static (HueCurveGrade state) => state.Curves).Key;

        private static readonly Property<Effect, float> s_cutoff = new(s_threshold.Key, s_threshold.Name,
            static held => s_threshold.Read(held).Bind(identity)) {
            Write = Some<Func<Effect, float, Fin<Effect>>>(static (held, threshold) => s_threshold.Written(held, Some(threshold))),
            Domain = static _ => new Domain<float>.Measured(new Scale(s_stops) { Step = 0.01d, Usual = (-4d, 4d) }),
        };

        private static readonly Property<Effect, float> s_radius = s_spread.Mapped<float>(static size => size, static share =>
            ShortSideLength.TryCreate(share, out ShortSideLength? size, out Fault<ImagingReason>? fault) ? size : fault) with {
            Name = DarkroomWords.Write(LocalText.Culture, "Picture.Spread"),
            Domain = static _ => new Domain<float>.Measured(Scale.Percent with { High = double.PositiveInfinity, Usual = (0d, 1d) }),
        };

        private static Field<Effect, bool> AllLight()
            => new(s_threshold.Mapped(static held => held.IsNone, static all => all ? Option<float>.None : Some(0f)) with {
                Key = new Key.Named(nameof(AllLight)),
                Name = DarkroomWords.Write(LocalText.Culture, "Picture.AllLight"),
            }) { Control = ControlForm.Check };

        private static Field<Effect, float> Mix(Property<Effect, float> mix)
            => new(mix) {
                Arrangement = new Arrangement.List(),
                Control = new FieldForm<float>.Drawn(static bound => Track(bound)),
            };

        private static Operation<Effect> Tool(DarkroomState room, string name, PictureTool tool)
            => Row.Run<Effect>(name, _ => DarkroomState.Write(room.Document, view => view with { Tool = Some(tool), Preview = None }));

        private Items<Effect, CoverageLayer> CoverageLayers(Property<Effect, Coverage> coverage) {
            Property<Effect, Seq<CoverageLayer>> layers = Property.Of(static (Coverage held) => held.Layers).Under(coverage.Read, coverage.Written);
            return new(layers with { Key = layers.Key.Under(coverage.Key) }) {
                Added = Some<Command<Effect>>(Row.Change<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.AddLayer"), held =>
                    coverage.Read(held).ToFin(Fault.Of(DarkroomReason.Missing, coverage.Key))
                        .Bind(current => coverage.Written(held, new Coverage(current.Layers.Add(CoverageSource.Ramp.Default)))))),
                Face = (_, layer) => new Item<CoverageLayer>(StateShape.Worded(layer.Source.GetType().Name)) {
                    Body = Group.Derived<CoverageLayer>().Map(Owners),
                },
            };
        }

        private Group<CoverageLayer> Owners(Group<CoverageLayer> group)
            => group with {
                Rows = group.Rows.Map(Row<CoverageLayer> (row) => row switch {
                    Items<CoverageLayer, Guid> owners => owners with {
                        Ordered = false,
                        Face = (_, id) => new Item<Guid>(Room.Map(room => room.OwnerName(id)).IfNone(id.ToString("D"))),
                    },
                    Group<CoverageLayer> nested => Owners(nested),
                    Field<CoverageLayer> or Display<CoverageLayer> or Command<CoverageLayer> => row,
                }),
            };
    }

    public static Fin<Effect> AppliedHue(Effect effect, Vector3 linearLight)
        => Fault.Unless(HueRange.HasHue(linearLight), ImagingReason.Range, linearLight).Bind(_ => effect switch {
            Effect<SelectiveColor> held => held.State.Range.Around(linearLight).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueIsolation> held => held.State.Range.Around(linearLight).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueCurveGrade> held => HueRange.Create(Vector3.Zero, new Vector3(1f / 6f), Vector3.Zero).Around(linearLight)
                .Bind(around => toSeq(HueCurveKind.Items).Filter(static kind => kind.Periodic).FoldM(held.State, (state, curve) => state.Pinned(curve, around)).As())
                .Map(state => (Effect)(held with { State = state })),
            _ => Fault.Of(DarkroomReason.Missing, effect.Kind.Id),
        });

    // --- [GALLERY]

    public static Fin<(EffectEdit.Insert Edit, EffectChain Stack)> Tried(EffectChain stack, EffectKind kind) => Trial(stack, kind.First);

    private static Fin<(EffectEdit.Insert Edit, EffectChain Stack)> Trial(EffectChain stack, Effect effect) {
        EffectEdit.Insert insert = Insertion(stack, effect);
        return stack.Applied(insert).Map(next => (insert, next));
    }

    internal static Seq<EffectKind> Available(EffectChain stack)
        => stack.Effects.Exists(static effect => effect is Effect<ImageFormation>)
            ? EffectCatalog.Standard.Kinds.Filter(static kind => kind is not EffectKind<ImageFormation>)
            : EffectCatalog.Standard.Kinds;

    private static EffectEdit.Insert Insertion(EffectChain stack, Effect effect) {
        HashSet<Guid> used = toHashSet(stack.Effects.Map(static effect => effect.Id) + stack.Unread.Map(static effect => effect.Id));
        Guid id = Enumerable.InfiniteSequence(0, 1)
            .Select(at => Rasm.Storage.ContentKeys.Of(nameof(EffectEdit.Insert), hash => hash.Id(effect.Kind.Id).Integer(at)).Id)
            .First(candidate => candidate != Guid.Empty && !used.Contains(candidate));
        return new(effect with { Id = id });
    }

    public static Fin<EffectChain> Inserted(EffectChain stack, EffectKind kind) => stack.Applied(Insertion(stack, kind.First));

    private static (Seq<Looks.Look.Stack> Looks, Seq<Looks.Look.Single> Presets, Seq<(EffectFamily Family, Seq<EffectKind> Members)> Families)
        Searched(DarkroomState room, string text, CultureInfo culture) {
        Search search = Search.Of(text.Trim());
        bool Matches(string term) => search.Terms.IsEmpty || search.Matches(term, culture);
        bool KindMatches(EffectKind kind) => Matches(kind.Name) || Matches(kind.Family.Caption) || kind.Synonyms.Exists(Matches);
        Seq<EffectKind> available = Available(room.Stack).Strict();
        Seq<EffectKind> kinds = available.Filter(KindMatches).Strict();
        Seq<(EffectFamily Family, Seq<EffectKind> Members)> families = toSeq(EffectFamily.Items)
            .Map(family => (Family: family, Members: kinds.Filter(kind => kind.Family == family).Strict()))
            .Filter(static family => !family.Members.IsEmpty).Strict();
        Seq<Looks.Look.Stack> looks = room.Looks.Stacks.Filter(look => Matches(look.DisplayName(culture)) || look.Description(culture).Exists(Matches)).Strict();
        HashSet<EffectKind> offered = toHashSet(available);
        Seq<Looks.Look.Single> presets = toSeq(room.Looks.Looks.OfType<Looks.Look.Single>())
            .Filter(look => offered.Contains(look.Effect.Kind) && (search.Terms.IsEmpty ? look.Place.Writable : Matches(look.Name) || KindMatches(look.Effect.Kind)))
            .Strict();
        return (looks, presets, families);
    }

    internal static IO<Unit> Submit(DarkroomState room, Bound<string> query, string text, CultureInfo culture)
        => Some(text).Filter(static phrase => !string.IsNullOrWhiteSpace(phrase)).Bind(phrase => {
            (Seq<Looks.Look.Stack> looks, Seq<Looks.Look.Single> presets, Seq<(EffectFamily Family, Seq<EffectKind> Members)> families) = Searched(room, phrase, culture);
            return looks.Head.Map(look => ApplyLook(room, look, culture))
                || families.Head.Bind(static family => family.Members.Head).Map(kind => Add(room, kind.First))
                || presets.Head.Map(look => ApplyPreset(room, look));
        }).Map(run => run >> CloseSearch(room, query)).IfNone(unitIO);

    private static IO<Unit> ApplyPreset(DarkroomState room, Looks.Look.Single look)
        => LookLibrary.Ready(room.Document, look) >> Add(room, look.Effect);

    private static IO<Unit> ApplyLook(DarkroomState room, Looks.Look.Stack look, CultureInfo culture)
        => LookLibrary.Apply(room.Document, look, DarkroomWords.AppliedLook(look.DisplayName(culture), culture))
            >> DarkroomState.Write(room.Document, static view => view with { ModelReference = None });

    private static IO<Unit> Updated(DarkroomState room, LookEdit edit, CultureInfo culture)
        => LookLibrary.Edit(room.Document, edit, DarkroomWords.Undo(edit, room.Looks, culture));

    private static IO<Unit> Add(DarkroomState room, Effect effect) {
        EffectEdit.Insert insert = Insertion(room.Stack, effect);
        return room.Apply(insert) >> DarkroomState.Write(room.Document, view => view with { Open = view.Open.Add(insert.Effect.Id) });
    }

    private static IO<Unit> CloseSearch(DarkroomState room, Bound<string> query)
        => query.Write(EditPhase.Cancel, "") >> DarkroomState.Write(room.Document, static view => view with { Preview = None });

    private static Seq<Row<DarkroomState>> Gallery(DarkroomState room, Bound<string> query, string text, CultureInfo culture) {
        (Seq<Looks.Look.Stack> looks, Seq<Looks.Look.Single> presets, Seq<(EffectFamily Family, Seq<EffectKind> Members)> families) = Searched(room, text, culture);
        HashMap<EffectKind, int> present = toHashMap(room.Stack.Effects.CountBy(static effect => effect.Kind).Select(static row => (row.Key, row.Value)));
        string renderLooks = DarkroomWords.Write(culture, "Strip.RenderLooks");
        return families.IsEmpty && looks.IsEmpty && presets.IsEmpty
            ? [Row.Show<DarkroomState>(nameof(Search), _ => new View.Text(DarkroomWords.Write(culture, "Refusal.Search.Empty", ("query", text)))) with {
                Terms = [text],
            }]
            : [
                .. Cards(new Key.Named(nameof(Looks.Look.Stack)), renderLooks, looks, static look => look.Id,
                    static (state, look) => state.Picture.Frame.Bind(frame => LookLibrary.ForFrame(look, state.Stack, frame).ToOption())
                        .Map<PicturePreview>(static stack => new PicturePreview.Chain(stack)),
                    (state, look) => ApplyLook(state, look, culture),
                    (state, look) => new Item<Looks.Look.Stack>(look.DisplayName(culture)) {
                        Note = MissingNote(MissingGuides(state, look.Needs.Guides), culture) || look.Description(culture),
                        Picture = state.Picture.Frame.Map<ItemPicture>(frame => {
                            Fin<EffectChain> grade = LookLibrary.ForFrame(look, state.Stack, frame);
                            return new ItemPicture.Live((frame, state.Picture.Revision, grade), size =>
                                from bounds in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                                let extent = frame.Extent.Fitted(bounds)
                                from image in RenderPicture.Frame(PictureCache.Of(state.Document), state, grade, None,
                                    new SKSizeI(extent.Width, extent.Height))
                                select image);
                        }),
                    }),
                .. families.Bind(group => Cards<EffectKind>(new Key.Named(group.Family.Caption), group.Family.Caption, group.Members,
                    static kind => kind.Id, static (state, kind) => TrialPreview(state, kind.First),
                    (state, kind) => Add(state, kind.First),
                    (state, kind) => Face(state, kind, kind.Name, kind.First, present.Find(kind)
                        .Map(count => DarkroomWords.Write(culture, "Picture.ExistingEffects", ("count", count)))),
                    [Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Picture.FamilyLay", ("family", group.Family.Caption)), state =>
                        DarkroomState.Write(state.Document, view => (state with { View = view })
                            .Tooled(Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Family(group.Family))))).View) >> CloseSearch(state, query)) with {
                        Icon = DarkroomPanes.IconFor("Strip"),
                    }])),
                .. Cards(new Key.Named(nameof(Looks.Look.Single)), DarkroomWords.Write(culture, "Picture.EffectPresets"), presets, static look => look.Id,
                    static (state, look) => TrialPreview(state, look.Effect),
                    ApplyPreset,
                    (state, look) => Face(state, look, look.Name, look.Effect, Some(look.Effect.Kind.Name).Filter(name => !string.Equals(name, look.Name, StringComparison.Ordinal)))),
            ];

        Seq<Row<DarkroomState>> Cards<T>(Key key, string name, Seq<T> rows, Func<T, Guid> identity, Func<DarkroomState, T, Option<PicturePreview>> preview,
            Func<DarkroomState, T, IO<Unit>> apply, Func<DarkroomState, T, Item<T>> face, Seq<Command<DarkroomState>> actions = default) where T : notnull
            => rows.IsEmpty ? [] : [new Group<DarkroomState>(new Items<DarkroomState, T>(new(key, name, _ => Some(rows))) {
                Arrangement = DarkroomInterface.Gallery,
                Ordered = false, Removable = false,
                Identity = Some<Func<T, Key>>(item => DarkroomInterface.KeyOf(identity(item))),
                Hovered = Some<Func<DarkroomState, Option<T>, IO<Unit>>>((state, item) =>
                    DarkroomState.Write(state.Document, view => view with { Preview = item.Bind(held => preview(state, held)) })),
                Activated = Some<Func<DarkroomState, T, IO<Unit>>>((state, item) => apply(state, item) >> CloseSearch(state, query)),
                Face = face,
            }) { Name = name, Arrangement = DarkroomInterface.Gallery, Actions = actions }];

        Item<T> Face<T>(DarkroomState state, T item, string name, Effect effect, Option<string> summary) where T : notnull {
            Option<string> missing = MissingNote(MissingGuides(state, effect), culture);
            return new Item<T>(name) {
                Terms = [effect.Kind.Name, effect.Kind.Family.Caption, .. effect.Kind.Synonyms],
                Note = missing || summary,
                Picture = state.Picture.Frame.Filter(_ => missing.IsNone).Map<ItemPicture>(frame =>
                    new ItemPicture.Live((frame, state.Picture.Revision, state.Stack, item, state.View.Spot), size =>
                        RenderPicture.GalleryTile(PictureCache.Of(state.Document), state, Trial(state.Stack, effect), size))),
            };
        }

        static Option<PicturePreview> TrialPreview(DarkroomState state, Effect effect)
            => Some(effect).Filter(held => state.Picture.Frame.IsSome && MissingGuides(state, held).IsEmpty)
                .Bind(held => Trial(state.Stack, held).ToOption()).Map<PicturePreview>(static trial => new PicturePreview.Chain(trial.Stack));
    }

    // --- [RHINO]

    public static Func<RhinoDoc, StateSource<EffectChain>, HostView.Section> Section { get; } = static (_, source) => new HostView.Section {
        Identity = typeof(DarkroomEffect),
        Presentation = new CommandPresentation(nameof(Darkroom)),
        Children = [Seq(new Group<EffectChain>(
            new Items<EffectChain, Effect>(Property.Of(static (EffectChain stack) => stack.Effects) with {
                Write = Some<Func<EffectChain, Seq<Effect>, Fin<EffectChain>>>(static (stack, effects) => Edited(stack, stack.Effects, effects)),
            }) {
                Added = Some<Command<EffectChain>>(Row.Choose<EffectChain, EffectKind>(DarkroomWords.Write(LocalText.Culture, "Picture.AddEffect"), Available, Inserted) with {
                    Face = static (_, kind) => new Item<EffectKind>(kind.Name) { Section = Some(kind.Family.Caption) },
                }),
                Face = static (_, effect) => new Item<Effect>(effect.Kind.Name) {
                    Section = Some(DarkroomWords.Stage(effect.Kind.Stage, LocalText.Culture)),
                    On = Some(Row.Of(static (Effect held) => held.On)),
                    Body = effect.Read(new Settings(None)),
                },
            })).In(DarkroomPlugIn.Clock, _ => source)],
    };
}
