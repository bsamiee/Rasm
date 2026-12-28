using Rasm.Editing;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class MaterialLooks(HashMap<object, Option<Fin<Appearance>>> measured) {
    private const int Batch = 16;
    private static readonly Ref<HashMap<object, Option<Fin<Appearance>>>> s_measured = Ref(HashMap<object, Option<Fin<Appearance>>>());

    internal static IO<MaterialLooks> Read => s_measured.ValueIO.Map(static held => new MaterialLooks(held));

    internal static HostEvent<Unit> Changed => HostEvent.Of(s_measured).Signal();

    internal Option<Fin<Appearance>> Find(MaterialTile tile) => measured.Find(tile.Content).Bind(identity);

    // --- [MEASURING]

    internal static IO<Unit> Know(Seq<(object Content, Appearance Look)> looks)
        => s_measured.Exchange(held => looks.Fold(held, static (rows, row) => rows.AddOrUpdate(row.Content, Some(Fin.Succ(row.Look))))).Map(static _ => unit);

    internal static IO<Unit> Measure(RhinoDoc doc, Seq<MaterialTile> shown) {
        Seq<MaterialTile> tiles = shown.Filter(static tile => tile.Given.IsNone).Strict();
        return from prior in s_measured.Exchange(held => tiles.Fold(held, static (rows, tile) => rows.TryAdd(tile.Content, None)))
               let missing = toSeq(tiles.Filter(tile => !prior.ContainsKey(tile.Content)).DistinctBy(static tile => tile.Content)).Strict()
               from started in when(!missing.IsEmpty, IO.lift(() => ignore(Session.StartAsync(Measured(missing))))).As()
               select unit;

        IO<Unit> Measured(Seq<MaterialTile> missing)
            => toSeq(missing.Chunk(Batch)).IterM(batch => toSeq(batch).MapM(One)
                    .Bind(rows => s_measured.Exchange(held => rows.Fold(held, static (kept, row) => kept.AddOrUpdate(row.Content, Some(row.Look))))).Map(static _ => unit))
                .Ensuring(s_measured.Exchange(held => missing.Fold(held, static (rows, tile) =>
                    rows.Find(tile.Content).Exists(static look => look.IsNone) ? rows.Remove(tile.Content) : rows)).Map(static _ => unit));

        IO<(object Content, Fin<Appearance> Look)> One(MaterialTile tile)
            => (tile.Look(doc).Map(static look => Fin.Succ(look)) | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<Appearance>(error))))
                .Map(look => (tile.Content, Look: look));
    }
}

internal sealed record MaterialQuery {
    internal static MaterialQuery Everything { get; } = new();

    public Option<PhotoRegion> Photo { get; init; }
    public Option<Appearance> Seen { get; init; }
    public Option<Palette> Colors { get; init; }
    public AppearanceSearch Likeness { get; init; } = AppearanceSearch.Default;

    internal bool IsVisual => Photo.IsSome || Colors.IsSome;

    internal Option<Appearance> Look(Option<Photo> opened)
        => Photo.Bind(region => opened.Filter(photo => photo.File == region.File).Match(Some: photo => photo.Look(region).ToOption(), None: () => Seen))
            .Map(look => Colors.Map(colors => look with { Palette = colors }).IfNone(look)) || (Photo.IsNone ? Colors.Map(Appearance.Of) : None);

    // --- [CHOICES]

    internal MaterialQuery By(Option<FilePath> photo) => this with { Photo = photo.Map(static file => new PhotoRegion(file)), Seen = None };

    internal Fin<MaterialQuery> With(Palette colors) => With(Colors.ToSeq().Bind(static held => held.Colors) + colors.Colors);

    internal Fin<MaterialQuery> With(Seq<PaletteColor> mix)
        => mix.IsEmpty switch {
            true => this with { Colors = None },
            false => Palette.Of(mix.Map(static color => (color.Color, (double)color.Share))).Map(palette => this with { Colors = Some(palette) }),
        };
}

internal sealed record FoundTiles(Seq<MaterialTile> Tiles) {
    internal HashMap<Key, MaterialMatch> Matches { get; init; }
    internal Option<string> Note { get; init; }
}

internal sealed class TileCatalog {
    private sealed record Ranking(MaterialSearch Asked, MaterialLooks Looks, Option<HashSet<Guid>> Worn, Fin<(Seq<MaterialMatch> Bodies, Seq<MaterialMatch> Finishes)> Found);

    private readonly MaterialCatalog _materials;
    private readonly HashMap<Key, MaterialTile> _tiles;
    private readonly Atom<Option<Ranking>> _last = Atom(Option<Ranking>.None);

    private TileCatalog(MaterialCatalog materials, Seq<MaterialTile> own) => (_materials, _tiles) = (materials, toHashMap((own + MaterialTile.Stock).Map(static tile => (tile.Key, tile))));

    internal static IO<TileCatalog> Of(Seq<MaterialTile> own)
        => from library in MaterialLibrary.Default
           from materials in IO.lift(() => MaterialCatalog.Of(library, own.Map(static tile => new MaterialCandidate.Own(tile.Key.Identifier, tile.Name) {
               Terms = tile.Terms.Filter(static term => term.Length > 0).Strict(),
               Design = tile.Design.ToOption().Map(static design => design.To()),
           }).Strict()))
           select new TileCatalog(materials, own);

