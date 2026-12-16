using System.ComponentModel.DataAnnotations;
using Darkroom.Looks;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Media;
using Rhino;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Indexed<T>([property: Key] int At, T Held) where T : notnull;

internal sealed record EffectSettings(Option<DarkroomState> Room) : EffectReader<Seq<Group<Effect>>> {
    private static readonly Seq<Group<CoverageLayer>> s_layer = Group.Derived<CoverageLayer>();
    private static readonly Seq<Group<Motion>> s_motion =
        Group.Derived<MotionCurve>().Map(static group => group.Under<Motion>(static held => Some(held.Curve), static (held, curve) => held with { Curve = curve }))
        + Group.Derived<EffectClock>().Map(static group => group.Under<Motion>(static held => Some(held.Clock), static (held, clock) => held with { Clock = clock }));

    private static readonly Property<Effect, Seq<Indexed<CoverageLayer>>> s_layers =
        Listed(nameof(Effect.Where), static effect => effect.Where.Layers, static (effect, layers) => effect with { Where = new Coverage(layers) });
    private static readonly Property<Effect, Seq<Indexed<Motion>>> s_motions =
        Listed(nameof(Effect.Motions), static effect => effect.Motions, static (effect, motions) => effect with { Motions = motions });

    // --- [GROUPS]

    public override Seq<Group<Effect>> Read<T>(Effect<T> effect) {
        Seq<(Key Setting, string Name)> settings = effect.Kind.Mixes ? Motion.Settings(effect.State) : [];
        return [
            new Group<Effect>([
                .. Room.ToSeq().Bind(Offers),
                EffectRows.s_mix with { Shown = static held => held.Kind.Mixes && held.Kind.Main.IsSome },
                EffectRows.s_blend with { Shown = static held => held.Kind.Mixes },
                EffectRows.s_exposure with { Shown = static held => held.Kind.Exposure.IsSome }]) {
                Actions = Picks(effect, places: false),
            },
            .. Group.Derived<T>().Map(group => Animated(settings, group.Under<Effect>(
                static held => held is Effect<T> own ? Some(own.State) : None,
                static (held, state) => held is Effect<T> own ? own with { State = state } : held))),
            Placed(effect),
            Moved(settings)];
    }

    private static Seq<Row<Effect>> Offers(DarkroomState room) => [
        Row.Choose<Effect, Effect>("Steps", static held => held.Kind.Around(held, 5), static (_, step) => step) with {
            Arrangement = new Arrangement.Frames(),
            Face = (_, step) => new Item<Effect>(step.Kind.Name) {
                Value = step.Kind.Main.Map(EffectRows.Valued),
                Picture = Some<ItemPicture>(new ItemPicture.Live((room.Stack, step), size => RenderPicture.Of(room, room.Stack.Applied(new EffectEdit.Replace(step)), size))),
            },
        },
        Row.Choose<Effect, Look.Single>("Look", held => room.Looks.Fitting(held.Kind), static (held, look) => look.Effect.Replacing(held)) with {
            Face = static (_, look) => new Item<Look.Single>(look.Name),
        }];

    private Group<Effect> Placed(Effect effect)
        => new([
            .. Room.ToSeq().Map(Row<Effect> (room) => Row.Choose<Effect, (string Name, Coverage Place)>("Place", static _ => Coverage.Named, static (held, named) => held with { Where = named.Place }) with {
                Arrangement = new Arrangement.Frames(),
                Face = (_, named) => new Item<(string Name, Coverage Place)>(StateShape.Worded(named.Name)) {
                    Picture = Some<ItemPicture>(new ItemPicture.Live((room.Stack, effect.Id, named.Name), size => RenderPicture.Film(room, effect with { Where = named.Place }, size))),
                },
            }),
            new Items<Effect, Indexed<CoverageLayer>>(s_layers) {
                Added = Row.Change<Effect>("Add layer", static held => held with { Where = new Coverage(held.Where.Layers.Add(CoverageSource.Ramp.Default)) }),
                Face = (_, layer) => new Item<Indexed<CoverageLayer>>(StateShape.Worded(layer.Held.Source.GetType().Name)) {
                    Body = Opened(s_layer.Map(group => Room.Map(room => Owned(room, group)).IfNone(group))),
                },
            }]) {
            Name = nameof(Effect.Where),
            Folded = true,
            Shown = static held => held.Kind.Mixes,
            Actions = Picks(effect, places: true),
        };

