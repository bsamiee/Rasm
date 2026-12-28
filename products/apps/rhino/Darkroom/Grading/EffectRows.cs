using System.ComponentModel;
using System.Globalization;
using Darkroom.Filmstrips;
using Darkroom.Grading.Masks;
using Darkroom.Looks;
using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.HostViews;
using Rasm.RhinoCommon.Render;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using Rhino;
using SkiaSharp;

namespace Darkroom.Grading;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectRows {
    private sealed record Readout(Property<Effect> Property, string Name, View Caption, bool Expanded, bool Ends, Fraction Ink) : IShapeReader<Field<Effect>> {
        public Field<Effect> Read<T>() where T : notnull
            => Property is Property<Effect, T> member
                ? new Field<Effect, T>(member).Drawn(bound => !Expanded && bound.Domain is Domain<T>.Measured
                    ? new Slider<T>(bound with { Name = Name }) { Label = Caption, Ends = Ends }
                    : new View.Flex(PhysicalAxis.Horizontal, Caption.Stretched(PhysicalAxis.Horizontal),
                        new Readout<T>(bound) { Style = new(None) { Opacity = Ink } }) { Gap = Gap.Row })
                : Fault.Of(EditingReason.Unfit, Property.Key).Throw<Field<Effect>>();
    }

    internal static SKSizeI PatchSize { get; } = new(66, 36);
    private const int ProofSteps = 9;
    private static readonly StyleRole s_open = new();
    private static readonly StyleSheet s_openStyle = new([(s_open, ViewStyle.Unpainted with {
        Shape = new Shape.Rounded(),
        Fills = Seq<Paint>(PanelInterface.Inked(Fraction.Create(0.10f))),
        Lengths = [(LengthProperty.Inset, Gap.Inset), (LengthProperty.Radius, new StyleLength(4f))],
    })]);

    internal static Seq<PlaneRole> MissingGuides(Workspace workspace, Seq<PlaneRole> required)
        => workspace.Picture.Frame.Map(frame => toSeq(required.AsEnumerable().Except(frame.Source.Roles)).Strict()).IfNone([]);

    internal static Seq<PlaneRole> MissingGuides(Workspace workspace, Effect effect)
        => MissingGuides(workspace, (effect with { On = true, Mix = effect.Mix.Value is 0f ? 1f : effect.Mix }).Needs.Guides);

    internal static Option<string> MissingNote(Seq<PlaneRole> guides, CultureInfo culture)
        => Some(guides).Filter(static needed => !needed.IsEmpty).Map(needed => Wording.Write(culture, "Picture.NeedsChannels", ("channels",
            Wording.FormatList(needed.Map(role => GuideName(role, culture)), culture))));

    internal static string GuideName(PlaneRole role, CultureInfo culture)
        => RenderGuide.For(role).Map(guide => Wording.Write(culture, guide.Map(depth: "Files.Layer.Distance", normal: "Compare.Normal", albedo: "Files.Layer.Albedo",
            objectId: "Files.Layer.Objects", materialId: "Files.Layer.Materials"))).IfNone(role.ToString);

    internal static Option<ItemPicture> Patch(Workspace workspace, EffectChain stack, bool fine, UnitPoint spot)
        => workspace.Picture.Frame.Map<ItemPicture>(frame => new ItemPicture.Live((frame, workspace.Picture.Revision, stack, fine, spot),
            size => RenderPicture.Frame(workspace, stack, size, RenderPicture.PatchArea(frame.Extent, fine, spot, size), fine)));

    internal static UnitPoint Spot(Workspace workspace, Effect effect)
        => effect.Kind.Fine ? workspace.View.Spot : workspace.Picture.Reached(effect.Id).IfNone(workspace.View.Spot);

    internal static Option<(int Count, Func<Effect, Option<ItemPicture>> Picture)> Samples(Workspace workspace, Effect effect, Key setting)
        => Some<(int, Func<Effect, Option<ItemPicture>>)>((ProofSteps, stepped =>
            EffectVariation.Of(stepped, setting).Filter(static varied => varied.Applies).Map(static varied => varied.Along(None)).IfNone(stepped)
                .Bind(flat => workspace.Stack.Applied(new EffectEdit.Replace(flat with { On = true })))
                .ToOption().Bind(stack => Patch(workspace, stack, effect.Kind.Fine, Spot(workspace, effect)))))
            .Filter(_ => workspace.Picture.Frame.IsSome && MissingGuides(workspace, effect).IsEmpty);

    internal static Field<Workspace> Sampled(Workspace workspace, Property<Workspace> setting)
        => Row.Of(setting).Sampled(Conversions.Present<(int, Func<Workspace, Option<ItemPicture>>)>(workspace.Picture.Frame.IsSome, (ProofSteps, static stepped =>
            Patch(stepped, stepped.Stack, fine: false, stepped.View.Spot))));

    [Description("An effect the sliders above the list stand for is a row while it is open, so the first of a kind can be given a place of its own")]
    private static bool Listed(Workspace workspace, Effect effect) => !workspace.Stack.IsBase(effect) || workspace.View.Open.Exists(id => id == effect.Id);

