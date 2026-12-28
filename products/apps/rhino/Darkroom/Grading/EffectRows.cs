using System.Globalization;
using Darkroom.Filmstrips;
using Darkroom.Grading.Masks;
using Darkroom.Looks;
using Darkroom.Pictures;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rhino;
using SkiaSharp;

namespace Darkroom.Grading;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectRows {
    private sealed record Readout(Property<Effect> Property, string Name, View Caption, bool Expanded, bool Ends, Fraction Ink) : IShapeReader<Field<Effect>> {
        public Field<Effect> Read<T>() where T : notnull
            => Property is Property<Effect, T> member
                ? new Field<Effect, T>(member) {
                    Control = new FieldForm<T>.Drawn(bound => !Expanded && bound.Domain is Domain<T>.Measured
                        ? GradeTrack.Of(bound with { Name = Name }, label: Caption) with { Ends = Ends }
                        : new View.Flex(PhysicalAxis.Horizontal, Caption.Stretched(PhysicalAxis.Horizontal),
                            new Reading<T>(bound) { Style = new(None) { Opacity = Ink } }) { Gap = Gap.Row }),
                }
                : Fault.Of(SkiaReason.Derived, Property.Key).Throw<Field<Effect>>();
    }

    internal static SKSizeI PatchSize { get; } = new(66, 36);
    private const int ProofSteps = 9;
    private static readonly StyleRole s_open = new();
    private static readonly StyleSheet s_openStyle = new([(s_open, ViewStyle.Unpainted with {
        Shape = new Shape.Rounded(),
        Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.10f)))),
        Lengths = [(StyleLength.Inset, Gap.Inset), (StyleLength.Radius, new Metric.Points(4f))],
    })]);

    internal static Seq<GuideRole> MissingGuides(DarkroomState room, Seq<GuideRole> required)
        => room.Picture.Frame.Map(frame => {
            HashSet<RenderChannel> available = toHashSet(frame.Channels);
            return required.Distinct().Filter(role => !available.Contains(role.Channel));
        }).IfNone([]);

    internal static Seq<GuideRole> MissingGuides(DarkroomState room, Effect effect)
        => MissingGuides(room, (effect with { On = true, Mix = effect.Mix is 0f ? 1f : effect.Mix }).Needs.Guides);

    internal static Option<string> MissingNote(Seq<GuideRole> guides, CultureInfo culture)
        => Some(guides).Filter(static needed => !needed.IsEmpty).Map(needed => DarkroomWords.Write(culture, "Picture.NeedsChannels", ("channels",
            DarkroomWords.FormatList(needed.Map(role => GuideName(role, culture)), culture))));

    internal static string GuideName(GuideRole role, CultureInfo culture)
        => DarkroomWords.Write(culture, role.Map(depth: "Files.Layer.Distance", normal: "Compare.Normal", albedo: "Files.Layer.Albedo",
            objectId: "Files.Layer.Objects", materialId: "Files.Layer.Materials"));

    internal static Option<ItemPicture> Patch(DarkroomState room, EffectChain stack, EffectScale scale, UnitPoint spot)
        => room.Picture.Frame.Map<ItemPicture>(frame => new ItemPicture.Live((frame, room.Picture.Revision, stack, scale, spot),
            size => RenderPicture.Patch(PictureCache.Of(room.Document), room, stack, scale, spot, size)));

    internal static UnitPoint Spot(DarkroomState room, Effect effect)
        => effect.Kind.Scale == EffectScale.Fine ? room.View.Spot : room.Picture.SpotFor(effect.Id, room.View.Spot).IfNone(room.View.Spot);

    internal static Option<(int Count, Func<Effect, Option<ItemPicture>> Picture)> Samples(DarkroomState room, Effect effect, Key setting)
        => Some<(int, Func<Effect, Option<ItemPicture>>)>((ProofSteps, stepped =>
            (EffectVariation.Offers(effect, setting) ? EffectVariation.Flattened(stepped, setting) : stepped)
                .Bind(flat => room.Stack.Applied(new EffectEdit.Replace(flat with { On = true })))
                .ToOption().Bind(stack => Patch(room, stack, effect.Kind.Scale, Spot(room, effect)))))
            .Filter(_ => room.Picture.Frame.IsSome && MissingGuides(room, effect).IsEmpty);

    internal static Seq<Effect> Visible(EffectChain stack) => stack.Effects.Filter(effect => !stack.IsBase(effect)).Rev();

    private static Key EffectNameKey(Effect effect) => new Key.Named(nameof(EffectKind.Name)).Under(DarkroomInterface.KeyOf(effect.Id));

    internal static Key FilmKey(Effect effect) => new Key.Named(nameof(Films)).Under(DarkroomInterface.KeyOf(effect.Id));

    internal static Key ProofKey(Effect effect) => new Key.Named(nameof(RenderPicture.Proof)).Under(DarkroomInterface.KeyOf(effect.Id));

    internal static ItemPicture.Live Proof(DarkroomState room, Effect effect)
        => new((room.Picture.SourceId, room.Picture.Revision, room.Stack, effect.Id, room.View.Spot), size => {
            Effect enabled = effect with { On = true };
            return RenderPicture.Proof(PictureCache.Of(room.Document), room,
                room.Stack.Applied(new EffectEdit.Replace(enabled)), enabled, size);
        });

    private static Fin<DarkroomState> Written(DarkroomState room, Seq<Effect> films)
        => room.Stack.Edited(effect => !room.Stack.IsBase(effect), films.Rev()).Map(stack => room with {
            Stack = stack,
            View = room.View with {
                Open = room.View.Open.Filter(id => stack.Find(id).IsSome),
                Preview = room.View.Preview.Filter(preview => preview is not PicturePreview.Layer layer || stack.Find(layer.Id).IsSome),
            },
        });

    internal static Property<Effect, float> Mix { get; } = Property.Of(static (Effect held) => held.Mix);

    extension(EffectKind kind) {
        internal Option<Property<Effect>> Strength => kind.Main || Some<Property<Effect>>(Mix).Filter(_ => kind.Mixes);
    }

    internal static (Property<Effect> Value, bool Varied) DisplayedStrength(Effect effect, Property<Effect> main) {
        Property<Effect, (double First, double Second)> endpoints = EffectVariation.Endpoints(main);
        return endpoints.Read(effect).IsSome ? (endpoints, true) : (main, false);
    }

    internal static Rasm.Skia.Interfaces.Operation<Effect> Variation(DarkroomState room, Key setting)
        => Row.Run<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.Two"), held => VariationTool.Open(room, held, setting)) with {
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
                Option<Rasm.Skia.Interfaces.Operation<Effect>> test = strength.Filter(_ => missing.IsEmpty && room.Picture.Frame.IsSome).Map(main => Row.Run<Effect>(DarkroomWords.Write(culture, "Picture.Test"),
                    held => Test(room, held, main.Key)) with { Icon = DarkroomPanes.IconFor("Steps") });
                Option<Rasm.Skia.Interfaces.Operation<Effect>> vary = effect.Kind.Main.Filter(main => EffectVariation.Offers(effect, main.Key)).Map(main => Variation(room, main.Key));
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
                        }).ToSeq() + EffectLayers.Formation(effect, culture).Map<View>(summary => new View.Text(summary) {
                            Role = TypeRole.Note, MaxLines = 2,
                            Behavior = Behavior.None with { Help = new View.Text(DarkroomWords.Write(culture, "Picture.FormationHint")) },
                        }).ToSeq() + Some(effect).Filter(held => open && held.On && held.Kind.Mixes)
                            .Map(held => MaskTool.Title(room, held.Where, brief: true)).Filter(static place => place.Length > 0)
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
                        Row.Change<Effect>(DarkroomWords.Write(culture, "Picture.Reset"), held => LookLibrary.Basis(room.BaseLook, held) with { Id = held.Id, On = held.On }),
                        Row.Run<Effect>(DarkroomWords.Write(culture, "Picture.SaveEffect"), held =>
                            DarkroomPanel.Interface.Ask(room.Document, new Question<Looks.Look.Single>(DarkroomWords.Write(culture, "Picture.SaveEffect"),
                                new Looks.Look.Single(Guid.CreateVersion7(), held.Kind.Name, LookPlace.Document, held),
                                new Group<Looks.Look.Single>(Row.Of(static (Looks.Look.Single draft) => draft.Name),
                                    Row.Choose<Looks.Look.Single, LookPlace>(DarkroomWords.Write(culture, "Command.Place"), _ => room.Looks.SavePlaces,
                                        static (draft, place) => draft with { Place = place }) with {
                                        Face = (_, place) => new Item<LookPlace>(DarkroomWords.Place(place, culture)),
                                    })), draft => EffectGallery.Updated(room, new LookEdit.Saved(draft with { Name = draft.Name.Trim() }), culture))),
                        Remove(room),
                    ],
                };
            },
        };
    }

    internal static IO<Unit> Test(DarkroomState room, Effect effect, Key setting)
        => DarkroomState.Write(room.Document, view => view with {
            Tool = Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Strengths(effect.Id, setting)))),
            Preview = None,
        });

    internal static Rasm.Skia.Interfaces.Operation<Effect> Remove(DarkroomState room)
        => Row.Run<Effect>(DarkroomWords.Write(LocalText.Culture, "Picture.Remove"), held => room.Apply(new EffectEdit.Remove(held.Id))
            >> DarkroomState.Write(room.Document, view => view with {
                Open = view.Open.Filter(id => id != held.Id),
                Preview = view.Preview.Filter(current => current is not PicturePreview.Layer layer || layer.Id != held.Id),
            })) with {
            Icon = DarkroomPanes.IconFor("Remove"),
            Emphasis = Emphasis.Destructive,
        };

    public static Func<RhinoDoc, StateSource<EffectChain>, HostView.Section> Section { get; } = static (_, source) => new HostView.Section {
        Identity = typeof(DarkroomEffect),
        Presentation = new CommandPresentation(nameof(Darkroom)),
        Children = [Seq(new Group<EffectChain>(
            new Items<EffectChain, Effect>(Property.Of(static (EffectChain stack) => stack.Effects) with {
                Write = Some<Func<EffectChain, Seq<Effect>, Fin<EffectChain>>>(static (stack, effects) => stack.Edited(static _ => true, effects)),
            }) {
                Added = Some<Command<EffectChain>>(Row.Choose<EffectChain, EffectKind>(DarkroomWords.Write(LocalText.Culture, "Picture.AddEffect"), EffectGallery.Available, EffectGallery.Inserted) with {
                    Face = static (_, kind) => new Item<EffectKind>(kind.Name) { Section = Some(kind.Family.Caption) },
                }),
                Face = static (_, effect) => new Item<Effect>(effect.Kind.Name) {
                    Section = Some(DarkroomWords.Stage(effect.Kind.Stage, LocalText.Culture)),
                    On = Some(Row.Of(static (Effect held) => held.On)),
                    Body = effect.Read(new EffectParameters(None)),
                },
            })).In(DarkroomPlugIn.Clock, _ => source)],
    };
}
