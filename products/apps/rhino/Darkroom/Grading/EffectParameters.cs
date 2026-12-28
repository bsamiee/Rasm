using System.Globalization;
using System.Numerics;
using Darkroom.Grading.Masks;
using Darkroom.Looks;
using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Effects.Optics;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Metal.Passes;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Styling;

namespace Darkroom.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record EffectParameters(Option<Workspace> Room) : EffectReader<Seq<Group<Effect>>> {
    private sealed record Parameter(Workspace Room, Property<Effect> Property, Effect Effect, Field<Effect> Field, bool Proof) : IShapeReader<Field<Effect>> {
        public Field<Effect> Read<T>() where T : notnull
            => (Property, Field) is (Property<Effect, T> member, Field<Effect, T> row) && member.Domain(Effect) is Domain<T>.Measured
                ? row with {
                    Member = member with { Default = Some<Func<Effect, Option<T>>>(_ => member.Read(LookLibrary.Basis(Room.BaseLook, Effect))) },
                    Arrangement = new Arrangement.List(),
                    Control = new FieldForm<T>.Drawn(bound => GradeTrack.Of(bound with { Name = row.Name.IfNone(bound.Name) }, proof: Proof)),
                    Actions = row.Actions + Some(member).Filter(property => Proof && property.Read(Effect).Bind(static value => Domain.Number(value)).IsSome)
                        .Map<Command<Effect>>(property => Row.Run<Effect>(Wording.Write(LocalText.Culture, "Picture.TestValues"),
                            held => EffectRows.Test(Room, held, property.Key)) with { Icon = Overlays.IconFor("Steps") }).ToSeq(),
                } : Field;
    }

    private static readonly Notation.Number s_stops = CoverageControls.Stops with { Decimals = 2 };

    private static readonly Property<Effect, Option<float>> s_threshold = Effect.Setting(static (Bloom state) => state.Threshold);
    private static readonly Property<Effect, ShortSideLength> s_spread = Effect.Setting(static (Bloom state) => state.Size);

    private static readonly Seq<Group<Motion>> s_motion =
        Group.Derived<MotionCurve>().Map(static group => group.Under<Motion>(static held => Some(held.Curve), static (held, curve) => held with { Curve = curve }))
        + Group.Derived<EffectClock>().Map(static group => group.Under<Motion>(static held => Some(held.Clock), static (held, clock) => held with { Clock = clock }));

    private static readonly Key s_range = Property.Of(static (SelectiveColor state) => state.Range).Key;
    private static readonly Key s_curves = Property.Of(static (HueCurveGrade state) => state.Curves).Key;

    private static readonly Property<Effect, float> s_cutoff = new(s_threshold.Key, s_threshold.Name,
        static held => s_threshold.Read(held).Bind(identity)) {
        Write = Some<Func<Effect, float, Fin<Effect>>>(static (held, threshold) => s_threshold.Written(held, Some(threshold))),
        Domain = static _ => new Domain<float>.Measured(new Scale(s_stops) { Step = 0.01d, Usual = (-4d, 4d) }),
    };

    private static readonly Property<Effect, float> s_radius = s_spread.Mapped<float>(static size => size, static share =>
        ShortSideLength.TryCreate(share, out ShortSideLength? size, out Fault<ImagingReason>? fault) ? size : fault) with {
        Name = Wording.Write(LocalText.Culture, "Picture.Spread"),
        Domain = static _ => new Domain<float>.Measured(Scale.Percent with { High = double.PositiveInfinity, Usual = (0d, 1d) }),
    };

