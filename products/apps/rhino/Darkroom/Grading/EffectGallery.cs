using System.Globalization;
using Darkroom.Filmstrips;
using Darkroom.Looks;
using Darkroom.Pictures;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using SkiaSharp;

namespace Darkroom.Grading;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectGallery {
    private sealed record Found(Seq<Looks.Look.Stack> Looks, Seq<(EffectFamily Family, Seq<EffectKind> Kinds)> Families, Seq<Looks.Look.Single> Presets) {
        internal static Found By(string text, Workspace workspace, CultureInfo culture) {
            Search search = Search.Of(text);
            HashSet<EffectKind> offered = toHashSet(Available(workspace.Stack));
            ILookup<EffectFamily, EffectKind> kinds = EffectCatalog.Standard.Kinds.Filter(kind => offered.Contains(kind) && search.Matches(kind.SearchTerms, culture))
                .ToLookup(static kind => kind.Family);
            return new(
                workspace.Looks.Stacks.Filter(look => search.Matches(look.DisplayName(culture).Cons(look.Description(culture).ToSeq()), culture)).Strict(),
                toSeq(EffectFamily.Items).Filter(kinds.Contains).Map(family => (Family: family, Kinds: toSeq(kinds[family]).Strict())).Strict(),
                toSeq(workspace.Looks.Looks.OfType<Looks.Look.Single>()).Filter(look => offered.Contains(look.Effect.Kind)
                    && (search.Terms.IsEmpty ? look.Location.IsSome : search.Matches(look.Name.Cons(look.Effect.Kind.SearchTerms), culture))).Strict());
        }
    }

    public static Seq<Group<Workspace>> Groups { get; } = [
        new() {
            Content = static (snapshot, query) => snapshot.Targets.Head.ToSeq().Bind(workspace =>
                workspace.RenderingPreview ? RenderRows.Rendering(workspace, snapshot.Format.Culture) : query.Value.Match(
                    Some: text => Gallery(workspace, query, text, snapshot.Format.Culture),
                    None: static () => [])),
        },
    ];

    internal static Seq<EffectKind> Available(EffectChain stack)
        => stack.Effects.Exists(static effect => effect is Effect<ImageFormation>)
            ? EffectCatalog.Standard.Kinds.Filter(static kind => kind is not EffectKind<ImageFormation>)
            : EffectCatalog.Standard.Kinds;

    internal static IO<Unit> Submit(Workspace workspace, Bound<string> query, string text, CultureInfo culture)
        => Some(text).Filter(static phrase => !string.IsNullOrWhiteSpace(phrase)).Map(phrase => Found.By(phrase, workspace, culture)).Bind(found =>
            found.Looks.Head.Map(look => ApplyLook(workspace, look))
                || found.Families.Head.Bind(static family => family.Kinds.Head).Map(kind => Add(workspace, kind.First))
                || found.Presets.Head.Map(look => ApplyPreset(workspace, look)))
            .Map(run => run >> CloseSearch(workspace, query)).IfNone(unitIO);

    private static IO<Unit> ApplyPreset(Workspace workspace, Looks.Look.Single look)
        => LookLibrary.Ready(workspace.Document, look.Effect.Needs) >> Add(workspace, look.Effect);

    internal static IO<Unit> ApplyLook(Workspace workspace, Looks.Look.Stack look, bool everyView = false)
        => LookLibrary.Apply(workspace.Document, look, everyView: everyView)
            >> Workspace.Write(workspace.Document, static view => view with { ModelReference = None });

    private static IO<Unit> Add(Workspace workspace, Effect effect)
        => IO.lift(workspace.Stack.TryInsert(effect)).Bind(trial => workspace.Apply(trial.Edit)
            >> Workspace.Write(workspace.Document, view => view with { Open = view.Open.Add(trial.Edit.Effect.Id) }));

    private static IO<Unit> CloseSearch(Workspace workspace, Bound<string> query)
        => query.Write(EditPhase.Cancel, "") >> Workspace.Write(workspace.Document, static view => view with { Preview = None });

