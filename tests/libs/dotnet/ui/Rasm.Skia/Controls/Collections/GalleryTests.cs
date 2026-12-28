using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Collections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GalleryTests(RasterFixture ui) {
    private static CollectionView<Key> Tiles(Seq<Key> keys, Arrangement.Gallery gallery)
        => new(new Bound<Seq<Key>>(new Key.Named("tiles"), "Tiles", Some(keys), static _ => unitIO) { Settable = true }, static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = gallery,
        };

    [Fact]
    public void TilesStayAsWideAsAskedOnceTheGapsBetweenThemAreCounted() {
        Seq<Key> keys = [new Key.Named("a"), new Key.Named("b"), new Key.Named("c")];
        Mount shown = ui.Open(Tiles(keys, new Arrangement.Gallery { Tile = Fixed(96f), Spacing = new StyleLength(40f), FillOdd = false }), new SKSize(330f, 480f));

        Assert.All(keys.Map(key => Framed(shown, key)), static tile => Assert.True(tile.Width >= 96f));
    }

    [Fact]
    public void SmallTilesFillTheGapsBesideALargerOneAndKeepTheirOrder() {
        Seq<Key> keys = [new Key.Named("a"), new Key.Named("b"), new Key.Named("c"), new Key.Named("d")];
        CollectionView<Key> board = Tiles(keys, new Arrangement.Gallery { Tile = Fixed(90f), Spacing = new StyleLength(6f) }) with {
            Span = Some<Func<Key, TrackSpan>>(key => key == keys[0] ? new TrackSpan(2, 2) : new TrackSpan(1, 1)),
        };
        Mount shown = ui.Open(board, new SKSize(330f, 480f));
        Seq<SKRect> tiles = keys.Map(key => Framed(shown, key)).Strict();

        Assert.True(tiles[1].Left >= tiles[0].Right && tiles[2].Left >= tiles[0].Right);
        Assert.True(tiles[2].Top >= tiles[1].Bottom);
        Assert.Equal(tiles[0].Bottom, tiles[2].Bottom, 0.5f);
        Assert.True(tiles[3].Top >= tiles[0].Bottom);
    }

    [Fact]
    public void PicturesOfAnyProportionFillEachRowAtOneHeightAndTheLastRowStaysNoTaller() {
        HashMap<Key, float> proportions = [(new Key.Named("wide"), 3f), (new Key.Named("tall"), 0.5f), (new Key.Named("square"), 1f), (new Key.Named("last"), 1.5f)];
        Seq<Key> keys = [new Key.Named("wide"), new Key.Named("tall"), new Key.Named("square"), new Key.Named("last")];
        CollectionView<Key> gallery = Tiles(keys, new Arrangement.Gallery { RowHeight = Some<Func<int, StyleLength>>(static _ => new StyleLength(80f)), Spacing = new StyleLength(6f) }) with {
            Proportion = Some<Func<Key, Factor>>(key => Factor.Clamped(proportions[key])),
        };
        Mount shown = ui.Open(gallery, new SKSize(330f, 480f));
        Seq<SKRect> tiles = keys.Map(key => Framed(shown, key)).Strict();

        Assert.All(keys.Zip(tiles), pair => Assert.Equal(proportions[pair.First], pair.Second.Width / pair.Second.Height, 0.05f));
        Assert.Equal(tiles[0].Height, tiles[2].Height, 0.5f);
        Assert.True(tiles[0].Height < 80f && tiles[2].Right - tiles[0].Left > 300f);
        Assert.True(tiles[3].Top >= tiles[0].Bottom);
        Assert.Equal(80f, tiles[3].Height, 0.5f);
    }

    [Fact]
    public void OnlyTheOddSectionSpansItsLeadingTileAcrossBothColumns() {
        Seq<Key> keys = [new Key.Named("a"), new Key.Named("b"), new Key.Named("c"), new Key.Named("d"), new Key.Named("e")];
        CollectionView<Key> gallery = Tiles(keys, new Arrangement.Gallery { Tile = Fixed(96f) }) with {
            Face = key => new Item<Key>(key.Identifier) { Section = keys.Take(3).Exists(taken => taken == key) ? "Paper" : "Glass" },
        };
        Mount shown = ui.Open(gallery, new SKSize(250f, 640f));
        Seq<SKRect> tiles = keys.Map(key => Framed(shown, key)).Strict();

        Assert.Equal(tiles[1].Left, tiles[0].Left, 0.5f);
        Assert.Equal(tiles[2].Right, tiles[0].Right, 0.5f);
        Assert.True(tiles[0].Bottom <= tiles[1].Top && tiles[1].Right <= tiles[2].Left);
        Assert.True(tiles[3].Right <= tiles[4].Left);
    }
}