    private static Group<Effect> Moved(Seq<(Key Setting, string Name)> settings)
        => new(new Items<Effect, Indexed<Motion>>(s_motions) {
            Ordered = false,
            Face = (_, motion) => new Item<Indexed<Motion>>(settings.Find(setting => setting.Setting == motion.Held.Setting).Map(static setting => setting.Name).IfNone(motion.Held.Setting.Identifier)) {
                Body = Opened(s_motion),
            },
        }) {
            Name = nameof(Effect.Motions),
            Folded = true,
            Shown = static held => !held.Motions.IsEmpty,
        };

    private Seq<Command<Effect>> Picks(Effect effect, bool places)
        => Room.ToSeq().Bind(room => PicturePicks.Of(room, toSeq(PickKind.Items).Filter(pick => pick.Places == places && pick.Fits(effect.Kind))));

    // --- [ROWS]

    private static Property<Effect, Seq<Indexed<T>>> Listed<T>(string name, Func<Effect, Seq<T>> read, Func<Effect, Seq<T>, Effect> write) where T : notnull
        => Property.Of(static (Seq<Indexed<T>> held) => held).Under<Effect>(
            effect => Some(read(effect).Map(static (item, at) => new Indexed<T>(at, item)).Strict()),
            (effect, items) => write(effect, items.Map(static item => item.Held).Strict())) with { Key = new Key.Named(name), Name = name };

    private static Seq<Group<Indexed<T>>> Opened<T>(Seq<Group<T>> groups) where T : notnull
        => groups.Map(static group => group.Under<Indexed<T>>(static item => Some(item.Held), static (item, held) => item with { Held = held }));

    private static Group<Effect> Animated(Seq<(Key Setting, string Name)> settings, Group<Effect> group)
        => group with {
            Rows = group.Rows.Map(Row<Effect> (row) => row switch {
                Field<Effect> field => field with {
                    Actions = settings.Filter(setting => setting.Setting == field.Property.Key).Map(static setting => (Command<Effect>)Row.Change<Effect>("Animate", held =>
                        held with { Motions = held.Motions.Add(new Motion(setting.Setting, MotionCurve.Wander.Default)) })),
                    Folded = field.Folded.Map(folded => Animated(settings, folded)),
                },
                Group<Effect> inner => Animated(settings, inner),
                Command<Effect> or Display<Effect> => row,
            }),
        };