    private static Seq<Row<Workspace>> Gallery(Workspace workspace, Bound<string> query, string text, CultureInfo culture) {
        Found found = Found.By(text, workspace, culture);
        HashMap<EffectKind, int> present = toHashMap(workspace.Stack.Effects.CountBy(static effect => effect.Kind).Select(static row => (row.Key, row.Value)));
        return found is { Looks.IsEmpty: true, Families.IsEmpty: true, Presets.IsEmpty: true }
            ? [Row.Show<Workspace>(nameof(Search), _ => new View.Text(Wording.Write(culture, "Refusal.Search.Empty", ("query", text)))) with {
                Terms = [text],
            }]
            : [
                .. Cards(new Key.Named(nameof(Looks.Look.Stack)), Wording.Write(culture, "Strip.RenderLooks"), found.Looks, static look => PanelInterface.KeyOf(look.Id),
                    static (state, look) => state.Picture.Frame.Bind(frame => LookLibrary.ForFrame(look, state.Stack, frame).ToOption())
                        .Map<PicturePreview>(static stack => new PicturePreview.Chain(stack)),
                    static (state, look) => ApplyLook(state, look),
                    (state, look) => new Item<Looks.Look.Stack>(look.DisplayName(culture)) {
                        Note = EffectRows.MissingNote(EffectRows.MissingGuides(state, look.Effects.Needs.Guides), culture) || look.Description(culture),
                    }.Styled(picture: state.Picture.Frame.Map<ItemPicture>(frame => {
                        Fin<EffectChain> grade = LookLibrary.ForFrame(look, state.Stack, frame);
                        return new ItemPicture.Live((frame, state.Picture.Revision, grade), size =>
                            from bounds in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                            let extent = frame.Extent.Fitted(bounds)
                            from image in RenderPicture.Frame(state, grade, new SKSizeI(extent.Width, extent.Height))
                            select image);
                    }))),
                .. found.Families.Bind(group => Cards<EffectKind>(new Key.Named(group.Family.Caption), group.Family.Caption, group.Kinds,
                    static kind => new Key.Named(kind.Key), static (state, kind) => TrialPreview(state, kind.First),
                    (state, kind) => Add(state, kind.First),
                    (state, kind) => Face(state, kind, kind.Name, kind.First, present.Find(kind)
                        .Map(count => Wording.Write(culture, "Picture.ExistingEffects", ("count", count)))),
                    [Row.Run<Workspace>(Wording.Write(culture, "Picture.FamilyLay", ("family", group.Family.Caption)), state =>
                        TestStrip.Open(state, new StripSource.Family(group.Family)) >> CloseSearch(state, query)).Styled(icon: Overlays.IconFor("Strip"))])),
                .. Cards(new Key.Named(nameof(Looks.Look.Single)), Wording.Write(culture, "Picture.EffectPresets"), found.Presets, static look => PanelInterface.KeyOf(look.Id),
                    static (state, look) => TrialPreview(state, look.Effect),
                    ApplyPreset,
                    (state, look) => Face(state, look, look.Name, look.Effect, Some(look.Effect.Kind.Name).Filter(name => !string.Equals(name, look.Name, StringComparison.Ordinal)))),
            ];

        Seq<Row<Workspace>> Cards<T>(Key key, string name, Seq<T> rows, Func<T, Key> identity, Func<Workspace, T, Option<PicturePreview>> preview,
            Func<Workspace, T, IO<Unit>> apply, Func<Workspace, T, Item<T>> face, Seq<Command<Workspace>> actions = default) where T : notnull
            => rows.IsEmpty ? [] : [new Group<Workspace>(new Items<Workspace, T>(new(key, name, _ => Some(rows))) {
                Ordered = false, Removable = false,
                Identity = Some(identity),
                Hovered = Some<Func<Workspace, Option<T>, IO<Unit>>>((state, item) =>
                    Workspace.Write(state.Document, view => view with { Preview = item.Bind(held => preview(state, held)) })),
                Activated = Some<Func<Workspace, T, IO<Unit>>>((state, item) => apply(state, item) >> CloseSearch(state, query)),
                Face = face,
            }.Styled(arrangement: PanelInterface.Gallery)) { Name = name, Actions = actions }.Styled(arrangement: PanelInterface.Gallery)];

        Item<T> Face<T>(Workspace state, T item, string name, Effect effect, Option<string> summary) where T : notnull {
            Option<string> missing = EffectRows.MissingNote(EffectRows.MissingGuides(state, effect), culture);
            return new Item<T>(name) {
                Terms = effect.Kind.SearchTerms,
                Note = missing || summary,
            }.Styled(picture: state.Picture.Frame.Filter(_ => missing.IsNone).Map<ItemPicture>(frame =>
                new ItemPicture.Live((frame, state.Picture.Revision, state.Stack, item, state.View.Spot), size =>
                    IO.lift(state.Stack.TryInsert(effect)).Bind(trial => RenderPicture.Proof(state, trial.Stack, trial.Edit.Effect, size,
                        PixelExtent.Validated(size.Width, size.Height).ToOption())))));
        }

        static Option<PicturePreview> TrialPreview(Workspace state, Effect effect)
            => Some(effect).Filter(held => state.Picture.Frame.IsSome && EffectRows.MissingGuides(state, held).IsEmpty)
                .Bind(held => state.Stack.TryInsert(held).ToOption()).Map<PicturePreview>(static trial => new PicturePreview.Chain(trial.Stack));
    }
}
