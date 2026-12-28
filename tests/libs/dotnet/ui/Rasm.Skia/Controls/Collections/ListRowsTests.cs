using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;

namespace Rasm.Skia.Tests.Controls.Collections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ListRowsTests(RasterFixture ui) {
    private static Seq<Key> Keys(int count) => [.. Enumerable.Range(1, count).Select(static index => new Key.Ordinal((uint)index))];

    private static CollectionView<Key> Listed(Seq<Key> keys, Arrangement.List arrangement)
        => new(Bound.ReadOnly(new Key.Named("rows"), "Rows", keys), static key => new Item<Key>(key.Identifier), identity) { Arrangement = arrangement };

    [Fact]
    public void RowsShareTheHeightOfTheListUpToTheirLimitAndNeverBelowTheirContent() {
        Arrangement.List rows = new() { Height = Fixed(200f), RowHeight = Sizing.Fill with { Limits = new Limits(None, Some(new StyleLength(64f))) } };
        Seq<float> Heights(int count, Arrangement.List arrangement) {
            Mount shown = ui.Open(Listed(Keys(count), arrangement), new SKSize(280f, 480f));
            return Keys(count).Map(key => Framed(shown, key).Height).Strict();
        }

        float natural = Heights(1, rows with { RowHeight = Sizing.Content })[0];
        Seq<float> shared = Heights(5, rows);

        Assert.All(Heights(2, rows), static height => Assert.Equal(64f, height, 0.5f));
        Assert.All(shared, height => Assert.Equal(shared[0], height, 0.5f));
        Assert.InRange(shared[0], natural + 1f, 40f);
        Assert.All(Heights(20, rows), height => Assert.Equal(natural, height, 0.5f));
    }

    [Fact]
    public void AListScrollsTheWholeNewlyChosenRowIntoView() {
        Seq<Key> keys = Keys(32);
        CollectionView<Key> Choosing(Key key) => Listed(keys, new Arrangement.List { Height = Fixed(72f), ScrollChosenIntoView = true }) with {
            Chosen = Bound.ReadOnly<Selection>(new Key.Named("chosen"), "Chosen", new Selection.One(key)),
        };

        Mount shown = Show(ui.Open(Choosing(keys[0]), new SKSize(280f, 480f)), Choosing(keys[27]), NodaTime.Duration.FromMilliseconds(10)).Advance(NodaTime.Duration.FromSeconds(1)).Next;

        SKRect viewport = Assert.Single(shown.Accessibility[Pane].Flattened, static node => node.Role == AccessibilityRole.List).VisibleFrame.IfNone(SKRect.Empty);
        Assert.Equal(72f, viewport.Height, 0.5f);
        SKRect row = Framed(shown, keys[27]);
        Assert.InRange(row.Top, viewport.Top, viewport.Bottom);
        Assert.InRange(row.Bottom, row.Top, viewport.Bottom);
    }
}