    internal static Seq<Effect> Visible(Workspace workspace) => workspace.Stack.Effects.Filter(effect => Listed(workspace, effect)).Rev();

    internal static Key DifferenceKey(Effect effect) => new Key.Named(nameof(EffectDifference)).Under(PanelInterface.KeyOf(effect.Id));

    internal static Key ProofKey(Effect effect) => new Key.Named(nameof(RenderPicture.Proof)).Under(PanelInterface.KeyOf(effect.Id));

    internal static ItemPicture.Live Proof(Workspace workspace, Effect effect)
        => new((workspace.Picture.SourceId, workspace.Picture.Revision, workspace.Stack, effect.Id, workspace.View.Spot), size => {
            Effect enabled = effect with { On = true };
            return RenderPicture.Proof(workspace, workspace.Stack.Applied(new EffectEdit.Replace(enabled)), enabled, size);
        });

    private static WorkspaceView Shut(WorkspaceView view, Guid effect)
        => view with {
            Open = view.Open.Filter(id => id != effect),
            Preview = view.Preview.Filter(preview => preview is not PicturePreview.Layer layer || layer.Id != effect),
        };

    internal static (Property<Effect> Value, bool Varied) DisplayedStrength(Effect effect, Property<Effect> main) {
        Property<Effect, (double First, double Second)> endpoints = EffectVariation.EndsOf(main);
        return endpoints.Read(effect).IsSome ? (endpoints, true) : (main, false);
    }

    internal static Command<Effect>.Run Variation(Workspace workspace, Key setting)
        => Row.Run<Effect>(Wording.Write(LocalText.Culture, "Picture.Two"), held => VariationTool.Open(workspace, held, setting))
            .Styled(icon: Overlays.IconFor("Two"));

