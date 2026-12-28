using System.Globalization;
using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Darkroom.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record EffectCard(View Caption, Option<View> Picture, Factor Aspect, bool Enabled, bool Hovered, bool Selected = false) : View.Component {
    private static readonly SKMatrix s_tilt = new(0.745f, -0.4f, 0f, 0.152f, 0.335f, 0f, 0.018f, -0.052f, 1f);
    private static readonly StyleRole s_edge = new(StyleRole.Card);
    private static readonly StyleSheet s_card = new([(s_edge, ViewStyle.Unpainted with {
        Strokes = Seq(new Stroke(PanelInterface.Inked(Fraction.Create(0.36f)))),
        Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 1f })],
        States = [
            (StyleState.Hovered, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(new ColorValue.Ink(Ink.Strong))) }),
            (StyleState.Chosen, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(new ColorValue.Hue(HueRole.Mark))),
                Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 2f })] }),
        ],
    })]);

    internal Option<(IO<Unit> Run, string Name)> Inspection { get; init; }

    public override View Build(BuildContext context) {
        View caption = Caption.Stretched(PhysicalAxis.Horizontal);
        return Picture.Map(picture => {
            float most = context.Theme.Points(new StyleLength { Controls = 7f });
            float beside = context.Width * 0.47f - context.Theme.Points(Gap.Inset);
            return (beside >= context.Theme.Points(new StyleLength { Controls = 2.75f })
                ? new Flex(PhysicalAxis.Horizontal, caption, Tilted(picture, float.Min(beside, most))) { Gap = Gap.Inset, Align = UnitPoint.Center }
                : new Flex(PhysicalAxis.Vertical, caption, Tilted(picture, float.Min(context.Width, most))) { Gap = Gap.Inner }).Stretched(PhysicalAxis.Horizontal);
        }).IfNone(caption);

        View Tilted(View picture, float width) {
            View card = new Layers(picture.Grown() with { Style = picture.Style with { Opacity = Enabled || Selected ? Fraction.MaxValue : Fraction.Half } }) {
                Style = new(s_edge) { Rules = s_card, States = Selected ? [StyleState.Chosen] : Hovered ? [StyleState.Hovered] : [] },
                Behavior = Behavior.None with {
                    Interaction = Inspection.Map<Interaction>(static held => new Interaction.Press(_ => held.Run)),
                    Help = Inspection.Map<View>(static held => new Text(held.Name)),
                },
                Accessibility = Inspection.Map(static held => new AccessibilityProperties { Role = AccessibilityRole.Button, Label = held.Name })
                    .IfNone(AccessibilityProperties.Empty),
            };
            return ProjectedCard.Fit(Aspect, s_tilt, new SKSize(float.Max(0f, width - 2f), width))
                .Map<View>(sheet => sheet.Drawn(card, inset: new SKSize(1f, 3f))).IfNone(static () => new Layers());
        }
    }
}

internal sealed record EffectDifference(Workspace Room, Effect Effect, bool Emphasized) : View.Component {
    public override View Build(BuildContext context) => new LivePicture(Picture(Room, Effect, Emphasized, light: !context.Theme.Dark)) {
        Rules = ImageRules.Default with { Fit = ImageFit.Contain },
    }.Grown();

    internal static ItemPicture.Live Picture(Workspace workspace, Effect effect, bool emphasized, bool light)
        => new((workspace.Picture.SourceId, workspace.Picture.Revision, workspace.Stack, effect.Id, emphasized, light),
            size => RenderPicture.Film(workspace, effect with { On = true }, Wording.FilmGain(emphasized), light, size));
}

internal sealed record EffectLayers(Workspace Room, Form<Workspace> Panel) : View.Component {
    private closed record Layer(Key Identity) {
        internal sealed record Graded(Effect Effect) : Layer(PanelInterface.KeyOf(Effect.Id));
        internal sealed record Captured(RenderGuide Guide) : Layer(PanelInterface.KeyOf(Guide.Channel.Id).Under(new Key.Named(nameof(Captured))));
        internal sealed record Render() : Layer(PanelInterface.Picture);
    }

