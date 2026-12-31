using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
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
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AZeroTileWidthKeepsCardsInOneColumn(bool spanned) {
        Seq<Key> keys = [new Key.Ordinal(0u), new Key.Ordinal(1u)];
        CollectionView<Key> cards = Tiles(keys, new Arrangement.Gallery { Tile = Fixed(0f) }) with {
            Span = spanned ? Some<Func<Key, TrackSpan>>(static _ => new TrackSpan(1, 1)) : None,
        };

        Seq<View.Grid> grids = toSeq(Flattened(cards, ui.Context).OfType<View.Grid>()).Strict();

        Assert.All(grids, static grid => Assert.Single(grid.Columns.Sizes));
        Assert.Equal<Key>(keys, grids.Bind(static grid => grid.Rows.Flatten()).Choose(static view => view.Key));
    }

    [Fact]
    public void TilesStayAsWideAsAskedOnceTheGapsBetweenThemAreCounted() {
        Seq<Key> keys = [new Key.Named("a"), new Key.Named("b"), new Key.Named("c")];
        Mount shown = ui.Open(Tiles(keys, new Arrangement.Gallery { Tile = Fixed(96f), Spacing = new StyleLength(40f), FillOdd = false }), new SKSize(330f, 480f));

        Assert.All(keys.Map(key => Framed(shown, key)), static tile => Assert.True(tile.Width >= 96f));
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
        Assert.True(tiles[0].Bottom <= tiles[1].Top);
        Assert.Equal(tiles[1].Top, tiles[2].Top, 0.5f);
        Assert.True(tiles[3].Right <= tiles[4].Left);
        Assert.Equal(tiles[3].Top, tiles[4].Top, 0.5f);
    }

    private static CollectionView<Key> Tiles(Seq<Key> keys, Arrangement.Gallery gallery)
        => new(new Bound<Seq<Key>>(new Key.Named("tiles"), "Tiles", Some(keys), static _ => unitIO) { Settable = true }, static key => new Item<Key>(key.Identifier), identity) {
            Arrangement = gallery,
        };
}
