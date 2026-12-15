using Darkroom.Looks;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Media;
using Rhino;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record EffectSettings(Option<DarkroomState> Room) : EffectReader<Seq<Group<Effect>>> {
    public override Seq<Group<Effect>> Read<T>(Effect<T> effect)
        => Room.Map(room => new Group<Effect>(
                Row.Choose<Effect, Effect>("Steps", static held => held.Kind.Around(held, 5), static (_, step) => step) with {
                    Arrangement = new Arrangement.Frames(),
                    Face = (_, step) => new Item<Effect>(EffectRows.Named(step.Kind)) {
                        Value = step.Kind.Main.Map(EffectRows.Valued),
                        Picture = Some<ItemPicture>(new ItemPicture.Live((room.Stack, step), size => RenderPicture.Of(room, room.Stack.Applied(new EffectEdit.Replace(step)), size))),
                    },
                },
                Row.Choose<Effect, Look.Single>("Look", held => room.Looks.Fitting(held.Kind), static (held, look) => look.Effect with { Id = held.Id, On = held.On, Mix = held.Mix }) with {
                    Face = static (_, look) => new Item<Look.Single>(look.Name),
                },
                Row.Of(static (Effect held) => held.Mix) with { Shown = static held => held.Kind.Mixes && held.Kind.Main.IsSome }) {
            Actions = PicturePicks.Of(room, effect),
        }).ToSeq()
            + Group.Derived<T>().Map(static group => group.Under<Effect>(
                static held => held is Effect<T> own ? Some(own.State) : None,
                static (held, state) => held is Effect<T> own ? own with { State = state } : held));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class EffectRows {

    // --- [MEMBERS]

    private static readonly Property<DarkroomState, Seq<Effect>> s_held =
        Property.Of(static (DarkroomState room) => room.Stack.Effects, static (room, effects) => EffectChain.Validated(effects, room.Stack.Unread).Map(stack => room with { Stack = stack }));
    private static readonly Property<EffectChain, Seq<Effect>> s_chained =
        Property.Of(static (EffectChain chain) => chain.Effects, static (chain, effects) => EffectChain.Validated(effects, chain.Unread));
    private static readonly Field<Effect, bool> s_on = Row.Of(static (Effect held) => held.On);
    private static readonly Field<Effect, float> s_mix = Row.Of(static (Effect held) => held.Mix);

    // --- [GROUPS]

    public static Group<DarkroomState> Gallery { get; } = new(
        Row.Choose("Add effect", static (DarkroomState _) => EffectCatalog.Standard.Kinds, static (room, kind) =>
            room.Stack.Applied(new EffectEdit.Insert(kind.First with { Id = Guid.CreateVersion7() })).Map(stack => room with { Stack = stack, View = room.View with { Browser = false } })) with {
            Arrangement = new Arrangement.Gallery(),
            Face = static (room, kind) => new Item<EffectKind>(Named(kind)) {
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
        Children = [toSeq(EffectStage.Items).Map(static stage => Stage(stage, s_chained, None, static _ => None)).In(_ => source)],
    };

    // --- [ROWS]

    internal static string Named(EffectKind kind) => StateShape.Worded(kind.Preset.IfNone(() => kind.StateType.Name));

    internal static Field<Effect> Valued(Property<Effect> main) => StateShape.Of(main.GetType().GenericTypeArguments[1]).Read(new MainField(main));

    private static Group<TState> Stage<TState>(EffectStage stage, Property<TState, Seq<Effect>> effects, Option<Field<TState>> selected, Func<TState, Option<DarkroomState>> room)
        where TState : notnull
        => new(new Items<TState, Effect>(effects) {
            Holds = (_, effect) => effect.Kind.Stage == stage,
            Selected = selected,
            Added = Some<Command<TState>>(Row.Choose<TState, EffectKind>("Add effect",
                _ => EffectCatalog.Standard.Kinds.Filter(kind => kind.Stage == stage),
                (state, kind) => effects.Read(state).ToFin(Fault.Of(DarkroomReason.Missing, stage))
                    .Bind(held => effects.Write.ToFin(Fault.Of(DarkroomReason.Missing, stage)).Bind(write => write(state, held.Add(kind.First with { Id = Guid.CreateVersion7() })))))),
            Face = (state, effect) => new Item<Effect>(Named(effect.Kind)) {
                Icon = Icon.Embedded(typeof(EffectRows).Assembly, effect.Kind.Family.Caption).ToOption(),
                On = Some(s_on),
                Value = Some(effect.Kind.Main.Map(Valued).IfNone(s_mix)),
                Body = effect.Read(new EffectSettings(room(state))),
                Picture = room(state).Map(held => (ItemPicture)new ItemPicture.Live((held.Stack, effect), size => RenderPicture.Film(held, effect, size))),
                Actions = room(state).Map(held => Seq<Command<Effect>>(
                        Row.Run<Effect>("Duplicate", copied => FinSucc(DarkroomEffect.Of(held.Document).Write(new Commit<EffectChain>("Duplicate", stack =>
                            stack.Applied(new EffectEdit.Insert(copied with { Id = Guid.CreateVersion7() }, Some(stack.Effects.TakeWhile(listed => listed.Id != copied.Id).Count + 1))))))),
                        Row.Run<Effect>("Save as look", named => FinSucc(LookRows.Named(held, Right<EffectChain, Effect>(named))))))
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

    private static readonly Property<DarkroomState, Seq<Look>> s_saved =
        Property.Of(static (DarkroomState room) => room.Looks.Looks, static (room, looks) => room.Looks.Applied(Edited(room.Looks.Looks, looks)).Map(library => room with { Looks = library }));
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

    public static Group<DarkroomState> Saved { get; } = new(new Items<DarkroomState, Look>(s_saved) {
        Holds = static (_, look) => look.Place != LookPlace.Included,
        Face = static (_, look) => new Item<Look>(look.Name) { Body = s_named },
    }) {
        Name = nameof(Saved),
        Folded = true,
    };

    public static Command<DarkroomState> Save { get; } = Row.Run<DarkroomState>("Save look", static room => FinSucc(Named(room, Left<EffectChain, Effect>(room.Stack))));

    public static IO<Unit> Named(DarkroomState room, Either<EffectChain, Effect> named)
        => from answer in DarkroomPanel.Asked(room.Document, new Question<Look>("Save look", named.Match(
               Left: static stack => (Look)new Look.Stack(Guid.CreateVersion7(), nameof(Look), LookPlace.Library, stack),
               Right: static effect => new Look.Single(Guid.CreateVersion7(), EffectRows.Named(effect.Kind), LookPlace.Library, effect)), s_named) {
            Accept = Some(nameof(Save)),
        })
           from saved in answer.Traverse(look => LookLibrary.Of(room.Document).Write(new Commit<LookLibrary>(nameof(Save), library => library.Applied(new LookEdit.Saved(look))))).As()
           select unit;

    // --- [EDITS]

    private static Seq<LookEdit> Edited(Seq<Look> held, Seq<Look> next)
        => held.Filter(prior => !next.Exists(look => look.Id == prior.Id)).Map(static prior => (LookEdit)new LookEdit.Deleted(prior.Id))
            + next.Bind(look => held.Find(prior => prior.Id == look.Id).Match(
                Some: prior => Seq<(bool Changed, LookEdit Edit)>(
                        (prior.Name != look.Name, new LookEdit.Renamed(look.Id, look.Name)),
                        (prior.Place != look.Place, new LookEdit.Moved(look.Id, look.Place)))
                    .Filter(static row => row.Changed)
                    .Map(static row => row.Edit),
                None: () => Seq<LookEdit>(new LookEdit.Saved(look))));
}