    public override Seq<Group<Effect>> Read<T>(Effect<T> effect) {
        Seq<(Key Setting, string Name)> settings = effect.Kind.Mixes ? Motion.Settings(effect.State) : [];
        Seq<Group<Effect>> comparisons = Room.ToSeq().Map(workspace => new Group<Effect>(
            Row.Show<Effect>(Wording.Write(LocalText.Culture, "Picture.ApplyEffectLook"), held => EffectLooks(workspace, held))) {
            Shown = held => !workspace.Looks.Fitting(held.Kind).IsEmpty,
        });
        Seq<Group<Effect>> derived = Group.Derived<T>().Map(group => Fields(group.Under<Effect>(
                static held => held is Effect<T> own ? Some(own.State) : None,
                static (held, state) => held is Effect<T> own ? own with { State = state } : Fault.Of(FinishingReason.Missing, held.Id)))).Strict();
        bool bloom = Room.IsSome && effect is Effect<Bloom>;
        Seq<Key> bloomSettings = [s_threshold.Key, s_spread.Key, .. effect.Kind.Main.Map(static property => property.Key).ToSeq()];
        Seq<Row<Effect>> rows = derived.Bind(static group => group.Rows).Strict();
        Seq<Group<Effect>> groups = bloom
            ? [new Group<Effect>(bloomSettings.Choose(key => rows.Find(row => row.Key == Some(key)))
                .Bind(row => row.Key == Some(s_threshold.Key) ? Seq(AllLight(), row) : Seq(row)))]
            : derived;
        Seq<Row<Effect>> rest = bloom ? rows.Filter(row => !row.Key.Exists(key => bloomSettings.Exists(setting => setting == key))) : [];
        Seq<Group<Effect>> advanced = rest.IsEmpty ? [] : [new Group<Effect>(rest) { Name = Wording.Write(LocalText.Culture, "Picture.Advanced"), Folded = true }];
        return effect.Kind.Mixes ? [
            .. groups,
            new([
                Room.Match<Row<Effect>>(
                    Some: _ => Mix(EffectRows.Mix),
                    None: () => new Field<Effect, float>(EffectRows.Mix)),
                new Group<Effect>([
                    .. Room.Filter(static workspace => workspace.Picture.Frame.IsSome).ToSeq().Map(workspace => (Row<Effect>)Row.Run<Effect>(Wording.Write(LocalText.Culture,
                        "Picture.Placement", ("place", MaskTool.Title(workspace, effect.Where))),
                        held => Workspace.Write(workspace.Document, _ => MaskTool.Open(workspace, held)))),
                    Row.Show<Effect>(nameof(Effect.Blend), static _ => new View.Text(Wording.Write(LocalText.Culture, "Picture.Blend")) { Role = TypeRole.Label }),
                    Row.Of(static (Effect held) => held.Blend), .. Room.Map(EffectRows.Remove).ToSeq(),
                ]) { Arrangement = new Arrangement.Sentence() },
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
            new Group<Effect>(CoverageLayers(Property.Of(static (Effect held) => held.Modulation))) {
                Name = Wording.Write(LocalText.Culture, "Picture.Modulation"),
                Folded = true,
                Shown = static held => !held.Modulation.Layers.IsEmpty,
            },
            new(Row.Each(static (Effect held) => held.Motions) with {
                Ordered = false,
                Identity = Some<Func<Motion, Key>>(static motion => motion.Setting),
                Face = (_, motion) => new Item<Motion>(settings.Find(setting => setting.Setting == motion.Setting)
                    .Map(static setting => setting.Name).IfNone(motion.Setting.Identifier)) { Body = s_motion },
            }) { Name = Wording.Write(LocalText.Culture, "Picture.Motions"), Folded = true, Shown = static held => !held.Motions.IsEmpty },
            .. comparisons,
        ] : [.. groups, .. Room.Map(workspace => new Group<Effect>(EffectRows.Remove(workspace))).ToSeq(), .. advanced, .. comparisons];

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
                            Face = static (_, face) => new Item<Option<string>>(face.IfNone(() => Wording.Write(LocalText.Culture, "Picture.Font.System"))),
                        }),
                    Field<Effect, string> { Member.Key: Key.Path { Segments.IsEmpty: true } } when effect is Effect<GlyphCells> => None,
                    Field<Effect> field => Decorated(field with {
                        Folded = field.Folded.Map(Fields),
                        Actions = settings.Filter(setting => setting.Setting == field.Property.Key && !effect.Motions.Exists(motion => motion.Setting == setting.Setting))
                            .Map(static setting => (Command<Effect>)Row.Change<Effect>(Wording.Write(LocalText.Culture, "Picture.Animate"), held =>
                                held with { Motions = held.Motions.Add(new Motion(setting.Setting, MotionCurve.Wander.Default)) })),
                    }),
                    Command<Effect> or Display<Effect> => row,
                }),
            };

        Field<Effect> Decorated(Field<Effect> field)
            => Room.Map(workspace => {
                Key setting = field.Property.Key;
                bool hue = (effect is Effect<SelectiveColor> or Effect<HueIsolation> && setting == s_range) || (effect is Effect<HueCurveGrade> && setting == s_curves);
                bool vary = EffectVariation.Of(effect, setting).Exists(static varied => varied.Applies);
                Property<Effect, (double First, double Second)> pair = EffectVariation.EndsOf(field.Property);
                bool Active(Effect held) => pair.Read(held).IsSome;
                bool paired = vary && Active(effect);
                Option<(int Count, Func<Effect, Option<ItemPicture>> Picture)> samples = paired ? None : EffectRows.Samples(workspace, effect, setting);
                Field<Effect> control = field switch {
                    _ when paired => Endpoints(pair) with { Name = field.Name, Folded = field.Folded, Actions = field.Actions },
                    Field<Effect, Option<float>> when effect is Effect<Bloom> && setting == s_threshold.Key => new Field<Effect, float>(s_cutoff) {
                        Help = s_threshold.Help,
                        Shown = static held => s_cutoff.Read(held).IsSome,
                        Arrangement = new Arrangement.List(),
                        Control = new FieldForm<float>.Drawn(bound => GradeTrack.Of(bound, proof: samples.IsSome)),
                    },
                    Field<Effect, ShortSideLength> when effect is Effect<Bloom> && setting == s_spread.Key => new Field<Effect, float>(s_radius) {
                        Arrangement = new Arrangement.List(),
                        Control = new FieldForm<float>.Drawn(bound => GradeTrack.Of(bound, proof: samples.IsSome)),
                    },
                    _ => field.Property.Open(new Parameter(workspace, field.Property, effect, field, samples.IsSome)),
                };
                return control with {
                    Steps = samples,
                    Action = hue && workspace.Picture.Frame.IsSome
                        ? Some<(Command<Effect>, Func<Effect, bool>)>((Tool(workspace, Wording.Write(LocalText.Culture,
                            "Picture.PickHue"), new PictureTool.HuePick(effect.Id, setting)),
                            _ => workspace.View.Held<PictureTool.HuePick>().Exists(pick => pick.Effect == effect.Id)))
                        : vary ? Some<(Command<Effect>, Func<Effect, bool>)>((EffectRows.Variation(workspace, setting), Active)) : None,
                };
            }).IfNone(field);
    }

    private static View.Opening EffectLooks(Workspace workspace, Effect target) {
        CultureInfo culture = LocalText.Culture;
        string label = Wording.Write(culture, "Picture.ApplyEffectLook");
        return new View.Opening(new View.Text(label) { Role = TypeRole.Label },
            new Lazy<View>(() => new Menu<Unit>(workspace.Looks.Fitting(target.Kind).Map(look => (Row<Unit>)Row.Run<Unit>(
                Wording.Write(culture, "Command.LookChoice", ("name", look.DisplayName(culture)), ("place", Wording.Place(look.Place, culture))),
                _ => LookLibrary.Apply(workspace.Document, look, target.Id, Wording.AppliedLook(look.DisplayName(culture), culture)))),
                new Snapshot<Unit>(Seq(unit), static (_, _) => unitIO)))) {
            Key = new Key.Named(nameof(EffectLooks)).Under(PanelInterface.KeyOf(target.Id)),
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = label },
        };
    }

    private static Field<Effect, bool> AllLight()
        => new(s_threshold.Mapped(static held => held.IsNone, static all => all ? Option<float>.None : Some(0f)) with {
            Key = new Key.Named(nameof(AllLight)),
            Name = Wording.Write(LocalText.Culture, "Picture.AllLight"),
        }) { Control = ControlForm.Check };

    private static Field<Effect, float> Mix(Property<Effect, float> mix)
        => new(mix) {
            Arrangement = new Arrangement.List(),
            Control = new FieldForm<float>.Drawn(static bound => GradeTrack.Of(bound)),
        };

    private static Rasm.Skia.Interfaces.Operation<Effect> Tool(Workspace workspace, string name, PictureTool tool)
        => Row.Run<Effect>(name, _ => Workspace.Write(workspace.Document, view => view with { Tool = Some(tool), Preview = None }));

    private Items<Effect, CoverageLayer> CoverageLayers(Property<Effect, Coverage> coverage) {
        Property<Effect, Seq<CoverageLayer>> layers = Property.Of(static (Coverage held) => held.Layers).Under(coverage.Read, coverage.Written);
        return new(layers with { Key = layers.Key.Under(coverage.Key) }) {
            Added = Some<Command<Effect>>(Row.Change<Effect>(Wording.Write(LocalText.Culture, "Picture.AddLayer"), held =>
                coverage.Read(held).ToFin(Fault.Of(FinishingReason.Missing, coverage.Key))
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
                    Face = (_, id) => new Item<Guid>(Room.Map(workspace => workspace.OwnerName(id)).IfNone(id.ToString("D"))),
                },
                Group<CoverageLayer> nested => Owners(nested),
                Field<CoverageLayer> or Display<CoverageLayer> or Command<CoverageLayer> => row,
            }),
        };

    private static Field<Effect, (double First, double Second)> Endpoints(Property<Effect, (double First, double Second)> pair)
        => new(pair) {
            Arrangement = new Arrangement.List(),
            Control = new FieldForm<(double First, double Second)>.Drawn(static bound => GradeTrack.Of(bound) with { Ends = true }),
        };

    public static Fin<Effect> AppliedHue(Effect effect, Vector3 linearLight)
        => Fault.Unless(HueRange.HasHue(linearLight), ImagingReason.Range, linearLight).Bind(_ => effect switch {
            Effect<SelectiveColor> held => held.State.Range.Around(linearLight).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueIsolation> held => held.State.Range.Around(linearLight).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueCurveGrade> held => HueRange.Create(Vector3.Zero, new Vector3(1f / 6f), Vector3.Zero).Around(linearLight)
                .Bind(around => toSeq(HueCurveKind.Items).Filter(static kind => kind.Periodic).FoldM(held.State, (state, curve) => state.Pinned(curve, around)).As())
                .Map(state => (Effect)(held with { State = state })),
            _ => Fault.Of(FinishingReason.Missing, effect.Kind.Key),
        });
}
