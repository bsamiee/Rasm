using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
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

public sealed class ListRowsTests(RasterFixture ui) {
    private static Seq<Key> Keys(int count) => [.. Enumerable.Range(1, count).Select(static index => new Key.Ordinal((uint)index))];

    private static CollectionView<Key> Listed(Seq<Key> keys, Arrangement.List arrangement)
        => new(Bound.ReadOnly(new Key.Named("rows"), "Rows", keys), static key => new Item<Key>(key.Identifier), identity) { Arrangement = arrangement };

    [Fact]
    public void RowsShareTheHeightOfTheListUpToTheirLimitAndNeverBelowTheirContent() {
        Arrangement.List rows = new() { Height = Fixed(200f), RowHeight = Sizing.Fill with { Limits = new Limits(None, Some(new StyleLength(64f))) } };
        (Seq<SKRect> Rows, SKRect List) Laid(int count, Arrangement.List arrangement) {
            Mount shown = ui.Open(Listed(Keys(count), arrangement), new SKSize(280f, 480f));
            return (Keys(count).Map(key => Framed(shown, key)).Strict(), Assert.Single(shown.Accessibility[Pane].Flattened, static node => node.Role == AccessibilityRole.List).Frame);
        }

        float natural = Laid(1, rows with { RowHeight = Sizing.Content }).Rows[0].Height;
        (Seq<SKRect> shared, SKRect list) = Laid(5, rows);

        Assert.All(Laid(2, rows).Rows, static row => Assert.Equal(64f, row.Height, 0.5f));
        Assert.All(shared, row => Assert.Equal(shared[0].Height, row.Height, 0.5f));
        Assert.InRange(shared[0].Height, natural + 1f, 63f);
        Assert.InRange(list.Bottom - shared[4].Bottom, -0.5f, shared[0].Top - list.Top + 0.5f);
        Assert.All(Laid(20, rows).Rows, row => Assert.Equal(natural, row.Height, 0.5f));
    }

    [Fact]
    public void ACompactListScrollsTheWholeNewlyChosenRowInsideTheViewport() {
        Seq<Key> keys = Keys(32);
        SKSize size = new(280f, 480f);
        CollectionView<Key> Choosing(Key key, bool compact) => Listed(keys, new Arrangement.List { Height = Fixed(72f), ScrollChosenIntoView = true, Compact = compact }) with {
            Chosen = Bound.ReadOnly<Selection>(new Key.Named("chosen"), "Chosen", new Selection.One(key)),
        };

        float natural = Framed(ui.Open(Choosing(keys[0], compact: false), size), keys[0]).Height;
        Mount initial = ui.Open(Choosing(keys[0], compact: true), size);
        Mount shown = Show(initial, Choosing(keys[27], compact: true), NodaTime.Duration.FromMilliseconds(10)).Advance(NodaTime.Duration.FromSeconds(1)).Next;

        SKRect viewport = Assert.Single(shown.Accessibility[Pane].Flattened, static node => node.Role == AccessibilityRole.List).VisibleFrame.IfNone(SKRect.Empty);
        SKRect row = Framed(shown, keys[27]);
        Assert.Equal(72f, viewport.Height, 0.5f);
        Assert.True(row.Height > 0f && row.Height < natural);
        Assert.Equal(Framed(initial, keys[0]).Height, row.Height, 0.5f);
        Assert.InRange(row.Top, viewport.Top, viewport.Bottom);
        Assert.InRange(row.Bottom, row.Top, viewport.Bottom);
    }

    [Fact]
    public void AThumbnailListMarksEachRowByItsOwnOutcomeAndByTheHoverOfAnotherView() {
        (Key failed, Key omitted, Key linked) = (new Key.Named("failed"), new Key.Named("omitted"), new Key.Named("linked"));
        CollectionView<Key> list = Listed([failed, omitted, linked], new Arrangement.List { Thumbnail = Some(new BoxSizing(Fixed(60f), Fixed(40f))) }) with {
            Face = key => new Item<Key>(key.Identifier) {
                Progress = key == failed ? Some<Progress>(new Progress.Failed(Fault.Of(SkiaReason.Missing, key))) : None,
                Omitted = key == omitted,
            }.Styled(picture: Some<ItemPicture>(new ItemPicture.Drawn(new View.Layers()))),
            Hover = Some(linked),
        };

        Seq<View> drawn = Flattened(list, ui.Context);

        Assert.Equal(toHashSet(Seq(StyleState.Refused)), Assert.Single(drawn, view => view.Key == Some(failed)).Style.States);
        Assert.Equal(toHashSet(Seq(StyleState.Muted)), Assert.Single(drawn, view => view.Key == Some(omitted)).Style.States);
        Assert.Equal(toHashSet(Seq(StyleState.Highlighted)), Assert.Single(drawn, view => view.Key == Some(linked)).Style.States);
    }

    [Theory]
    [InlineData(true, 2)]
    [InlineData(false, 0)]
    public void ASeparatedListRulesBetweenItsRowsAndNotAboveOrBelowThem(bool separated, int rules)
        => Assert.Equal(rules, Flattened(Listed(Keys(3), new Arrangement.List { Separators = separated }), ui.Context).Count(static view => view.Style.Role == Some(StyleRole.Divider)));

    [Fact]
    public void AThumbnailRowDrawsItsShareAlongThePictureAndOffersOnlyItsPrimaryActionInline() {
        CollectionView<Key> list = Listed(Keys(1), new Arrangement.List { Thumbnail = Some(new BoxSizing(Fixed(70f), Fixed(48f))) }) with {
            Face = static _ => new Item<Key>("Garden side") {
                Reading = Some("Due 03:11"),
                Progress = Some<Progress>(new Progress.Running(Some((Done: 3L, Total: 4L)))),
                Actions = [Row.Run<Key>("Retry last", static _ => unitIO) with { Emphasis = Emphasis.Primary }, Row.Run<Key>("Rename", static _ => unitIO)],
            }.Styled(picture: Some<ItemPicture>(new ItemPicture.Drawn(new View.Layers()))),
        };

        Seq<View> drawn = Flattened(list, ui.Context);
        View well = Assert.Single(drawn, static view => view.Style.Role == Some(StyleRole.Well));
        Figure.Region share = Assert.Single(Flattened(well, ui.Context).OfType<View.Mark>().Select(static mark => mark.Figure).OfType<Figure.Region>());

        Assert.Equal(Some((0f, 0.75f)), share.First.Map(static span => (span.From, span.To)));
        Assert.Empty(drawn.OfType<ProgressIndicator>());
        Assert.Contains("Due 03:11", Texts(drawn), StringComparer.Ordinal);
        Assert.Contains("Retry last", Texts(drawn), StringComparer.Ordinal);
        Assert.DoesNotContain("Rename", Texts(drawn), StringComparer.Ordinal);
    }
}
