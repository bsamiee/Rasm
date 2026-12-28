using System.Globalization;
using Darkroom.Grading.Masks;
using Darkroom.Looks;
using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Passes;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Styling;

namespace Darkroom.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record EffectParameters(Option<Workspace> Room) : EffectReader<Seq<Group<Effect>>> {
    private static readonly Seq<Group<Motion>> s_motion =
        Group.Derived<MotionCurve>().Map(static group => group.Under<Motion>(static held => Some(held.Curve), static (held, curve) => held with { Curve = curve }))
        + Group.Derived<EffectClock>().Map(static group => group.Under<Motion>(static held => Some(held.Clock), static (held, clock) => held with { Clock = clock }));

    internal static Property<T, bool> BlendInStops<T>() where T : Effect
        => Property.Of(static (T held) => held.Logarithmic) with { Name = Wording.Write(LocalText.Culture, "Picture.BlendInStops") };

    public override Seq<Group<Effect>> Read<T>(Effect<T> effect) {
        Seq<(Key Setting, string Name)> settings = effect.Kind.Mixes ? Motion.Settings(effect.State) : [];
        Seq<Group<Effect>> comparisons = Room.ToSeq().Map(workspace => new Group<Effect>(
            Row.Show<Effect>(Wording.Write(LocalText.Culture, "Picture.ApplyEffectLook"), held => EffectLooks(workspace, held))) {
            Shown = held => !workspace.Looks.Fitting(held.Kind).IsEmpty,
        });
        Seq<Group<Effect>> derived = Group.Derived<T>().Map(static group => group.Under<Effect>(
                static held => held is Effect<T> own ? Some(own.State) : None,
                static (held, state) => held is Effect<T> own ? own with { State = state } : Fault.Of(FinishingReason.Missing, held.Id)))
            .Rewritten((Field<Effect> field) => field switch {
                Field<Effect, float> {
                    Member.Key: Key.Named { Name: nameof(Vignette.Outline.Roundness) }
                        or Key.Path { Segments: [.., Key.Named { Name: nameof(Vignette.Outline.Roundness) }] },
                } when effect is Effect<Vignette> { State: Vignette.Outline { Elliptical: true } } => None,
                Field<Effect, Option<string>> font when effect is Effect<GlyphPage> && font.Member.Key == new Key.Named(nameof(GlyphPage.Font))
                    => Some<Field<Effect>>(font with {
                        Member = font.Member with { Domain = static _ => new Domain<Option<string>>.Offered([None, .. GlyphFonts.Installed.Map(Some)]) },
                        Face = static (_, face) => new Item<Option<string>>(face.IfNone(() => Wording.Write(LocalText.Culture, "Picture.Font.System"))),
                    }),
                Field<Effect, string> font when effect is Effect<GlyphPage> && font.Member.Key == new Key.Named(nameof(GlyphPage.Font)) => None,
                _ => Decorated(field with {
                    Actions = settings.Filter(setting => setting.Setting == field.Property.Key && !effect.Motions.Exists(motion => motion.Setting == setting.Setting))
                        .Map(static setting => (Command<Effect>)Row.Change<Effect>(Wording.Write(LocalText.Culture, "Picture.Animate"), held =>
                            held with { Motions = held.Motions.Add(new Motion(setting.Setting, MotionCurve.Wander.Default)) })),
                }),
            })
            .Rewritten(static (Field<Effect> field) => field.Property.Key == new Key.Named(nameof(Sea.Waves)) ? None : Some(field))
            .Rewritten(static (Field<CloudDeck> field) => field.Property.Key is Key.Named { Name: nameof(CloudVolume.Grid) }
                or Key.Path { Segments: [.., Key.Named { Name: nameof(CloudVolume.Grid) }] } ? None : Some(field))
            .Rewritten(static (Field<Volume> field) => field.Property.Key switch {
                Key.Named { Name: nameof(Volume.Density) or nameof(Volume.Temperature) or nameof(Volume.Burning) or nameof(Volume.Color) } => None,
                Key.Named { Name: nameof(Volume.NoiseCells) } => Some(field with { Name = Wording.Write(LocalText.Culture, "Solved.Cells") }),
                Key.Named or Key.Ordinal or Key.Position or Key.Slot or Key.Path => Some(field),
            })
            .Rewritten(static (Field<Volume> field) => Some(field with { Shown = held => (held.Form is not VolumeForm.Sprites || field.Property.Key == new Key.Named(nameof(Volume.Form))) && field.Shown(held) }));
        Seq<Group<Effect>> solved = SolvedMatter.Switch(effect, Room).ToSeq().Map(static setting => new Group<Effect>(Row.Of(setting)));
        Seq<Key> chosen = Room.IsSome ? effect.Kind.Controls.Map(static control => control.Key).Strict() : [];
        (Seq<Row<Effect>> first, Seq<Row<Effect>> rest) = chosen.IsEmpty ? ([], []) : (
            derived.Bind(static group => group.Preorder()).Filter(Chosen),
            derived.Rewritten((Field<Effect> field) => Chosen(field) ? None : Some(field)).Bind(static group => group.Rows));
        Seq<Group<Effect>> groups = chosen.IsEmpty ? derived : [new Group<Effect>(first)];
        Seq<Group<Effect>> advanced = rest.IsEmpty ? [] : [new Group<Effect>(rest) { Name = Wording.Write(LocalText.Culture, "Picture.Advanced"), Folded = true }];
        Seq<Group<Effect>> hue = Room.Filter(workspace => workspace.Picture.Frame.IsSome && effect.AroundHue().IsSome).ToSeq().Map(workspace => new Group<Effect>(
            Tool(workspace, Wording.Write(LocalText.Culture, "Picture.PickHue"), new PictureTool.HuePick(effect.Id))
                .Chosen(workspace.View.Held<PictureTool.HuePick>().Exists(pick => pick.Effect == effect.Id))));
        return effect.Kind.Mixes ? [
            .. hue,
            .. solved,
            .. groups,
            new([
                Row.Of(static (Effect held) => held.Mix.Value),
                new Group<Effect>([
                    .. Room.Filter(static workspace => workspace.Picture.Frame.IsSome).ToSeq().Map(workspace => (Row<Effect>)Row.Run<Effect>(Wording.Write(LocalText.Culture,
                        "Picture.Placement", ("place", MaskTool.Title(workspace, effect.Where))),
                        held => workspace.Write(live => MaskTool.Open(live, held)))),
                    Row.Show<Effect>(nameof(Effect.Blend), static _ => new View.Text(Wording.Write(LocalText.Culture, "Picture.Blend")) { Role = TypeRole.Label }),
                    Row.Of(static (Effect held) => held.Blend),
                    Row.Of(BlendInStops<Effect>()).Drawn(static bound => new Toggle(bound) {
                        Kind = ControlKind.Check, Content = [new View.Text(bound.Name) { Role = TypeRole.Label }],
                    }),
                    .. Room.Map(EffectRows.Remove).ToSeq(),
                ]).Styled(arrangement: new Arrangement.Sentence()),
                Row.Of(static (Effect held) => held.Exposure) with { Shown = static held => held.Kind.Exposure.IsSome },
            ]),
            .. advanced,
            new([
                Row.Choose<Effect, (string Name, Coverage Place)>(Wording.Write(LocalText.Culture, "Command.Where"),
                    static _ => Coverage.Named, static (held, named) => held with { Where = named.Place }) with {
                    Face = static (_, named) => new Item<(string Name, Coverage Place)>(StateShape.Worded(named.Name)),
                },
                CoverageLayers(Property.Of(static (Effect held) => held.Where)),
            ]) { Name = Wording.Write(LocalText.Culture, "Picture.Where"), Folded = true },
            new Group<Effect>(CoverageLayers(Property.Of(static (Effect held) => held.Mix.Follows)
                .Mapped(static followed => followed.IfNone(Coverage.Whole), static next => Some(next).Filter(static layered => !layered.Layers.IsEmpty)))) {
                Name = Wording.Write(LocalText.Culture, "Picture.Modulation"),
                Folded = true,
                Shown = static held => held.Mix.Follows.IsSome,
            },
            new(Row.Each(static (Effect held) => held.Motions) with {
                Ordered = false,
                Identity = Some<Func<Motion, Key>>(static motion => motion.Setting),
                Face = (_, motion) => new Item<Motion>(settings.Find(setting => setting.Setting == motion.Setting)
                    .Map(static setting => setting.Name).IfNone(motion.Setting.Identifier)) { Body = s_motion },
            }) { Name = Wording.Write(LocalText.Culture, "Picture.Motions"), Folded = true, Shown = static held => !held.Motions.IsEmpty },
            .. comparisons,
        ] : [.. groups, .. Room.Map(workspace => new Group<Effect>(EffectRows.Remove(workspace))).ToSeq(), .. advanced, .. comparisons];

        bool Chosen(Row<Effect> row) => row.Key.Exists(key => chosen.Exists(setting => setting == key));

        Field<Effect> Decorated(Field<Effect> field)
            => Room.Map(workspace => {
                Key setting = field.Property.Key;
                bool vary = EffectVariation.Of(effect, setting).Exists(static varied => varied.Applies);
                Property<Effect, (double First, double Second)> pair = EffectVariation.EndsOf(field.Property);
                bool Active(Effect held) => pair.Read(held).IsSome;
                bool paired = vary && Active(effect);
                Option<(int Count, Func<Effect, Option<ItemPicture>> Picture)> samples = paired || field.Property.Across(effect, 2).Exists(stepped => SolvedMatter.SolvesAnew(effect, stepped)) ? None : EffectRows.Samples(workspace, effect, setting);
                Option<Command<Effect>> test = field.Property.Number(effect).Filter(_ => samples.IsSome && field.Property.Measure(effect).IsSome).Map<Command<Effect>>(_ =>
                    Row.Run<Effect>(Wording.Write(LocalText.Culture, "Picture.TestValues"), held => EffectRows.Test(workspace, held, setting)).Styled(icon: Overlays.IconFor("Steps")));
                Field<Effect> control = paired
                    ? Row.Of(pair).Drawn(static bound => new Slider<(double First, double Second)>(bound) { Ends = true }) with { Name = field.Name, Folded = field.Folded, Actions = field.Actions }
                    : field.Defaulted(held => LookLibrary.Basis(workspace.BaseLook, held)) with { Actions = field.Actions + test.ToSeq() };
                return control.Sampled(samples) with {
                    Action = vary ? Some<(Command<Effect>, Func<Effect, bool>)>((EffectRows.Variation(workspace, setting), Active)) : None,
                };
            }).IfNone(field);
    }

