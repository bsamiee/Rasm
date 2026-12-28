using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialListingTests {
    private static readonly MaterialListing s_wall = MaterialListing.Read("""
        { "records": [
            { "name": "wall", "title": "Wall", "size": 40, "role": "substance", "subject": "pattern", "parameters": [
                { "path": "color", "title": "Color", "kind": "color", "offset": 0, "scalar": "float32", "lanes": 3, "unit": 0, "code": "1", "later": 1 },
                { "path": "corners", "title": "Corner", "kind": "part", "offset": 12, "part": "corner", "count": 2, "stride": 12 }] },
            { "name": "corner", "title": "Corner", "size": 12, "parameters": [
                { "path": "kind", "title": "Kind", "kind": "choice", "offset": 0, "scalar": "uint32", "lanes": 1, "enumeration": "corner_kind", "cases": [{ "name": "cut", "title": "Cut", "value": 1 }] },
                { "path": "reach", "title": "Reach", "kind": "number", "offset": 4, "scalar": "float32", "lanes": 2, "unit": 1, "code": "m", "subject": "joints" }] }
        ], "later": {} }
        """u8);

    public static TheoryData<int, int, string, string> Places
        => new() {
            { 0, 12, "color", "Color" },
            { 8, 4, "color[2]", "Color" },
            { 24, 4, "corners[1].kind", "Corner 2 kind" },
            { 32, 4, "corners[1].reach[1]", "Corner 2 reach" },
        };

    [Theory]
    [MemberData(nameof(Places))]
    public void AnOffsetAndAPathLeadToTheSameMember(int offset, int size, string path, string title) {
        MaterialRecord wall = s_wall.Record("wall").IfNone(static () => throw new InvalidOperationException());

        MaterialPlace reached = s_wall.Place(wall, offset, size).IfNone(static () => throw new InvalidOperationException());

        Assert.Equal((path, title), (reached.Path, reached.Title));
        Assert.Equal(Some(reached), s_wall.Place(wall, path));
    }

    [Fact]
    public void AFinishHasTheColorsItBringsAndABodyAndAChainAllOfTheirsWithAPictureOfARealSize() {
        MaterialListing listing = MaterialListing.Read("""
            { "records": [
                { "name": "paint", "title": "Paint", "size": 4, "role": "finish", "presets": [{ "name": "limewash", "title": "Limewash" }, { "name": "varnish", "title": "Varnish" }] },
                { "name": "slab", "title": "Slab", "size": 4, "role": "substance", "presets": [{ "name": "gray", "title": "Gray" }, { "name": "unseen", "title": "Unseen" }] }],
              "chains": { "patina": { "title": "Patina", "role": "substance", "stages": [] } } }
            """u8, """
            { "ground": [0.125, 0.125, 0.125], "stages": {
                "paint": {
                    "limewash": { "appearance": { "colors": [0.9, 0, 0, 0.75, 0.5, 0, 0, 0.25], "octaves": [], "finest": 1, "width": 1 }, "picture": "limewash.webp", "extent": [1, 1] },
                    "varnish": { "appearance": { "colors": [0.49, 0, 0, 1], "octaves": [], "finest": 1, "width": 1 }, "picture": "varnish.webp", "extent": [1, 1] } },
                "slab": { "gray": { "appearance": { "colors": [0.5, 0, 0, 1], "octaves": [], "finest": 1, "width": 1 }, "picture": "gray.webp", "extent": [0.92, 0.6] } },
                "gone": {} },
              "chains": { "patina": { "appearance": { "colors": [0.5, 0, 0, 1], "octaves": [], "finest": 1, "width": 1 }, "picture": "patina.webp", "extent": [0.2, 0.2] } } }
            """u8);

        Assert.Equal([("limewash", 0.9f, 1f), ("gray", 0.5f, 1f)], listing.Records.Bind(static record => record.Presets)
            .Bind(static preset => preset.Appearance.ToSeq().Bind(static look => look.Palette.Colors).Map(color => (preset.Name, float.Round(color.Oklab.X, 3), color.Share))));
        Assert.Equal([Some("limewash.webp"), Some("varnish.webp"), Some("gray.webp"), None], listing.Records.Bind(static record => record.Presets).Map(static preset => preset.Picture.Map(static picture => picture.File)));
        Assert.Equal(Some(new MaterialPicture("gray.webp", UnitsNet.Length.FromMeters(0.92), UnitsNet.Length.FromMeters(0.6))), listing.Records[1].Presets[0].Picture);
        Assert.Equal((Some("patina.webp"), true), (listing.Chains["patina"].Picture.Map(static picture => picture.File), listing.Chains["patina"].Appearance.IsSome));
    }

    [Fact]
    public void EveryValueEveryPresetStatesHasAPlaceInItsRecord()
        => Assert.Empty(MaterialListing.Current.Records.Bind(static record => record.Presets.Bind(preset => toSeq(preset.Values.Keys)
            .Filter(path => MaterialListing.Current.Place(record, path).IsNone).Map(path => $"{record.Name}/{preset.Name}: {path}"))));

    [Fact]
    public void ABoundRecordHoldsTheNumbersItsListingStatesInTheFieldsOfThoseNames() {
        material_texture film = MaterialPresets.material_texture_soap_film;
        MaterialPreset stated = MaterialListing.Current.Record(nameof(material_texture)).Bind(static record => record.Preset(MaterialPresets.material_texture_soap_film.Name))
            .IfNone(static () => throw new InvalidOperationException());

        Assert.Equal([film.roughness, film.ior, film.film, film.film_ior], Seq("roughness", "ior", "film", "film_ior").Map(path => (float)stated.Values[path][0]));
    }
}
