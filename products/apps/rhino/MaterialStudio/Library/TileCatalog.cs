using Rasm.Editing;
using Rasm.Materials;
using Rasm.Materials.Metal;
using Rasm.RhinoCommon.Documents.Host;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FoundTiles(Seq<MaterialTile> Tiles) {
    internal HashMap<Key, MaterialMatch> Matches { get; init; }
    internal Option<string> Note { get; init; }
}

internal sealed class TileCatalog {
    private sealed record Ranking(MaterialSearch Asked, Seq<Key> Offered, MaterialLooks Looks, Fin<(Seq<MaterialMatch> Bodies, Seq<MaterialMatch> Finishes)> Found);

    private readonly MaterialCatalog _materials;
    private readonly Atom<Option<Ranking>> _last = Atom(Option<Ranking>.None);

    private TileCatalog(MaterialCatalog materials) => _materials = materials;

    internal static IO<TileCatalog> Of(Seq<MaterialTile> own)
        => from library in MaterialLibrary.Default
           from materials in IO.lift(() => MaterialCatalog.Of(library, own.Map(static tile => new MaterialCandidate.Own(tile.Key.Identifier, tile.Name) {
               Terms = tile.Terms.Filter(static term => term.Length > 0).Strict(),
               Design = tile.Design.Bind(static read => read.ToOption()).Map(static design => design.To()),
           }).Strict()))
           select new TileCatalog(materials);

    // --- [SEARCH]

    internal Fin<FoundTiles> Find(MaterialSearch asked, Seq<MaterialTile> offered, MaterialLooks looks, Option<(Key Key, string Title, MaterialDesign Design)> held) {
        HashMap<Key, MaterialTile> tiles = toHashMap(offered.Map(static tile => (tile.Key, tile)));
        Seq<Key> keys = offered.Map(static tile => tile.Key).Strict();
        return _last.Swap(last => last.Filter(prior => prior.Asked == asked && ReferenceEquals(prior.Looks, looks) && prior.Offered == keys)
                || Some(new Ranking(asked, keys, looks, Ranked(asked, tiles, looks))))
            .Map(static last => last.Found).IfNone(static () => (Seq<MaterialMatch>(), Seq<MaterialMatch>()))
            .Map(found => {
                Seq<(MaterialTile Tile, MaterialMatch Match)> laid = found.Finishes.Choose(match => held.Bind(body => MaterialTile.Laid(body, match.Material)).Map(tile => (Tile: tile, Match: match))).Strict();
                return Shown(laid + found.Bodies.Filter(match => laid.IsEmpty || match.Missed.IsEmpty)
                        .Choose(match => tiles.Find(MaterialTile.KeyOf(match.Material)).Map(tile => (Tile: Answering(tile, match), Match: match))),
                    Conversions.Present(held.IsNone && !found.Finishes.IsEmpty, $"To lay \"{asked.Words}\" over a material, work on that material first."));
            });
    }

    private Fin<(Seq<MaterialMatch> Bodies, Seq<MaterialMatch> Finishes)> Ranked(MaterialSearch asked, HashMap<Key, MaterialTile> tiles, MaterialLooks looks)
        => from bodies in _materials.Find(asked, material => tiles.Find(MaterialTile.KeyOf(material)).Bind(looks.Find).Bind(static look => look.ToOption()),
               material => tiles.ContainsKey(MaterialTile.KeyOf(material)))
           from finishes in asked.Words.Length is 0 ? Seq<MaterialMatch>() : _materials.Find(asked, among: static material => MaterialTile.Laying(material).IsSome)
           select (bodies, finishes.Filter(static match => match.Missed.IsEmpty && match.Why.Exists(static clue => clue is MaterialClue.Told { Fact: MaterialFact.Name })).Strict());

    private static FoundTiles Shown(Seq<(MaterialTile Tile, MaterialMatch Match)> found, Option<string> loose) {
        Seq<(MaterialTile Tile, MaterialMatch Match)> rows = toSeq(found.DistinctBy(static row => row.Tile.Key)).Strict();
        Option<string> missed = rows.Head.Map(static row => row.Match.Missed).Filter(static words => !words.IsEmpty)
            .Map(static words => $"Nothing answers {string.Join(", ", words)}. These come closest.");
        return new(rows.Map(static row => row.Tile).Strict()) { Matches = toHashMap(rows.Map(static row => (row.Tile.Key, row.Match))), Note = loose || missed };
    }

    private static MaterialTile Answering(MaterialTile tile, MaterialMatch match)
        => match.Design.Map<MaterialTile>(text => new MaterialTile.Layered(tile.Key, tile.Name, tile.Source, (tile.Content, text),
            match.Why.Choose(static clue => clue is MaterialClue.Told { Fact: MaterialFact.Layer, Text: var layer } ? Some(layer) : None).Distinct().Strict(),
            () => MaterialDesign.From(text).Map(design => tile.Design.Bind(static read => read.ToOption()).Bind(static body => body.Origin).Map(design.At).IfNone(design)))).IfNone(tile);
}