    private static readonly StyleRole s_dot = new();

    public override View Build(BuildContext context) {
        Snapshot<Workspace> snapshot = Panel.State;
        CultureInfo culture = snapshot.Format.Culture;
        string name = Room.LookHeading(culture);
        EffectChain stack = Room.Stack;
        Seq<Effect> effects = EffectRows.Visible(Room).Strict();
        PictureTool.Layers tool = Room.View.Held<PictureTool.Layers>().IfNone(static () => new PictureTool.Layers());
        Factor aspect = Room.Picture.Frame.Map(static frame => RenderPicture.Aspect(frame.Extent)).IfNone(Factor.Unit);
        bool light = !context.Theme.Dark;
        Fin<EffectChain> baseline = EffectChain.Validated(stack.Effects.Filter(effect => !effects.Exists(listed => listed.Id == effect.Id)));
        Option<PicturePreview> source = baseline.ToOption().Map<PicturePreview>(static grade => new PicturePreview.Chain(grade));
        Key key = new Key.Named(nameof(EffectLayers));
        Seq<Layer> layers = [
            .. effects.Map<Layer>(static effect => new Layer.Graded(effect)), new Layer.Render(),
            .. Room.Picture.Frame.ToSeq().Bind(static frame => toSeq(RenderGuide.Items).Filter(guide => frame.Channels.Exists(channel => channel == guide.Channel)))
                .Map<Layer>(static guide => new Layer.Captured(guide)),
        ];
        View cards = new CollectionView<Layer>(Bound.ReadOnly(key, name, layers) with { Format = snapshot.Format }, Face, static layer => layer.Identity) {
            Key = key,
            Arrangement = new Arrangement.List { Height = Sizing.Fill },
            Width = Sizing.Fill, Height = Sizing.Fill,
            Hover = snapshot.Hovered,
            Ordered = false,
            Removable = false,
            Activated = Some<Func<Layer, IO<Unit>>>(layer => layer switch {
                Layer.Graded { Effect.Id: var id } => Edit(id),
                Layer.Captured or Layer.Render when tool.Hidden.Contains(layer.Identity) => unitIO,
                Layer.Captured { Guide.Channel: var channel } => Inspect(channel: Some<RenderChannel>(channel)),
                Layer.Render => Inspect(proof: source),
            }),
        };
        return new Flex(PhysicalAxis.Vertical,
            new Flex(PhysicalAxis.Horizontal,
                new Flex(PhysicalAxis.Vertical,
                    new Text(name) { Role = TypeRole.Title },
                    new Text(Wording.Write(culture, "Layers.Order", ("count", effects.Count))) { Role = TypeRole.Note }) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal),
                Overlays.Done(culture).Button(snapshot)) {
                Align = UnitPoint.Center, Gap = Gap.Inner,
            }.Stretched(PhysicalAxis.Horizontal),
            cards) { Gap = Gap.Group }.Grown();

        // --- [FACES]

        Item<Layer> Face(Layer layer)
            => layer switch {
                Layer.Graded { Effect: var effect } => Graded(layer, effect),
                Layer.Captured { Guide: var guide } => Card(layer, EffectRows.GuideName(guide.Plane, culture), None,
                    Room.Picture.Frame.Map<ItemPicture>(frame => new ItemPicture.Live((frame, Room.Picture.Revision, guide), size => RenderPicture.Channel(frame, guide.Channel, size))),
                    tool.Channel == Some<RenderChannel>(guide.Channel), Some(Inspect(channel: Some<RenderChannel>(guide.Channel)))) with {
                    Section = Wording.Write(culture, "Layers.CapturedChannels"),
                },
                Layer.Render => Card(layer, Wording.Write(culture, "Files.Layer.Render"),
                    Room.Chosen.Filter(entry => entry.Id == Room.Picture.SourceId).Bind(_ => RenderRows.RenderTiming(Room, culture)) || Some(Wording.Write(culture, "Layers.Base")),
                    Room.Picture.Frame.Map<ItemPicture>(_ => RenderPicture.Thumbnail(Room, baseline)), source.IsSome && Room.View.Preview == source, source.Map(_ => Inspect(proof: source))),
            };

