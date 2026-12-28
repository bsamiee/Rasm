using Rasm.Editing;
using Rasm.Materials;
using Rasm.Materials.Metal;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class TileCatalog {
    private readonly MaterialCatalog _materials;
    private readonly Atom<Option<(MaterialSearch Asked, MaterialLooks Looks, Fin<Seq<MaterialMatch>> Matches)>> _last =
        Atom(Option<(MaterialSearch Asked, MaterialLooks Looks, Fin<Seq<MaterialMatch>> Matches)>.None);

    private TileCatalog(MaterialCatalog materials) => _materials = materials;

    internal static IO<TileCatalog> Of(Seq<MaterialTile> own)
        => from library in MaterialLibrary.Default
           from materials in IO.lift(() => MaterialCatalog.Of(library, own.Map(static tile => new MaterialCandidate.Own(tile.Key.Identifier, tile.Name) {
               Terms = tile.Terms.Filter(static term => term.Length > 0).Strict(),
               Design = tile.Design.Bind(static read => read.ToOption()).Map(static design => design.To()),
           }).Strict()))
           select new TileCatalog(materials);

    // --- [SEARCH]

    internal Fin<Seq<(MaterialTile Tile, MaterialMatch Match)>> Find(MaterialSearch asked, Seq<MaterialTile> offered, MaterialLooks looks) {
        HashMap<Key, MaterialTile> tiles = toHashMap(offered.Map(static tile => (tile.Key, tile)));
        return _last.Swap(held => held.Filter(last => last.Asked == asked && ReferenceEquals(last.Looks, looks))
                || Some((Asked: asked, Looks: looks, Matches: _materials.Find(asked, material => tiles.Find(MaterialTile.KeyOf(material)).Bind(looks.Find).Bind(static look => look.ToOption())))))
            .Map(static last => last.Matches).IfNone(static () => Seq<MaterialMatch>())
            .Map(matches => matches.Choose(match => tiles.Find(MaterialTile.KeyOf(match.Material)).Map(tile => (Tile: Answering(tile, match), Match: match))).Strict());
    }

    private static MaterialTile Answering(MaterialTile tile, MaterialMatch match)
        => match.Design.Map<MaterialTile>(text => new MaterialTile.Layered(tile, text, match.Why.Choose(static clue =>
            clue is MaterialClue.Told { Fact: MaterialFact.Layer, Text: var layer } ? Some(layer) : None).Distinct().Strict())).IfNone(tile);
}
