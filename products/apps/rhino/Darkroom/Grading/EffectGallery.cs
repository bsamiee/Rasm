using System.Globalization;
using Darkroom.Filmstrips;
using Darkroom.Looks;
using Darkroom.Pictures;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Interfaces;
using Rasm.Storage.Digests;
using SkiaSharp;

namespace Darkroom.Grading;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectGallery {
    public static Seq<Group<Workspace>> Groups { get; } = [
        new() {
            Content = static (snapshot, _, _, query) => snapshot.Targets.Head.ToSeq().Bind(workspace =>
                workspace.RenderingPreview ? RenderRows.Rendering(workspace, snapshot.Format.Culture) : query.Value.Match(
                    Some: text => Gallery(workspace, query, text, snapshot.Format.Culture),
                    None: static () => [])),
        },
    ];

    public static Fin<(EffectEdit.Insert Edit, EffectChain Stack)> Tried(EffectChain stack, EffectKind kind) => Trial(stack, kind.First);

    private static Fin<(EffectEdit.Insert Edit, EffectChain Stack)> Trial(EffectChain stack, Effect effect)
        => stack.TryInsert(effect, Enumerable.InfiniteSequence(0, 1)
            .Select(at => ContentKeys.Of(nameof(EffectEdit.Insert), hash => ContentKeys.Integer(ContentKeys.Id(hash, effect.Kind.Id), at)).Id));

    internal static Seq<EffectKind> Available(EffectChain stack)
        => stack.Effects.Exists(static effect => effect is Effect<ImageFormation>)
            ? EffectCatalog.Standard.Kinds.Filter(static kind => kind is not EffectKind<ImageFormation>)
            : EffectCatalog.Standard.Kinds;

    public static Fin<EffectChain> Inserted(EffectChain stack, EffectKind kind) => Tried(stack, kind).Map(static trial => trial.Stack);

    private static (Seq<Looks.Look.Stack> Looks, Seq<Looks.Look.Single> Presets, Seq<(EffectFamily Family, Seq<EffectKind> Members)> Families)
        Searched(Workspace workspace, string text, CultureInfo culture) {
        Search search = Search.Of(text.Trim());
        bool Matches(string term) => search.Terms.IsEmpty || search.Matches(term, culture);
        bool KindMatches(EffectKind kind) => kind.SearchTerms.Exists(Matches);
        Seq<EffectKind> available = Available(workspace.Stack).Strict();
        Seq<EffectKind> kinds = available.Filter(KindMatches).Strict();
        ILookup<EffectFamily, EffectKind> classified = kinds.ToLookup(static kind => kind.Family);
        Seq<(EffectFamily Family, Seq<EffectKind> Members)> families = toSeq(EffectFamily.Items).Filter(classified.Contains)
            .Map(family => (Family: family, Members: toSeq(classified[family]).Strict())).Strict();
        Seq<Looks.Look.Stack> looks = workspace.Looks.Stacks.Filter(look => Matches(look.DisplayName(culture)) || look.Description(culture).Exists(Matches)).Strict();
        HashSet<EffectKind> offered = toHashSet(available);
        Seq<Looks.Look.Single> presets = toSeq(workspace.Looks.Looks.OfType<Looks.Look.Single>())
            .Filter(look => offered.Contains(look.Effect.Kind) && (search.Terms.IsEmpty ? look.Place.Writable : Matches(look.Name) || KindMatches(look.Effect.Kind)))
            .Strict();
        return (looks, presets, families);
    }

    internal static IO<Unit> Submit(Workspace workspace, Bound<string> query, string text, CultureInfo culture)
        => Some(text).Filter(static phrase => !string.IsNullOrWhiteSpace(phrase)).Bind(phrase => {
            (Seq<Looks.Look.Stack> looks, Seq<Looks.Look.Single> presets, Seq<(EffectFamily Family, Seq<EffectKind> Members)> families) = Searched(workspace, phrase, culture);
            return looks.Head.Map(look => ApplyLook(workspace, look, culture))
                || families.Head.Bind(static family => family.Members.Head).Map(kind => Add(workspace, kind.First))
                || presets.Head.Map(look => ApplyPreset(workspace, look));
        }).Map(run => run >> CloseSearch(workspace, query)).IfNone(unitIO);

    private static IO<Unit> ApplyPreset(Workspace workspace, Looks.Look.Single look)
        => LookLibrary.Ready(workspace.Document, look) >> Add(workspace, look.Effect);

    internal static IO<Unit> ApplyLook(Workspace workspace, Looks.Look.Stack look, CultureInfo culture)
        => LookLibrary.Apply(workspace.Document, look, Wording.AppliedLook(look.DisplayName(culture), culture))
            >> Workspace.Write(workspace.Document, static view => view with { ModelReference = None });

    internal static IO<Unit> Updated(Workspace workspace, LookEdit edit, CultureInfo culture)
        => LookStorage.Edit(workspace.Document, edit, Wording.Undo(edit, workspace.Looks, culture));