    private Option<MaterialTile> Tile(MaterialCandidate material) => _tiles.Find(MaterialTile.KeyOf(material));

    // --- [SEARCH]

    internal Fin<FoundTiles> Find(MaterialSearch asked, MaterialLooks looks, Option<HashSet<Guid>> worn, Option<(Key Key, string Title, MaterialDesign Design)> held)
        => _last.Swap(last => last.Filter(prior => prior.Asked == asked && ReferenceEquals(prior.Looks, looks) && prior.Worn == worn) || Some(new Ranking(asked, looks, worn, Ranked(asked, looks, worn))))
            .Map(static last => last.Found).IfNone(static () => (Seq<MaterialMatch>(), Seq<MaterialMatch>()))
            .Map(found => {
                Seq<(MaterialTile Tile, MaterialMatch Match)> laid = held.ToSeq().Bind(body => found.Finishes.Choose(match => Over(body, match.Material).Map(tile => (Tile: tile, Match: match)))).Strict();
                return Shown(laid + found.Bodies.Filter(match => match.Missed.IsEmpty || !laid.Exists(static row => row.Match.Missed.IsEmpty))
                        .Choose(match => Tile(match.Material).Map(tile => (Tile: Answering(tile, match), Match: match))),
                    Conversions.Present(held.IsNone && !found.Finishes.IsEmpty, $"To lay \"{asked.Words}\" over a material, work on that material first."));
            });

    private Fin<(Seq<MaterialMatch> Bodies, Seq<MaterialMatch> Finishes)> Ranked(MaterialSearch asked, MaterialLooks looks, Option<HashSet<Guid>> worn)
        => from bodies in _materials.Find(asked, material => Tile(material).Bind(looks.Find).Bind(static look => look.ToOption()), material => Tile(material).Exists(tile => tile.IsAmong(worn)))
           from finishes in asked.Words.Length is 0 ? Seq<MaterialMatch>() : _materials.Find(asked, among: static material => Stages(material).IsSome)
           select (bodies, finishes.Filter(match => Named(match) switch {
               [] => false,
               var named => match.Missed.IsEmpty || !bodies.Exists(body => named.ForAll(word => Answers(body, word))),
           }).Strict());

    private static Seq<string> Named(MaterialMatch match)
        => match.Why.Filter(static clue => clue is MaterialClue.Told { Fact: MaterialFact.Name }).Bind(static clue => clue.Words).Strict();

    private static bool Answers(MaterialMatch body, string word)
        => body.Why.Exists(clue => clue is MaterialClue.Told { Fact: MaterialFact.Name or MaterialFact.Look or MaterialFact.Layer }
            && clue.Words.Exists(held => string.Equals(held, word, StringComparison.Ordinal)));

    // --- [LAYERS]

    private static Option<StageList> Stages(MaterialCandidate material)
        => material.Role.Bind(static role => role switch {
            material_role.finish => Some(StageList.Formed),
            material_role.wear => Some(StageList.Weathered),
            material_role.part or material_role.substance or material_role.join or material_role.field => None,
        });

    private static Option<MaterialTile> Over((Key Key, string Title, MaterialDesign Design) body, MaterialCandidate finish)
        => Stages(finish).Map(list => MaterialTile.Laid(body.Key, body.Title, "On the material in hand", (body.Design, MaterialTile.KeyOf(finish)), [finish.Title],
            () => finish.Open().Bind(part => body.Design.Edit(MaterialEdit.Lay(part, list)))));

    private static MaterialTile Answering(MaterialTile tile, MaterialMatch match)
        => match.Design.Map(text => MaterialTile.Laid(tile.Key, tile.Name, tile.Source, (tile.Content, text),
            match.Why.Choose(static clue => clue is MaterialClue.Told { Fact: MaterialFact.Layer, Text: var layer } ? Some(layer) : None).Distinct().Strict(),
            () => MaterialDesign.From(text).Map(design => tile.Design.ToOption().Bind(static body => body.Origin).Map(design.At).IfNone(design)))).IfNone(tile);

    // --- [WORDING]

    private static FoundTiles Shown(Seq<(MaterialTile Tile, MaterialMatch Match)> found, Option<string> loose) {
        Seq<(MaterialTile Tile, MaterialMatch Match)> rows = toSeq(found.DistinctBy(static row => row.Tile.Key)).Strict();
        Option<string> missed = rows.Head.Filter(_ => rows.ForAll(static row => !row.Match.Missed.IsEmpty))
            .Map(first => first.Match.Missed.Filter(word => rows.ForAll(row => row.Match.Missed.Exists(left => string.Equals(left, word, StringComparison.Ordinal)))).Strict())
            .Map(static words => words.IsEmpty ? "No material answers all of these words. These come closest." : $"Nothing answers {string.Join(", ", words)}. These come closest.");
        return new(rows.Map(static row => row.Tile).Strict()) { Matches = toHashMap(rows.Map(static row => (row.Tile.Key, row.Match))), Note = loose || missed };
    }
}