    private static Group<TState> Owned<TState>(DarkroomState room, Group<TState> group) where TState : notnull
        => group with {
            Rows = group.Rows.Map(Row<TState> (row) => row switch {
                Items<TState, Guid> owners => owners with { Ordered = false, Face = (_, id) => new Item<Guid>(room.Named(id).IfNone(id.ToString())) },
                Group<TState> inner => Owned(room, inner),
                Field<TState> or Command<TState> or Display<TState> => row,
            }),
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class EffectRows {

    // --- [MEMBERS]

    private static readonly Property<DarkroomState, Seq<Effect>> s_held =
        Property.Of(static (DarkroomState room) => room.Stack.Effects, static (room, effects) => EffectChain.Validated(effects, room.Stack.Unread).Map(stack => room with { Stack = stack }));
    private static readonly Property<EffectChain, Seq<Effect>> s_chained =
        Property.Of(static (EffectChain chain) => chain.Effects, static (chain, effects) => EffectChain.Validated(effects, chain.Unread));
    private static readonly Field<Effect, bool> s_on = Row.Of(static (Effect held) => held.On);
    internal static readonly Field<Effect, float> s_mix = Row.Of(static (Effect held) => held.Mix);
    internal static readonly Field<Effect, BlendingMode> s_blend = Row.Of(static (Effect held) => held.Blend);
    internal static readonly Field<Effect, float> s_exposure = Row.Of(static (Effect held) => held.Exposure);

    // --- [GROUPS]

    public static Group<DarkroomState> Gallery { get; } = new(
        Row.Choose("Add effect", static (DarkroomState _) => EffectCatalog.Standard.Kinds, static (room, kind) =>
            room.Stack.Applied(new EffectEdit.Insert(kind.First with { Id = Guid.CreateVersion7() })).Map(stack => room with { Stack = stack, View = room.View with { Browser = false } })) with {
            Arrangement = new Arrangement.Gallery(),
            Face = static (room, kind) => new Item<EffectKind>(kind.Name) {
                Section = kind.Family.Caption,
                Icon = Icon.Embedded(typeof(EffectRows).Assembly, kind.Family.Caption).ToOption(),
                Picture = Some<ItemPicture>(new ItemPicture.Live((room.Stack, kind.Id), size => RenderPicture.Of(room, room.Stack.Applied(new EffectEdit.Insert(kind.First)), size))),
            },
        }) {
        Name = nameof(Gallery),
        On = Some(Row.Of(static (DarkroomState room) => room.View.Browser)),
        Folded = true,
    };

    public static Seq<Group<DarkroomState>> Groups { get; } = [
        .. toSeq(EffectStage.Items).Map(static stage => Stage(stage, s_held, Some<Field<DarkroomState>>(Row.Of(static (DarkroomState room) => room.View.Effect)), static room => Some(room))),
        Gallery,
        LookRows.Saved];

    public static Command<DarkroomState> Stand { get; } = Row.Run<DarkroomState>("Stand at render", static room => room.Picture.Approach(room.Document));

    public static Func<RhinoDoc, StateSource<EffectChain>, HostView.Section> Section { get; } = static (_, source) => new HostView.Section {
        Identity = typeof(DarkroomEffect),
        Presentation = new Presentation(nameof(Darkroom)),
        Children = [toSeq(EffectStage.Items).Map(static stage => Stage(stage, s_chained, None, static _ => None)).In(DarkroomPlugIn.Clock, _ => source)],
    };

    // --- [ROWS]

    internal static Field<Effect> Valued(Property<Effect> main) => main.Open(new MainField(main));

    private static Group<TState> Stage<TState>(EffectStage stage, Property<TState, Seq<Effect>> effects, Option<Field<TState>> selected, Func<TState, Option<DarkroomState>> room)
        where TState : notnull
        => new(new Items<TState, Effect>(effects) {
            Holds = (_, effect) => effect.Kind.Stage == stage,
            Selected = selected,
            Added = Some<Command<TState>>(Row.Choose<TState, EffectKind>("Add effect",
                _ => EffectCatalog.Standard.Kinds.Filter(kind => kind.Stage == stage),
                (state, kind) => effects.Read(state).ToFin(Fault.Of(DarkroomReason.Missing, stage))
                    .Bind(held => effects.Written(state, held.Add(kind.First with { Id = Guid.CreateVersion7() }))))),
            Face = (state, effect) => new Item<Effect>(effect.Kind.Name) {
                Icon = Icon.Embedded(typeof(EffectRows).Assembly, effect.Kind.Family.Caption).ToOption(),
                On = Some(s_on),
                Value = Some(effect.Kind.Main.Map(Valued).IfNone(s_mix)),
                Body = effect.Read(new EffectSettings(room(state))),
                Picture = room(state).Map(held => (ItemPicture)new ItemPicture.Live((held.Stack, effect), size => RenderPicture.Film(held, effect, size))),
                Actions = room(state).Map(held => Seq<Command<Effect>>(
                        Row.Run<Effect>("Duplicate", copied => StackEffect.Of<DarkroomEffect>(held.Document).Write(new Commit<EffectChain>("Duplicate", stack =>
                            stack.Applied(new EffectEdit.Insert(copied with { Id = Guid.CreateVersion7() }, Some(stack.Effects.TakeWhile(listed => listed.Id != copied.Id).Count + 1)))))),
                        Row.Run<Effect>("Save as look", named => LookRows.Named(held, Right<EffectChain, Effect>(named)))))
                    .IfNone([])
                    .Add(Row.Change<Effect>("Reset", static reset => reset.Kind.First with { Id = reset.Id })),
            },
        }) {
            Name = stage.Map(sceneLight: "Light", formation: "Image", display: "Display"),
            Shown = state => room(state).ForAll(static held => !held.View.Browser),
        };

    // --- [READERS]

    private sealed record MainField(Property<Effect> Main) : IShapeReader<Field<Effect>> {
        public Field<Effect> Read<T>() where T : notnull => new Field<Effect, T>((Property<Effect, T>)Main);
    }
}

internal static class LookRows {

    // --- [MEMBERS]

    private static readonly Seq<Group<Look>> s_named = [new(
        new Field<Look, string>(Property.Of(static (Look held) => held.Name, static (held, name) => held with { Name = name })),
        new Field<Look, LookPlace>(Property.Of(static (Look held) => held.Place, static (held, place) => held with { Place = place })))];

    // --- [ROWS]

    public static Offer<DarkroomState, Look> Apply { get; } =
        Row.Choose("Apply", static (DarkroomState room) => room.Looks.Looks, static (room, look) => look.On(room.Stack).Map(stack => room with { Stack = stack })) with {
            Arrangement = new Arrangement.Frames(),
            Face = static (room, look) => new Item<Look>(look.Name) {
                Section = look.Place.Map(included: "Included", document: "Document", library: "Library"),
                Picture = Some<ItemPicture>(new ItemPicture.Live((room.Stack, look), size => RenderPicture.Of(room, look.On(room.Stack), size))),
            },
        };

    public static Group<DarkroomState> Saved { get; } = new(new Items<DarkroomState, Look>(Property.Of(static (DarkroomState room) => room.Looks.Looks, static (room, looks) => room.Looks.Applied(Edited(room.Looks.Looks, looks)).Map(library => room with { Looks = library }))) {
        Holds = static (_, look) => look.Place != LookPlace.Included,
        Face = static (_, look) => new Item<Look>(look.Name) { Body = s_named },
    }) {
        Name = nameof(Saved),
        Folded = true,
    };

    public static Command<DarkroomState> Save { get; } = Row.Run<DarkroomState>("Save look", static room => Named(room, Left<EffectChain, Effect>(room.Stack)));

    public static IO<Unit> Named(DarkroomState room, Either<EffectChain, Effect> named)
        => from answer in DarkroomPanel.Asked(room.Document, new Question<Look>("Save look", named.Match(
               Left: static stack => (Look)new Look.Stack(Guid.CreateVersion7(), nameof(Look), LookPlace.Library, stack),
               Right: static effect => new Look.Single(Guid.CreateVersion7(), effect.Kind.Name, LookPlace.Library, effect)), s_named) {
            Accept = Some(nameof(Save)),
        })
           from saved in answer.Traverse(look => LookLibrary.Of(room.Document).Write(new Commit<LookLibrary>(nameof(Save), library => library.Applied(new LookEdit.Saved(look))))).As()
           select unit;

    // --- [EDITS]

    private static Seq<LookEdit> Edited(Seq<Look> held, Seq<Look> next)
        => held.Filter(prior => !next.Exists(look => look.Id == prior.Id)).Map(static prior => (LookEdit)new LookEdit.Deleted(prior.Id))
            + next.Bind(look => held.Find(prior => prior.Id == look.Id).Match(
                Some: prior => Seq<(bool Changed, LookEdit Edit)>(
                        (!string.Equals(prior.Name, look.Name, StringComparison.Ordinal), new LookEdit.Renamed(look.Id, look.Name)),
                        (prior.Place != look.Place, new LookEdit.Moved(look.Id, look.Place)))
                    .Filter(static row => row.Changed)
                    .Map(static row => row.Edit),
                None: () => Seq<LookEdit>(new LookEdit.Saved(look))));
}