        Item<Layer> Graded(Layer layer, Effect effect) {
            bool shown = !tool.Hidden.Contains(layer.Identity);
            Option<string> formation = Formation(effect, culture);
            Option<string> missing = EffectRows.MissingNote(EffectRows.MissingGuides(Room, effect), culture);
            Option<PicturePreview> proof = Some<PicturePreview>(new PicturePreview.Layer(effect.Id, formation.IsSome ? LayerProof.Enabled : LayerProof.Difference));
            bool chosen = Room.View.Preview == proof;
            bool emphasized = chosen || effect.Kind.Fine;
            Option<ItemPicture> picture = Room.Picture.Frame.Filter(_ => missing.IsNone).Map<ItemPicture>(_ => formation.IsSome
                ? RenderPicture.Thumbnail(Room, stack.Through(effect.Id).Bind(prefix => prefix.Applied(new EffectEdit.Replace(effect with { On = true }))))
                : EffectDifference.Picture(Room, effect, emphasized, light));
            string note = (missing || SolvedMatter.Note(effect, snapshot.Format).Filter(_ => effect.On).Map(static said => said.Text) || formation
                    || effect.Kind.Strength.Filter(_ => shown && effect.On && !chosen).Map(main => EffectRows.DisplayedStrength(effect, main).Value.Said(effect, snapshot.Format)))
                .IfNone(() => shown ? Wording.FilmCaption(effect, Room.Picture.Reaches.Find(effect.Id), emphasized, culture) : Wording.Write(culture, "Layers.ProofHidden"));
            return Card(layer, effect.Kind.Name, Some(note), picture, chosen, Conversions.Present(picture.IsSome, Inspect(proof: proof)), effect.On);
        }