    internal static Items<Workspace, Effect> List(Snapshot<Workspace> snapshot, Func<Effect, View>? detail = null) {
        CultureInfo culture = snapshot.Format.Culture;
        Property<Workspace, Seq<Key>> opened = Property.Of(static (Workspace workspace) => workspace.View.Open)
            .Mapped(static open => open.Map(PanelInterface.KeyOf), static keys => keys.Traverse(PanelInterface.IdOf).As());
        return new Items<Workspace, Effect>(new Property<Workspace, Seq<Effect>>(new Key.Named(nameof(EffectChain.Effects)), Wording.Write(LocalText.Culture, "Picture.Effects"),
            static workspace => Some(Visible(workspace))) {
            Write = Some<Func<Workspace, Seq<Effect>, Fin<Workspace>>>(static (workspace, effects) =>
                workspace.Stack.Edited(effect => Listed(workspace, effect), effects.Rev()).Map(stack => workspace with { Stack = stack })),
        }) {
            Removable = false,
            Identity = Some<Func<Effect, Key>>(static effect => PanelInterface.KeyOf(effect.Id)),
            Selected = Some<Field<Workspace>>(new Field<Workspace, Seq<Key>>(opened)),
            Face = (workspace, effect) => {
                bool open = workspace.View.Open.Exists(id => id == effect.Id);
                Seq<PlaneRole> missing = MissingGuides(workspace, effect);
                string power = Wording.Write(culture, effect.On ? "Picture.ToggleOff" : "Picture.ToggleOn", ("effect", effect.Kind.Name));
                string disclosure = Wording.Write(culture, open ? "Picture.Shut" : "Picture.Open");
                IO<Unit> ToggleSettings(Effect held)
                    => Workspace.Write(workspace.Document, view => view.Open.Exists(id => id == held.Id) ? Shut(view, held.Id) : Shut(view, held.Id) with { Open = view.Open.Add(held.Id) });
                Fraction ink = effect.On ? Fraction.MaxValue : Fraction.Create(0.55f);
                View name = new View.Flex(PhysicalAxis.Horizontal,
                    new View.Layers { Style = new(StyleRole.Chevron) { States = open ? [StyleState.Chosen] : [] } },
                    new View.Text(effect.Kind.Name) { Role = TypeRole.Label }) {
                    Key = new Key.Named(nameof(EffectKind.Name)).Under(PanelInterface.KeyOf(effect.Id)),
                    Align = UnitPoint.Leading,
                    Gap = Gap.Inner,
                    Style = new(None) { Opacity = ink },
                    Behavior = Behavior.None with { Interaction = new Interaction.Press(_ => ToggleSettings(effect)), Help = new View.Text(disclosure) },
                    Accessibility = new() { Role = AccessibilityRole.Disclosure, Expanded = open, Label = effect.Kind.Name },
                };
                return new Item<Effect>(effect.Kind.Name) {
                    Section = Some(Wording.Stage(effect.Kind.Stage, culture)),
                    On = Some(Row.Of(static (Effect held) => held.On).Drawn(bound => new Toggle(bound with { Name = power }) {
                        Kind = ControlKind.Button,
                        Icon = Overlays.IconFor("Power"),
                        Style = new(None) { Opacity = ink },
                        Behavior = Behavior.None with { Help = new View.Text(power) },
                    })),
                    Value = effect.Kind.Strength.Map(main => {
                        (Property<Effect> shown, bool varied) = DisplayedStrength(effect, main);
                        return shown.Open(new Readout(shown, effect.Kind.Name, name, open, varied, ink));
                    }),
                    Actions = [
                        .. effect.Kind.Strength.Filter(_ => missing.IsEmpty && workspace.Picture.Frame.IsSome).Map<Command<Effect>>(main => Row.Run<Effect>(Wording.Write(culture, "Picture.Test"),
                            held => Test(workspace, held, main.Key)).Styled(icon: Overlays.IconFor("Steps"))).ToSeq(),
                        .. effect.Kind.Main.Filter(main => EffectVariation.Of(effect, main.Key).Exists(static varied => varied.Applies))
                            .Map<Command<Effect>>(main => Variation(workspace, main.Key)).ToSeq(),
                        Row.Change<Effect>(power, static held => held with { On = !held.On }),
                        Row.Run<Effect>(disclosure, held => ToggleSettings(held)),
                        .. Some(effect).Filter(static held => held.Kind is not EffectKind<ImageFormation>).Map<Command<Effect>>(_ =>
                            Row.Run<Effect>(Wording.Write(culture, "Views.Duplicate"), held => workspace.Apply(new EffectEdit.Insert(
                                held with { Id = Guid.CreateVersion7() }, Some(workspace.Stack.Effects.TakeWhile(prior => prior.Id != held.Id).Count + 1))))).ToSeq(),
                        Row.Change<Effect>(Wording.Write(culture, "Picture.Reset"), held => LookLibrary.Basis(workspace.BaseLook, held) with { Id = held.Id, On = held.On }),
                        Row.Run<Effect>(Wording.Write(culture, "Picture.SaveEffect"), held =>
                            FinishingPanel.Interface.Ask(workspace.Document, new Question<Looks.Look.Single>(Wording.Write(culture, "Picture.SaveEffect"),
                                new Looks.Look.Single(Guid.CreateVersion7(), held.Kind.Name, RenderSettingsSource.Stored, held),
                                new Group<Looks.Look.Single>(Row.Of(static (Looks.Look.Single draft) => draft.Name),
                                    LookRows.Placed<Looks.Look.Single>(Wording.Write(culture, "Command.Place"), workspace.Looks, static (draft, place) => draft with { Location = place }))),
                                draft => LookLibrary.Save(workspace.Document, draft))),
                        Remove(workspace),
                    ],
                }.Styled(presentation: Some<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>>(parts => {
                    Seq<View> placement = MissingNote(missing, culture).Map<View>(static note => new View.Text(note) {
                        Role = TypeRole.Note, Style = new(StyleRole.Caption) { States = [StyleState.Refused] },
                    }).ToSeq() + SolvedMatter.Note(effect, snapshot.Format).Filter(_ => effect.On).Map<View>(static note => new View.Text(note.Text) {
                        Role = TypeRole.Note, Style = new(StyleRole.Caption) { States = note.Refused ? [StyleState.Refused] : [] },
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
                        ? new View.Flex(PhysicalAxis.Vertical, caption.Cons(Optional(detail).Map(draw => draw(effect).Stretched(PhysicalAxis.Horizontal)).ToSeq())) {
                            Gap = Gap.Inset,
                            Style = new(s_open) { Rules = s_openStyle },
                        }.Stretched(PhysicalAxis.Horizontal)
                        : caption;
                }));
            },
        }.Styled(arrangement: new Arrangement.List() {
            ExpandSelection = true,
            RowHeight = Sizing.Content with { Min = new StyleLength { Controls = 1.5f } },
        });
    }

    internal static IO<Unit> Test(Workspace workspace, Effect effect, Key setting)
        => TestStrip.Open(workspace, new StripSource.Strengths(effect.Id, setting));

    internal static Command<Effect>.Run Remove(Workspace workspace)
        => Row.Run<Effect>(Wording.Write(LocalText.Culture, "Picture.Remove"), held => workspace.Apply(new EffectEdit.Remove(held.Id))
            >> Workspace.Write(workspace.Document, view => Shut(view, held.Id))).Styled(icon: Overlays.IconFor("Remove")) with {
            Emphasis = Emphasis.Destructive,
        };

    public static Func<RhinoDoc, StateSource<EffectChain>, HostView.Section> Section { get; } = static (_, source) => new HostView.Section {
        Identity = typeof(GradeEffect),
        Presentation = new CommandPresentation(nameof(Darkroom)),
        Children = [Seq(new Group<EffectChain>(
            new Items<EffectChain, Effect>(Property.Of(static (EffectChain stack) => stack.Effects) with {
                Write = Some<Func<EffectChain, Seq<Effect>, Fin<EffectChain>>>(static (stack, effects) => stack.Edited(static _ => true, effects)),
            }) {
                Added = Some<Command<EffectChain>>(Row.Choose<EffectChain, EffectKind>(Wording.Write(LocalText.Culture, "Picture.AddEffect"), EffectGallery.Available,
                    static (stack, kind) => stack.TryInsert(kind.First).Map(static trial => trial.Stack)) with {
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
