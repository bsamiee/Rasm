using System.Globalization;
using Darkroom.Interface.Filmstrips;
using Darkroom.Interface.Picture;
using Darkroom.Looks;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Grade;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia;
using Rasm.Storage.Digests;
using Rasm.Storage;

namespace Darkroom.Interface.Grading;

internal static class EffectGallery {
    public static Seq<Group<DarkroomState>> Groups { get; } = [
        new() {
            Content = static (snapshot, _, _, query) => snapshot.Targets.Head.ToSeq().Bind(room =>
                room.RenderingPreview ? RenderRows.Rendering(room, snapshot.Format.Culture) : query.Value.Match(
                    Some: text => Gallery(room, query, text, snapshot.Format.Culture),
                    None: static () => [])),
        },
    ];


    public static Fin<(EffectEdit.Insert Edit, EffectChain Stack)> Tried(EffectChain stack, EffectKind kind) => Trial(stack, kind.First);

    private static Fin<(EffectEdit.Insert Edit, EffectChain Stack)> Trial(EffectChain stack, Effect effect)
        => stack.TryInsert(effect, Enumerable.InfiniteSequence(0, 1)
            .Select(at => ContentKeys.Of(nameof(EffectEdit.Insert), hash => hash.Id(effect.Kind.Id).Integer(at)).Id));

    internal static Seq<EffectKind> Available(EffectChain stack)
        => stack.Effects.Exists(static effect => effect is Effect<ImageFormation>)
            ? EffectCatalog.Standard.Kinds.Filter(static kind => kind is not EffectKind<ImageFormation>)
            : EffectCatalog.Standard.Kinds;

    public static Fin<EffectChain> Inserted(EffectChain stack, EffectKind kind) => Tried(stack, kind).Map(static trial => trial.Stack);

    private static (Seq<Looks.Look.Stack> Looks, Seq<Looks.Look.Single> Presets, Seq<(EffectFamily Family, Seq<EffectKind> Members)> Families)
        Searched(DarkroomState room, string text, CultureInfo culture) {
        Search search = Search.Of(text.Trim());
        bool Matches(string term) => search.Terms.IsEmpty || search.Matches(term, culture);
        bool KindMatches(EffectKind kind) => kind.SearchTerms.Exists(Matches);
        Seq<EffectKind> available = Available(room.Stack).Strict();
        Seq<EffectKind> kinds = available.Filter(KindMatches).Strict();
        ILookup<EffectFamily, EffectKind> classified = kinds.ToLookup(static kind => kind.Family);
        Seq<(EffectFamily Family, Seq<EffectKind> Members)> families = toSeq(EffectFamily.Items).Filter(classified.Contains)
            .Map(family => (Family: family, Members: toSeq(classified[family]).Strict())).Strict();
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

    internal static IO<Unit> ApplyLook(DarkroomState room, Looks.Look.Stack look, CultureInfo culture)
        => LookLibrary.Apply(room.Document, look, DarkroomWords.AppliedLook(look.DisplayName(culture), culture))
            >> DarkroomState.Write(room.Document, static view => view with { ModelReference = None });

    internal static IO<Unit> Updated(DarkroomState room, LookEdit edit, CultureInfo culture)
        => LookStorage.Edit(room.Document, edit, DarkroomWords.Undo(edit, room.Looks, culture));

    private static IO<Unit> Add(DarkroomState room, Effect effect)
        => from added in Commits.Commit(room.Document, DarkroomWords.Write("Undo.Effect.Added", ("name", effect.Kind.Name)),
               from stack in EffectList.State<DarkroomEffect, EffectChain>(room.Document)
               from trial in IO.lift(Trial(stack, effect))
               from saved in StackEffect.Write<DarkroomEffect>(room.Document, trial.Stack)
               select trial.Edit.Effect.Id, echo: true)
           from revealed in DarkroomState.Write(room.Document, view => view with { Open = view.Open.Add(added.Value) })
           select revealed;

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
                        Note = EffectRows.MissingNote(EffectRows.MissingGuides(state, look.Needs.Guides), culture) || look.Description(culture),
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
            Option<string> missing = EffectRows.MissingNote(EffectRows.MissingGuides(state, effect), culture);
            return new Item<T>(name) {
                Terms = effect.Kind.SearchTerms,
                Note = missing || summary,
                Picture = state.Picture.Frame.Filter(_ => missing.IsNone).Map<ItemPicture>(frame =>
                    new ItemPicture.Live((frame, state.Picture.Revision, state.Stack, item, state.View.Spot), size =>
                        RenderPicture.GalleryTile(PictureCache.Of(state.Document), state, Trial(state.Stack, effect), size))),
            };
        }

        static Option<PicturePreview> TrialPreview(DarkroomState state, Effect effect)
            => Some(effect).Filter(held => state.Picture.Frame.IsSome && EffectRows.MissingGuides(state, held).IsEmpty)
                .Bind(held => Trial(state.Stack, held).ToOption()).Map<PicturePreview>(static trial => new PicturePreview.Chain(trial.Stack));
    }
}
