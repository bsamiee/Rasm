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
        Fills = Seq<Paint>(new Paint.Solid(PanelInterface.Inked(Fraction.Create(0.10f)))),
        Lengths = [(LengthProperty.Inset, Gap.Inset), (LengthProperty.Radius, new Metric.Points(4f))],
    })]);

    internal static Seq<GuideRole> MissingGuides(Workspace workspace, Seq<GuideRole> required)
        => workspace.Picture.Frame.Map(frame => {
            HashSet<RenderChannel> available = toHashSet(frame.Channels);
            return required.Distinct().Filter(role => !available.Contains(role.Channel));
        }).IfNone([]);

    internal static Seq<GuideRole> MissingGuides(Workspace workspace, Effect effect)
        => MissingGuides(workspace, (effect with { On = true, Mix = effect.Mix is 0f ? 1f : effect.Mix }).Needs.Guides);

    internal static Option<string> MissingNote(Seq<GuideRole> guides, CultureInfo culture)
        => Some(guides).Filter(static needed => !needed.IsEmpty).Map(needed => Wording.Write(culture, "Picture.NeedsChannels", ("channels",
            Wording.FormatList(needed.Map(role => GuideName(role, culture)), culture))));

    internal static string GuideName(GuideRole role, CultureInfo culture)
        => Wording.Write(culture, role.Map(depth: "Files.Layer.Distance", normal: "Compare.Normal", albedo: "Files.Layer.Albedo",
            objectId: "Files.Layer.Objects", materialId: "Files.Layer.Materials"));

    internal static Option<ItemPicture> Patch(Workspace workspace, EffectChain stack, EffectScale scale, UnitPoint spot)
        => workspace.Picture.Frame.Map<ItemPicture>(frame => new ItemPicture.Live((frame, workspace.Picture.Revision, stack, scale, spot),
            size => RenderPicture.Patch(PictureCache.Of(workspace.Document), workspace, stack, scale, spot, size)));

    internal static UnitPoint Spot(Workspace workspace, Effect effect)
        => effect.Kind.Scale == EffectScale.Fine ? workspace.View.Spot : workspace.Picture.SpotFor(effect.Id, workspace.View.Spot).IfNone(workspace.View.Spot);

    internal static Option<(int Count, Func<Effect, Option<ItemPicture>> Picture)> Samples(Workspace workspace, Effect effect, Key setting)
        => Some<(int, Func<Effect, Option<ItemPicture>>)>((ProofSteps, stepped =>
            (EffectVariation.Offers(effect, setting) ? EffectVariation.Flattened(stepped, setting) : stepped)
                .Bind(flat => workspace.Stack.Applied(new EffectEdit.Replace(flat with { On = true })))
                .ToOption().Bind(stack => Patch(workspace, stack, effect.Kind.Scale, Spot(workspace, effect)))))
            .Filter(_ => workspace.Picture.Frame.IsSome && MissingGuides(workspace, effect).IsEmpty);

    internal static Seq<Effect> Visible(EffectChain stack) => stack.Effects.Filter(effect => !stack.IsBase(effect)).Rev();

    private static Key EffectNameKey(Effect effect) => new Key.Named(nameof(EffectKind.Name)).Under(PanelInterface.KeyOf(effect.Id));

    internal static Key FilmKey(Effect effect) => new Key.Named(nameof(Films)).Under(PanelInterface.KeyOf(effect.Id));

    internal static Key ProofKey(Effect effect) => new Key.Named(nameof(RenderPicture.Proof)).Under(PanelInterface.KeyOf(effect.Id));

    internal static ItemPicture.Live Proof(Workspace workspace, Effect effect)
        => new((workspace.Picture.SourceId, workspace.Picture.Revision, workspace.Stack, effect.Id, workspace.View.Spot), size => {
            Effect enabled = effect with { On = true };
            return RenderPicture.Proof(PictureCache.Of(workspace.Document), workspace,
                workspace.Stack.Applied(new EffectEdit.Replace(enabled)), enabled, size);
        });

    private static Fin<Workspace> Written(Workspace workspace, Seq<Effect> films)
        => workspace.Stack.Edited(effect => !workspace.Stack.IsBase(effect), films.Rev()).Map(stack => workspace with {
            Stack = stack,
            View = workspace.View with {
                Open = workspace.View.Open.Filter(id => stack.Find(id).IsSome),
                Preview = workspace.View.Preview.Filter(preview => preview is not PicturePreview.Layer layer || stack.Find(layer.Id).IsSome),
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

    internal static Rasm.Skia.Interfaces.Operation<Effect> Variation(Workspace workspace, Key setting)
        => Row.Run<Effect>(Wording.Write(LocalText.Culture, "Picture.Two"), held => VariationTool.Open(workspace, held, setting)) with {
            Icon = Overlays.IconFor("Two"),
        };

    internal static Items<Workspace, Effect> Films(Snapshot<Workspace> snapshot, Arrangement.List layout, Option<Func<Effect, View>> detail = default) {
        CultureInfo culture = snapshot.Format.Culture;
        Property<Workspace, Seq<Key>> opened = Property.Of(static (Workspace workspace) => workspace.View.Open)
            .Mapped(static open => open.Map(PanelInterface.KeyOf), static keys => keys.Traverse(PanelInterface.IdOf).As());
        return new(new Property<Workspace, Seq<Effect>>(new Key.Named(nameof(EffectChain.Effects)), Wording.Write(LocalText.Culture, "Picture.Effects"),
            static workspace => Some(Visible(workspace.Stack))) {
            Write = Some(Written),
        }) {
            Arrangement = layout with {
                ExpandSelection = true,
                RowHeight = Sizing.Content with { Limits = new(new Metric.Controls(1.5f), None) },
            },
            Removable = false,
            Identity = Some<Func<Effect, Key>>(static effect => PanelInterface.KeyOf(effect.Id)),
            Selected = Some<Field<Workspace>>(new Field<Workspace, Seq<Key>>(opened)),
            Face = (workspace, effect) => {
                bool open = workspace.View.Open.Exists(id => id == effect.Id);
                Seq<GuideRole> missing = MissingGuides(workspace, effect);
                string power = Wording.Write(culture, effect.On ? "Picture.ToggleOff" : "Picture.ToggleOn", ("effect", effect.Kind.Name));
                string disclosure = Wording.Write(culture, open ? "Picture.Shut" : "Picture.Open");
                IO<Unit> ToggleSettings(Effect held)
                    => Workspace.Write(workspace.Document, view => view with {
                        Open = view.Open.Exists(id => id == held.Id) ? view.Open.Filter(id => id != held.Id) : view.Open.Add(held.Id),
                        Preview = view.Preview.Filter(preview => preview is not PicturePreview.Layer layer || layer.Id != held.Id),
                    });
                Option<Property<Effect>> strength = effect.Kind.Strength;
                Option<Rasm.Skia.Interfaces.Operation<Effect>> test = strength.Filter(_ => missing.IsEmpty && workspace.Picture.Frame.IsSome).Map(main => Row.Run<Effect>(Wording.Write(culture, "Picture.Test"),
                    held => Test(workspace, held, main.Key)) with { Icon = Overlays.IconFor("Steps") });
                Option<Rasm.Skia.Interfaces.Operation<Effect>> vary = effect.Kind.Main.Filter(main => EffectVariation.Offers(effect, main.Key)).Map(main => Variation(workspace, main.Key));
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
                    Section = Some(Wording.Stage(effect.Kind.Stage, culture)),
                    On = Some(Row.Of(static (Effect held) => held.On) with {
                        Control = new FieldForm<bool>.Drawn(bound => new Toggle(bound with { Name = power }) {
                            Form = ControlForm.Button,
                            Icon = Overlays.IconFor("Power"),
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
                            Behavior = Behavior.None with { Help = new View.Text(Wording.Write(culture, "Picture.FormationHint")) },
                        }).ToSeq() + Some(effect).Filter(held => open && held.On && held.Kind.Mixes)
                            .Map(held => MaskTool.Title(workspace, held.Where, brief: true)).Filter(static place => place.Length > 0)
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
                            Row.Run<Effect>(Wording.Write(culture, "Views.Duplicate"), held => workspace.Apply(new EffectEdit.Insert(
                                held with { Id = Guid.CreateVersion7() }, Some(workspace.Stack.Effects.TakeWhile(film => film.Id != held.Id).Count + 1))))).ToSeq(),
                        Row.Change<Effect>(Wording.Write(culture, "Picture.Reset"), held => LookLibrary.Basis(workspace.BaseLook, held) with { Id = held.Id, On = held.On }),
                        Row.Run<Effect>(Wording.Write(culture, "Picture.SaveEffect"), held =>
                            FinishingPanel.Interface.Ask(workspace.Document, new Question<Looks.Look.Single>(Wording.Write(culture, "Picture.SaveEffect"),
                                new Looks.Look.Single(Guid.CreateVersion7(), held.Kind.Name, LookPlace.Document, held),
                                new Group<Looks.Look.Single>(Row.Of(static (Looks.Look.Single draft) => draft.Name),
                                    Row.Choose<Looks.Look.Single, LookPlace>(Wording.Write(culture, "Command.Place"), _ => workspace.Looks.SavePlaces,
                                        static (draft, place) => draft with { Place = place }) with {
                                        Face = (_, place) => new Item<LookPlace>(Wording.Place(place, culture)),
                                    })), draft => EffectGallery.Updated(workspace, new LookEdit.Saved(draft with { Name = draft.Name.Trim() }), culture))),
                        Remove(workspace),
                    ],
                };
            },
        };
    }

    internal static IO<Unit> Test(Workspace workspace, Effect effect, Key setting)
        => Workspace.Write(workspace.Document, view => view with {
            Tool = Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Strengths(effect.Id, setting)))),
            Preview = None,
        });

    internal static Rasm.Skia.Interfaces.Operation<Effect> Remove(Workspace workspace)
        => Row.Run<Effect>(Wording.Write(LocalText.Culture, "Picture.Remove"), held => workspace.Apply(new EffectEdit.Remove(held.Id))
            >> Workspace.Write(workspace.Document, view => view with {
                Open = view.Open.Filter(id => id != held.Id),
                Preview = view.Preview.Filter(current => current is not PicturePreview.Layer layer || layer.Id != held.Id),
            })) with {
            Icon = Overlays.IconFor("Remove"),
            Emphasis = Emphasis.Destructive,
        };

    public static Func<RhinoDoc, StateSource<EffectChain>, HostView.Section> Section { get; } = static (_, source) => new HostView.Section {
        Identity = typeof(GradeEffect),
        Presentation = new CommandPresentation(nameof(Darkroom)),
        Children = [Seq(new Group<EffectChain>(
            new Items<EffectChain, Effect>(Property.Of(static (EffectChain stack) => stack.Effects) with {
                Write = Some<Func<EffectChain, Seq<Effect>, Fin<EffectChain>>>(static (stack, effects) => stack.Edited(static _ => true, effects)),
            }) {
                Added = Some<Command<EffectChain>>(Row.Choose<EffectChain, EffectKind>(Wording.Write(LocalText.Culture, "Picture.AddEffect"), EffectGallery.Available, EffectGallery.Inserted) with {
                    Face = static (_, kind) => new Item<EffectKind>(kind.Name) { Section = Some(kind.Family.Caption) },
                }),
                Face = static (_, effect) => new Item<Effect>(effect.Kind.Name) {
                    Section = Some(Wording.Stage(effect.Kind.Stage, LocalText.Culture)),
                    On = Some(Row.Of(static (Effect held) => held.On)),
                    Body = effect.Read(new EffectParameters(None)),
                },
            })).In(DarkroomPlugIn.Clock, _ => source)],
    };
}
