using Darkroom.Looks;
using Darkroom.Interface.Picture;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Skia;
using System.Globalization;

namespace Darkroom.Interface.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record EffectLayers(DarkroomState Room, Form<DarkroomState> Panel) : View.Component {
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

    private static readonly StyleRole s_dot = new();

    public override View Drawn(Context context) {
        Snapshot<DarkroomState> snapshot = Panel.State;
        CultureInfo culture = snapshot.Format.Culture;
        string name = Room.LookHeading(culture);
        EffectChain stack = Room.Stack;
        Seq<Effect> effects = EffectRows.Visible(stack).Strict();
        Seq<GuideRole> guides = Room.Picture.Frame.Map(frame => toSeq(GuideRole.Items)
            .Filter(role => frame.Channels.Exists(channel => channel == role.Channel))).IfNone([]);
        Key key = new Key.Named(nameof(EffectLayers));
        Seq<Layer> layers = [.. effects.Map<Layer>(static effect => new Layer.Film(effect)), new Layer.Render(),
            .. guides.Map<Layer>(static guide => new Layer.Channel(guide))];
        Bound<Seq<Layer>> rows = Bound.ReadOnly(key, name, layers) with { Format = snapshot.Format };
        HashSet<Key> hidden = Room.View.Held<PictureTool.Layers>().Map(static tool => tool.Hidden).IfNone([]);
        Option<RenderChannel> channelHeld = Room.View.Held<PictureTool.Layers>().Bind(static tool => tool.Channel);
        Factor aspect = Room.Picture.Frame.Map(static frame => RenderPicture.Aspect(frame.Extent)).IfNone(Factor.Unit);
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
                Layer.Channel { Guide: var guide } => Plate(layer, EffectRows.GuideName(guide, culture), None, Room.Picture.Frame.Map<ItemPicture>(frame =>
                    new ItemPicture.Live((frame, Room.Picture.Revision, guide), size => RenderPicture.Channel(frame, guide.Channel, size))),
                    visible, enabled: true, near, channelHeld == Some((RenderChannel)guide.Channel), Some(InspectChannel(guide.Channel))) with {
                    Section = DarkroomWords.Write(culture, "Layers.CapturedChannels"),
                },
                Layer.Render => Plate(layer, DarkroomWords.Write(culture, "Files.Layer.Render"),
                    Room.Chosen.Filter(entry => entry.Id == Room.Picture.SourceId).Bind(_ => RenderRows.RenderTiming(Room, culture))
                        || Some(DarkroomWords.Write(culture, "Layers.Base")),
                    Room.Picture.Frame.Map<ItemPicture>(_ => RenderPicture.Thumbnail(Room, baseline)), visible, enabled: true, near,
                    sourceProof.IsSome && Room.View.Preview == sourceProof, sourceProof.Map(_ => InspectProof(sourceProof))),
            };

            Item<Layer> EffectProof(Effect effect) {
                Option<string> formation = Formation(effect, culture);
                Option<string> missing = EffectRows.MissingNote(EffectRows.MissingGuides(Room, effect), culture);
                Option<PicturePreview> proof = Some<PicturePreview>(new PicturePreview.Layer(effect.Id,
                    formation.IsSome ? LayerProof.Enabled : LayerProof.Difference));
                bool chosen = Room.View.Preview == proof;
                bool emphasized = chosen || effect.Kind.Scale == EffectScale.Fine;
                Option<ItemPicture> image = Room.Picture.Frame.Filter(_ => missing.IsNone).Map<ItemPicture>(_ => formation.IsSome
                    ? RenderPicture.Thumbnail(Room, stack.Through(effect.Id).Bind(prefix => prefix.Applied(new EffectEdit.Replace(effect with { On = true }))))
                    : Film.Pictured(Room, effect, emphasized, light));
                string note = (missing || formation || effect.Kind.Strength.Filter(_ => visible && effect.On && !chosen)
                        .Map(main => EffectRows.DisplayedStrength(effect, main).Value.Said(effect, snapshot.Format)))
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

    internal static View.Fitted Comparison(DarkroomState room, Effect effect, CultureInfo culture) {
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

    internal static Option<string> Formation(Effect effect, CultureInfo culture)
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
}