    private static View EffectLooks(Workspace workspace, Effect target) {
        CultureInfo culture = LocalText.Culture;
        return new Group<Unit>(workspace.Looks.Fitting(target.Kind).Map<Row<Unit>>(look => Row.Run<Unit>(
            Wording.Write(culture, "Command.LookChoice", ("name", look.DisplayName(culture)), ("place", Wording.Place(look.Location, culture))),
            _ => LookLibrary.Apply(workspace.Document, look, target.Id)))) {
            Key = new Key.Named(nameof(EffectLooks)).Under(Item.KeyOf(target.Id)),
            Name = Wording.Write(culture, "Picture.ApplyEffectLook"),
            Folded = true,
        }.Button();
    }

    private static Command<Effect>.Run Tool(Workspace workspace, string name, PictureTool tool)
        => Row.Run<Effect>(name, _ => workspace.Write(live => live.Tooled(Some(tool))));

    private Items<Effect, CoverageLayer> CoverageLayers(Property<Effect, Coverage> coverage) {
        Property<Effect, Seq<CoverageLayer>> layers = Property.Of(static (Coverage held) => held.Layers).Under(coverage.Read, coverage.Written);
        return new(layers with { Key = layers.Key.Under(coverage.Key) }) {
            Added = Some<Command<Effect>>(Row.Change<Effect>(Wording.Write(LocalText.Culture, "Picture.AddLayer"), held =>
                coverage.Read(held).ToFin(Fault.Of(FinishingReason.Missing, coverage.Key))
                    .Bind(current => coverage.Written(held, new Coverage(current.Layers.Add(CoverageSource.Ramp.Default)))))),
            Face = (_, layer) => new Item<CoverageLayer>(StateShape.Worded(layer.Source.GetType().Name)) {
                Body = Group.Derived<CoverageLayer>().Rewritten((Items<CoverageLayer, Guid> owners) => owners with {
                    Ordered = false,
                    Face = (_, id) => new Item<Guid>(Room.Map(workspace => workspace.OwnerName(id)).IfNone(id.ToString("D"))),
                }),
            },
        };
    }
}
