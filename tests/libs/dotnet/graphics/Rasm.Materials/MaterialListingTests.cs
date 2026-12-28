using System.Runtime.InteropServices;
using Rasm.Imaging.Analysis;
using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialListingTests {
    private static readonly MaterialListing s_wall = MaterialListing.Read("""
        { "records": [
            { "name": "wall", "title": "Wall", "size": 40, "role": "substance", "subject": "pattern", "parameters": [
                { "path": "color", "title": "Color", "kind": "color", "offset": 0, "scalar": "float32", "lanes": 3, "unit": 0, "code": "1" },
                { "path": "corners", "title": "Corner", "kind": "part", "offset": 12, "part": "corner", "count": 2, "stride": 12 }] },
            { "name": "corner", "title": "Corner", "size": 12, "parameters": [
                { "path": "kind", "title": "Kind", "kind": "choice", "offset": 0, "scalar": "uint32", "lanes": 1, "enumeration": "corner_kind", "cases": [{ "name": "cut", "title": "Cut", "value": 1 }] },
                { "path": "reach", "title": "Reach", "kind": "number", "offset": 4, "scalar": "float32", "lanes": 2, "unit": 1, "code": "m", "subject": "joints" }] }
        ], "later": {} }
        """u8);

    public static TheoryData<int, int, string, string> Places
        => new() {
            { 0, 12, "color", "Color" },
            { 0, 4, "color[0]", "Color" },
            { 8, 4, "color[2]", "Color" },
            { 12, 12, "corners[0]", "Corner 1" },
            { 24, 4, "corners[1].kind", "Corner 2 kind" },
            { 28, 8, "corners[1].reach", "Corner 2 reach" },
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
    public void WhatAnOperationFillsIsMarkedOnEveryKindAndWhatALaterListingAddsIsPassedOver() {
        MaterialListing listing = MaterialListing.Read("""
            { "records": [{ "name": "sky", "title": "Sky", "size": 48, "omitted": [], "parameters": [
                { "path": "map", "title": "Map", "kind": "picture", "type": "metal_table_texture", "offset": 0, "supplied": true, "later": 1 },
                { "path": "cover", "title": "Cover", "kind": "picture", "type": "field_picture_slot", "offset": 8 },
                { "path": "objects", "title": "Objects", "kind": "rows", "part": "sky", "type": "sky_rows", "offset": 24, "supplied": true },
                { "path": "count", "title": "Count", "kind": "number", "type": "uint32_t", "offset": 40, "scalar": "uint32", "lanes": 1, "counts": "stops", "when": { "path": "form", "case": "stops" } }] }] }
            """u8);

        Assert.Equal([("map", "metal_table_texture", true), ("cover", "field_picture_slot", false), ("objects", "sky_rows", true), ("count", "uint32_t", false)],
            listing.Records[0].Parameters.Map(static member => (member.Name, member.Type, member.Supplied)));
        Assert.Equal((Some("stops"), Some(new MaterialCondition("form", "stops"))), (listing.Records[0].Parameters[3].Counts, listing.Records[0].Parameters[3].When));
    }

    [Fact]
    public void AFileOfLooksGivesPresetsAndChainsTheirColorsTheirPatternAndAPictureOfARealSize() {
        MaterialListing listing = MaterialListing.Read("""
            { "records": [{ "name": "wall", "title": "Wall", "size": 4, "presets": [{ "name": "flemish", "title": "Flemish" }, { "name": "running", "title": "Running" }] }],
              "chains": { "patina": { "title": "Patina", "role": "substance", "stages": [] } } }
            """u8, """
            { "stages": {
                "wall": { "flemish": {
                    "appearance": { "colors": [0.5, 0.125, 0.0625, 0.75, 0.875, 0, 0, 0.25], "octaves": [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1], "finest": 0.0625, "width": 0.92 },
                    "picture": "wall.flemish.webp", "extent": [0.92, 0.6] } },
                "gone": {} },
              "chains": { "patina": {
                    "appearance": { "colors": [0.625, 0, 0, 1], "octaves": [], "finest": 1, "width": 0.2 }, "picture": "patina.webp", "extent": [0.2, 0.2] } } }
            """u8);

        MaterialPreset flemish = listing.Records[0].Presets[0];
        Appearance look = flemish.Appearance.IfNone(static () => throw new InvalidOperationException());
        TextureStatistics pattern = look.Texture.IfNone(static () => throw new InvalidOperationException());

        Assert.Equal([(0.5f, 0.75f), (0.875f, 0.25f)], look.Palette.Colors.Map(static color => (color.Oklab.X, color.Share)));
        Assert.Equal((1, 0.1f, 1f), (pattern.Octaves.Count, pattern.Octaves[0].contrast, pattern.Octaves[0].regularity));
        Assert.Equal(Some(new MaterialPicture("wall.flemish.webp", UnitsNet.Length.FromMeters(0.92), UnitsNet.Length.FromMeters(0.6))), flemish.Picture);
        Assert.Equal((true, true), (listing.Records[0].Presets[1].Appearance.IsNone, listing.Records[0].Presets[1].Picture.IsNone));
        Assert.Equal((Some("patina.webp"), true), (listing.Chains["patina"].Picture.Map(static picture => picture.File), listing.Chains["patina"].Appearance.IsSome));
    }

    [Fact]
    public void AFinishHasTheColorsItBringsAndNoneOfTheGroundUnderIt() {
        MaterialListing listing = MaterialListing.Read("""
            { "records": [
                { "name": "paint", "title": "Paint", "size": 4, "role": "finish", "presets": [{ "name": "limewash", "title": "Limewash" }, { "name": "varnish", "title": "Varnish" }] },
                { "name": "slab", "title": "Slab", "size": 4, "role": "substance", "presets": [{ "name": "gray", "title": "Gray" }] }] }
            """u8, """
            { "ground": [0.125, 0.125, 0.125], "stages": {
                "paint": {
                    "limewash": { "appearance": { "colors": [0.9, 0, 0, 0.75, 0.5, 0, 0, 0.25], "octaves": [], "finest": 1, "width": 1 }, "picture": "limewash.webp", "extent": [1, 1] },
                    "varnish": { "appearance": { "colors": [0.49, 0, 0, 1], "octaves": [], "finest": 1, "width": 1 }, "picture": "varnish.webp", "extent": [1, 1] } },
                "slab": { "gray": { "appearance": { "colors": [0.5, 0, 0, 1], "octaves": [], "finest": 1, "width": 1 }, "picture": "gray.webp", "extent": [1, 1] } } } }
            """u8);

        Assert.Equal([("limewash", 0.9f, 1f), ("gray", 0.5f, 1f)], listing.Records.Bind(static record => record.Presets)
            .Bind(static preset => preset.Appearance.ToSeq().Bind(static look => look.Palette.Colors).Map(color => (preset.Name, float.Round(color.Oklab.X, 3), color.Share))));
        Assert.All(listing.Records.Bind(static record => record.Presets), static preset => Assert.True(preset.Picture.IsSome));
    }

    [Fact]
    public void EveryValueEveryPresetStatesHasAPlaceInItsRecord()
        => Assert.Empty(MaterialListing.Current.Records.Bind(static record => record.Presets.Bind(preset => toSeq(preset.Values.Keys)
            .Filter(path => MaterialListing.Current.Place(record, path).IsNone).Map(path => $"{record.Name}/{preset.Name}: {path}"))));

    [Fact]
    public void APresetHoldsTheNumbersTheListingStatesForIt() {
        material_layer fill = MaterialPresets.material_layer_fill;
        byte[] bytes = MemoryMarshal.AsBytes(new ReadOnlySpan<material_layer>(in fill)).ToArray();
        MaterialRecord record = MaterialListing.Current.Record(nameof(material_layer)).IfNone(static () => throw new InvalidOperationException());
        MaterialPreset stated = record.Preset(MaterialPresets.material_layer_fill.Name).IfNone(static () => throw new InvalidOperationException());

        Assert.NotEmpty(stated.Values);
        Assert.All(stated.Values, value => Assert.Equal(Some(toArray(value.Value)), MaterialListing.Current.Place(record, value.Key).Bind(place => place.Read(bytes))));
    }
}