    private static IO<Unit> Add(Workspace workspace, Effect effect)
        => Commits.Commit(workspace.Document, Wording.Write(LocalText.Culture, "Undo.Effect.Added", ("name", effect.Kind.Name)),
               from stack in EffectList.State<GradeEffect, EffectChain>(workspace.Document)
               from trial in IO.lift(Trial(stack, effect))
               from saved in StackEffect.Write<GradeEffect>(workspace.Document, trial.Stack)
               select trial.Edit.Effect.Id, echo: true).Bind(added => Workspace.Write(workspace.Document, view => view with { Open = view.Open.Add(added.Value) }));

    private static IO<Unit> CloseSearch(Workspace workspace, Bound<string> query)
        => query.Write(EditPhase.Cancel, "") >> Workspace.Write(workspace.Document, static view => view with { Preview = None });

    private static Seq<Row<Workspace>> Gallery(Workspace workspace, Bound<string> query, string text, CultureInfo culture) {
        (Seq<Looks.Look.Stack> looks, Seq<Looks.Look.Single> presets, Seq<(EffectFamily Family, Seq<EffectKind> Members)> families) = Searched(workspace, text, culture);
        HashMap<EffectKind, int> present = toHashMap(workspace.Stack.Effects.CountBy(static effect => effect.Kind).Select(static row => (row.Key, row.Value)));
        string renderLooks = Wording.Write(culture, "Strip.RenderLooks");
        return families.IsEmpty && looks.IsEmpty && presets.IsEmpty
            ? [Row.Show<Workspace>(nameof(Search), _ => new View.Text(Wording.Write(culture, "Refusal.Search.Empty", ("query", text)))) with {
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
                        .Map(count => Wording.Write(culture, "Picture.ExistingEffects", ("count", count)))),
                    [Row.Run<Workspace>(Wording.Write(culture, "Picture.FamilyLay", ("family", group.Family.Caption)), state =>
                        Workspace.Write(state.Document, view => (state with { View = view })
                            .Tooled(Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Family(group.Family))))).View) >> CloseSearch(state, query)) with {
                        Icon = Overlays.IconFor("Strip"),
                    }])),
                .. Cards(new Key.Named(nameof(Looks.Look.Single)), Wording.Write(culture, "Picture.EffectPresets"), presets, static look => look.Id,
                    static (state, look) => TrialPreview(state, look.Effect),
                    ApplyPreset,
                    (state, look) => Face(state, look, look.Name, look.Effect, Some(look.Effect.Kind.Name).Filter(name => !string.Equals(name, look.Name, StringComparison.Ordinal)))),
            ];

        Seq<Row<Workspace>> Cards<T>(Key key, string name, Seq<T> rows, Func<T, Guid> identity, Func<Workspace, T, Option<PicturePreview>> preview,
            Func<Workspace, T, IO<Unit>> apply, Func<Workspace, T, Item<T>> face, Seq<Command<Workspace>> actions = default) where T : notnull
            => rows.IsEmpty ? [] : [new Group<Workspace>(new Items<Workspace, T>(new(key, name, _ => Some(rows))) {
                Arrangement = PanelInterface.Gallery,
                Ordered = false, Removable = false,
                Identity = Some<Func<T, Key>>(item => PanelInterface.KeyOf(identity(item))),
                Hovered = Some<Func<Workspace, Option<T>, IO<Unit>>>((state, item) =>
                    Workspace.Write(state.Document, view => view with { Preview = item.Bind(held => preview(state, held)) })),
                Activated = Some<Func<Workspace, T, IO<Unit>>>((state, item) => apply(state, item) >> CloseSearch(state, query)),
                Face = face,
            }) { Name = name, Arrangement = PanelInterface.Gallery, Actions = actions }];

        Item<T> Face<T>(Workspace state, T item, string name, Effect effect, Option<string> summary) where T : notnull {
            Option<string> missing = EffectRows.MissingNote(EffectRows.MissingGuides(state, effect), culture);
            return new Item<T>(name) {
                Terms = effect.Kind.SearchTerms,
                Note = missing || summary,
                Picture = state.Picture.Frame.Filter(_ => missing.IsNone).Map<ItemPicture>(frame =>
                    new ItemPicture.Live((frame, state.Picture.Revision, state.Stack, item, state.View.Spot), size =>
                        RenderPicture.GalleryTile(PictureCache.Of(state.Document), state, Trial(state.Stack, effect), size))),
            };
        }

        static Option<PicturePreview> TrialPreview(Workspace state, Effect effect)
            => Some(effect).Filter(held => state.Picture.Frame.IsSome && EffectRows.MissingGuides(state, held).IsEmpty)
                .Bind(held => Trial(state.Stack, held).ToOption()).Map<PicturePreview>(static trial => new PicturePreview.Chain(trial.Stack));
    }
}