        Item<Layer> Card(Layer layer, string label, Option<string> note, Option<ItemPicture> picture, bool selected, Option<IO<Unit>> inspection, bool enabled = true) {
            Key id = layer.Identity;
            bool shown = !tool.Hidden.Contains(id);
            string toggled = Wording.Write(culture, shown ? "Layers.Hide" : "Layers.Show", ("layer", label));
            string inspected = Wording.Write(culture, selected ? "Layers.LeaveInspection" : "Layers.Inspect", ("layer", label));
            ColorValue ink = new ColorValue.Ink(Ink.Strong);
            Sizing dot = new Sizing.Fixed(Gap.Inset);
            Bound<bool> visibility = new(new Key.Named(nameof(PictureTool.Layers.Hidden)).Under(id), toggled, Some(shown),
                edit => IO.lift(edit.Change(shown)).Bind(display => Changed((view, held) => view with {
                    Tool = Some<PictureTool>(held with {
                        Hidden = display ? held.Hidden.Remove(id) : held.Hidden.Add(id),
                        Channel = held.Channel.Filter(channel => display || layer is not Layer.Captured captured || captured.Guide.Channel != channel),
                    }),
                    Preview = view.Preview.Filter(current => display || ((layer, current) switch {
                        (Layer.Render, PicturePreview.Chain) => false,
                        (Layer.Graded { Effect.Id: var effect }, PicturePreview.Layer proof) => effect != proof.Id,
                        _ => true,
                    })),
                }))) { Settable = picture.IsSome };
            Seq<View> tools = Conversions.Present<View>(visibility.Settable, new Toggle(visibility) {
                Key = visibility.Key, Kind = ControlKind.Check, Behavior = Behavior.None with { Help = new Text(toggled) },
            }).ToSeq() + (layer is Layer.Graded { Effect.Id: var edited } ? Seq(Row.Run<Workspace>(Wording.Write(culture, "Layers.Edit", ("layer", label)), _ => Edit(edited))
                .Styled(icon: Overlays.IconFor("Grading")).Button(snapshot, LabelPresentation.IconOnly)) : []);
            View caption = new Flex(PhysicalAxis.Horizontal,
                new Layers {
                    Width = dot, Height = dot,
                    Style = ElementStyle.Styled(s_dot, ViewStyle.Unpainted with {
                        Shape = new Shape.Capsule(),
                        Strokes = enabled ? [] : Seq(new Stroke(ink)),
                        Fills = enabled ? Seq<Paint>(ink) : [],
                        Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 1f })],
                    }),
                },
                new Flex(PhysicalAxis.Vertical, [
                    new Text(label) { Role = TypeRole.Label, MaxLines = 2 },
                    .. note.Map<View>(static text => new Text(text) { Role = TypeRole.Note, MaxLines = 3 }).ToSeq(),
                    new Flex(PhysicalAxis.Horizontal, tools) { Gap = Gap.Inner },
                ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal)) {
                Align = UnitPoint.Center,
                Gap = Gap.Inner,
            }.Stretched(PhysicalAxis.Horizontal);
            bool hovered = snapshot.Hovered.Exists(hover => hover.Within(id));
            return new Item<Layer>(label).Styled(picture: picture.Filter(_ => shown),
                presentation: Some<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>>(parts =>
                    new EffectCard(caption, parts.Picture, aspect, enabled, hovered, selected) { Inspection = inspection.Filter(_ => shown).Map(run => (run, inspected)) }));
        }

        // --- [ACTS]

        IO<Unit> Edit(Guid effect) => Workspace.Write(Room.Document, view => view with { Open = view.Open.Filter(id => id != effect).Add(effect), Tool = None, Preview = None });

        IO<Unit> Inspect(Option<RenderChannel> channel = default, Option<PicturePreview> proof = default) => Changed((view, held) => view with {
            Tool = Some<PictureTool>(held with { Channel = held.Channel == channel ? None : channel }),
            Preview = view.Preview == proof ? None : proof,
        });

        IO<Unit> Changed(Func<WorkspaceView, PictureTool.Layers, WorkspaceView> change)
            => Workspace.Write(Room.Document, view => view.Held<PictureTool.Layers>().Map(held => change(view, held)).IfNone(view));
    }

    internal static Fitted Comparison(Workspace workspace, Effect effect, CultureInfo culture) {
        Seq<View> choices = Seq((Mode: LayerProof.Enabled, Message: "Picture.With"), (Mode: LayerProof.Bypassed, Message: "Picture.Without"),
            (Mode: LayerProof.Difference, Message: "Picture.Difference"))
            .Filter(row => row.Mode is not LayerProof.Difference || effect is not Effect<ImageFormation>)
            .Map<View>(row => {
                Option<PicturePreview> proof = Some<PicturePreview>(new PicturePreview.Layer(effect.Id, row.Mode));
                bool chosen = workspace.View.Preview == proof;
                View label = new Text(Wording.Write(culture, row.Message));
                Bound<bool> held = new(new Key.Named(row.Mode.ToString()).Under(PanelInterface.KeyOf(effect.Id)), Wording.Write(culture, row.Message), Some(chosen),
                    edit => IO.lift(edit.Change(chosen)).Bind(selected => Workspace.Write(workspace.Document, view => view with {
                        Preview = selected ? proof : view.Preview == proof ? None : view.Preview,
                        Tool = selected ? None : view.Tool,
                    }))) { Settable = true };
                return new Toggle(held) { Key = held.Key, Kind = ControlKind.Button, Content = [label], Behavior = Behavior.None with { Help = Some(label) } };
            }).Strict();
        return new Fitted(new Flex(PhysicalAxis.Horizontal, choices) { Gap = Gap.Inset }, new Flex(PhysicalAxis.Vertical, choices) { Gap = Gap.Inner });
    }

    internal static Option<string> Formation(Effect effect, CultureInfo culture)
        => effect is Effect<ImageFormation> { State: var state } ? Some(Wording.Write(culture, "Picture.FormationSummary",
            ("transform", ImageFormation.Looks.Find(look => look.State.View == state.View).Map(static look => look.Name).IfNone(() => Item.Of(state.View).Name)),
            ("device", Item.Of(state.Shown(DisplayDevice.Srgb)).Name))) : None;
}
