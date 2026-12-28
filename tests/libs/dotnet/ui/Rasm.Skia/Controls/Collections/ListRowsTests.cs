using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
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
    private static readonly Key s_current = new Key.Named("current");

    private static bool Shows(AccessibilityNode node, Key key)
        => node.Key is Key.Path { Segments: var path }
            && path.Last == Some(key) && !path.Init.Exists(segment => segment == key);

    [Fact]
    public void ListRowsShareTheRoomOfTheListUpToTheirLimitAndNeverBelowTheirContent() {
        Arrangement.List rows = new() {
            Height = new Sizing.Fixed(new StyleLength(200f)),
            RowHeight = Sizing.Fill with { Limits = new Limits(None, Some(new StyleLength(64f))) },
        };
        Seq<Key> Keys(int count) => [.. Enumerable.Range(1, count).Select(static index => new Key.Ordinal((uint)index))];
        CollectionView<Key> List(Seq<Key> keys, Arrangement.List arrangement)
            => new(new Bound<Seq<Key>>(new Key.Named("rows"), "Rows", Some(keys), static _ => unitIO), static key => new Item<Key>(key.Identifier), identity) {
                Arrangement = arrangement,
            };
        Seq<SKRect> Heights(Seq<Key> keys, Arrangement.List arrangement) {
            Mount shown = ui.Open(List(keys, arrangement), new SKSize(280f, 480f));
            return keys.Map(key => Assert.Single(shown.Accessibility[RasterFixture.Pane].Flattened, node => Shows(node, key)).Frame)
                .Add(Assert.Single(shown.Accessibility[RasterFixture.Pane].Flattened, static node => node.Role == AccessibilityRole.List).Frame).Strict();
        }

        Seq<SKRect> few = Heights(Keys(2), rows);
        Seq<SKRect> shared = Heights(Keys(5), rows);
        Seq<SKRect> many = Heights(Keys(20), rows);
        float natural = Heights(Keys(1), rows with { RowHeight = Sizing.Content })[0].Height;

        SKRect viewport = shared[5];

        Assert.All(few.Take(2), static row => Assert.Equal(64f, row.Height, 0.5f));
        Assert.All(shared.Take(5), row => Assert.Equal(shared[0].Height, row.Height, 0.5f));
        Assert.InRange(shared[0].Height, natural + 1f, 63f);
        Assert.InRange(viewport.Bottom - shared[4].Bottom, -0.5f, shared[0].Top - viewport.Top + 0.5f);
        Assert.All(many.Take(20), row => Assert.Equal(natural, row.Height, 0.5f));
    }

    [Fact]
    public void ACompactListScrollsTheWholeNewlyChosenRowInsideTheViewport() {
        Seq<Key> keys = [.. Enumerable.Range(1, 32).Select(static index => new Key.Ordinal((uint)index))];
        Bound<Selection> selection = new(s_current, "Selected", Some<Selection>(new Selection.One(Some(keys[0]))), static _ => unitIO) { Settable = true };
        Arrangement.List rows = new() { Height = new Sizing.Fixed(new StyleLength(72f)), ScrollChosenIntoView = true };
        CollectionView<Key> list = new(new Bound<Seq<Key>>(new Key.Named(nameof(keys)), "Rows", Some(keys), static _ => unitIO),
            static key => new Item<Key>(key.Identifier), identity) { Arrangement = rows, Chosen = Some(selection) };
        SKSize size = new(280f, 480f);
        Mount ordinary = ui.Open(list, size);
        float natural = Assert.Single(ordinary.Accessibility[RasterFixture.Pane].Flattened, node => Shows(node, keys[0])).Frame.Height;
        CollectionView<Key> compact = list with { Arrangement = rows with { Compact = true } };
        Mount initial = ui.Open(compact, size);
        CollectionView<Key> moved = compact with { Chosen = Some(selection with { Value = Some<Selection>(new Selection.One(Some(keys[27]))) }) };
        Mount settled = Show(initial, moved, NodaTime.Duration.FromMilliseconds(10)).Advance(NodaTime.Duration.FromSeconds(1)).Next;
        SKRect row = Assert.Single(settled.Accessibility[RasterFixture.Pane].Flattened, node => Shows(node, keys[27])).Frame;
        SKRect viewport = Assert.Single(settled.Accessibility[RasterFixture.Pane].Flattened, static node => node.Role == AccessibilityRole.List).VisibleFrame.IfNone(SKRect.Empty);

        Assert.Equal(72f, viewport.Height, 0.5f);
        Assert.True(row.Height > 0f && row.Height < natural);
        Assert.Equal(Assert.Single(initial.Accessibility[RasterFixture.Pane].Flattened, node => Shows(node, keys[0])).Frame.Height, row.Height, 0.5f);
        Assert.InRange(row.Top, viewport.Top, viewport.Bottom);
        Assert.InRange(row.Bottom, row.Top, viewport.Bottom);
    }

    [Fact]
    public void AThumbnailListMarksEachRowByItsOwnOutcomeAndByTheHoverOfAnotherView() {
        Key failed = new Key.Named("failed");
        Key omitted = new Key.Named("omitted");
        Key linked = new Key.Named("linked");
        CollectionView<Key> list = new(new Bound<Seq<Key>>(s_current, "Prints", Some(Seq(failed, omitted, linked)), static _ => unitIO), key => new Item<Key>(key.Identifier) {
            Progress = key == failed ? Some<Progress>(new Progress.Failed(Fault.Of(SkiaReason.Missing, key))) : None,
            Omitted = key == omitted,
        }.Styled(picture: Some<ItemPicture>(new ItemPicture.Drawn(new View.Layers()))), static key => key) {
            Arrangement = new Arrangement.List { Thumbnail = Some(new BoxSizing(new Sizing.Fixed(new StyleLength(60f)), new Sizing.Fixed(new StyleLength(40f)))) },
            Hover = Some(linked),
        };
        Seq<View> drawn = Flattened(list.Build(ui.Context), ui.Context);

        Assert.Equal(toHashSet(Seq(StyleState.Refused)), Assert.Single(drawn, view => view.Key == Some(failed)).Style.States);
        Assert.Equal(toHashSet(Seq(StyleState.Muted)), Assert.Single(drawn, view => view.Key == Some(omitted)).Style.States);
        Assert.Equal(toHashSet(Seq(StyleState.Highlighted)), Assert.Single(drawn, view => view.Key == Some(linked)).Style.States);
    }

    [Fact]
    public void ASeparatedListRulesBetweenItsRowsAndNotAboveOrBelowThem() {
        Seq<Key> keys = [new Key.Named("pool"), new Key.Named("gate"), new Key.Named("court")];
        CollectionView<Key> list = new(new Bound<Seq<Key>>(s_current, "Views", Some(keys), static _ => unitIO), static key => new Item<Key>(key.Identifier), static key => key) {
            Arrangement = new Arrangement.List { Separators = true },
        };

        Assert.Equal(2, Flattened(list.Build(ui.Context), ui.Context).Count(static view => view.Style.Role == Some(StyleRole.Divider)));
        Assert.Equal(0, Flattened((list with { Arrangement = new Arrangement.List() }).Build(ui.Context), ui.Context)
            .Count(static view => view.Style.Role == Some(StyleRole.Divider)));
    }

    [Fact]
    public void AThumbnailRowDrawsItsShareAlongThePictureAndOffersOnlyItsPrimaryActionInline() {
        Item<Key> face = new Item<Key>("Garden side") {
            Reading = Some("Due 03:11"),
            Progress = Some<Progress>(new Progress.Running(Some((Done: 3L, Total: 4L)))),
            Actions = [Row.Run<Key>("Retry last", static _ => unitIO) with { Emphasis = Emphasis.Primary }, Row.Run<Key>("Rename", static _ => unitIO)],
        }.Styled(picture: Some<ItemPicture>(new ItemPicture.Drawn(new View.Layers())));
        CollectionView<Key> list = new(new Bound<Seq<Key>>(s_current, "Night", Some(Seq(s_current)), static _ => unitIO), _ => face, static key => key) {
            Arrangement = new Arrangement.List { Thumbnail = Some(new BoxSizing(new Sizing.Fixed(new StyleLength(70f)), new Sizing.Fixed(new StyleLength(48f)))) },
        };
        Seq<View> drawn = Flattened(list.Build(ui.Context), ui.Context);
        View well = Assert.Single(drawn, static view => view.Style.Role == Some(StyleRole.Well));
        Figure.Region share = Assert.Single(Flattened(well, ui.Context).OfType<View.Mark>().Select(static mark => mark.Figure).OfType<Figure.Region>());

        Assert.Equal(Some((0f, 0.75f)), share.First.Map(static span => (span.From, span.To)));
        Assert.Empty(drawn.OfType<ProgressIndicator>());
        Assert.Contains("Due 03:11", Texts(drawn), StringComparer.Ordinal);
        Assert.Contains("Retry last", Texts(drawn), StringComparer.Ordinal);
        Assert.DoesNotContain("Rename", Texts(drawn), StringComparer.Ordinal);
    }
}
