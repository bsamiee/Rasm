using System.ComponentModel;
using NodaTime;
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
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Collections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TableTests(RasterFixture ui) {
    internal sealed record Sample(string Name, double Count, Option<LocalDate> Taken);

    private sealed record TableRow(Key Key, string Name, string Group);

    private static CollectionView<T> Tabled<T>(Seq<T> rows, Func<T, Key> identity, params Seq<Column<T>> columns) where T : notnull
        => new(Bound.ReadOnly(Pane, "Rows", rows), Item.Of, identity) { Arrangement = new Arrangement.Table(), Columns = columns };

    private static bool Shows(AccessibilityNode node, Key key)
        => node.Key is Key.Path { Segments: var path }
            && path.Last == Some(key) && !path.Init.Exists(segment => segment == key);

    [Fact]
    public void NumericCollationBreaksTiesWithinEachGroup() {
        BuildContext context = ui.Context;
        Key nameCol = new Key.Named("name");
        Key groupCol = new Key.Named("group");
        Seq<TableRow> items = [
            new(new Key.Ordinal(0u), "item 10", "B"),
            new(new Key.Ordinal(1u), "item 20", "A"),
            new(new Key.Ordinal(2u), "item 2", "B"),
        ];
        Seq<Column<TableRow>> columns = [
            new(nameCol, nameof(TableRow.Name)) { Text = Some<Func<TableRow, string>>(static row => row.Name) },
            new(groupCol, nameof(TableRow.Group)) { Text = Some<Func<TableRow, string>>(static row => row.Group) },
        ];
        CollectionView<TableRow> table = Tabled<TableRow>(items, static row => row.Key, columns) with {
            Sort = new Bound<Seq<(Key Column, ListSortDirection Direction)>>(new Key.Named("sort"), "Sort",
                Some(Seq((groupCol, ListSortDirection.Ascending), (nameCol, ListSortDirection.Ascending))), static _ => unitIO),
        };

        Seq<View> drawn = Flattened(table.Build(context), context);
        View.List body = Assert.Single(drawn.OfType<View.List>());
        Assert.Equal<Key>([items[1].Key, items[2].Key, items[0].Key], body.Keys);
    }

    [Theory]
    [InlineData(ListSortDirection.Ascending, "b,a,c", "a,b,c")]
    [InlineData(ListSortDirection.Descending, "c,a,b", "b,a,c")]
    public void AFieldColumnSortsByItsValueAndKeepsBlanksLast(ListSortDirection direction, string counts, string dates) {
        Seq<Sample> samples = [new("a", 0.5d, new LocalDate(2025, 12, 3)), new("b", 0.25d, new LocalDate(2026, 2, 13)), new("c", 1200d, None)];
        string Sorted<T>(Field<Sample, T> field) where T : notnull {
            CollectionView<Sample> table = Tabled<Sample>(samples, static sample => new Key.Named(sample.Name), [new Column<Sample>(field)]) with {
                Sort = new Bound<Seq<(Key Column, ListSortDirection Direction)>>(new Key.Named("sort"), "Sort", Some(Seq((field.Property.Key, direction))), static _ => unitIO),
            };
            return string.Join(',', Assert.Single(Flattened(table, ui.Context).OfType<View.List>()).Keys.Map(static key => key.Identifier));
        }

        Assert.Equal(counts, Sorted(Row.Of(static (Sample sample) => sample.Count)));
        Assert.Equal(dates, Sorted(Row.Of(static (Sample sample) => sample.Taken)));
    }

    [Fact]
    public void ResizingATableDrawsItsCellsAgainWithoutReadingEveryRowAgain() {
        Seq<Key> keys = [.. Enumerable.Range(0, 40).Select(static index => new Key.Ordinal((uint)index))];
        Atom<int> read = Atom(0);
        Atom<int> drawn = Atom(0);
        Key column = new Key.Named("name");
        CollectionView<Key> table = Tabled<Key>(keys, key => Counted(read, key),
            [new Column<Key>(column, "Name") { Width = Fixed(120f), Cell = Some<Func<Key, View>>(key => new View.Text(Counted(drawn, key).Identifier)) }]) with {
            Sized = Some(new Bound<HashMap<Key, float>>(new Key.Named("sizes"), "Sizes", Some(HashMap((column, 120f))), static _ => unitIO) { Settable = true }),
        };

        Mount narrow = ui.Open(table, new SKSize(320f, 240f));
        (int before, int cells) = (read.Value, drawn.Value);
        _ = narrow.Measured(new Stage(SKRect.Create(480f, 240f), 1f), narrow.Theme, NodaTime.Duration.FromMilliseconds(10));

        Assert.True(before >= keys.Count);
        Assert.True(drawn.Value > cells);
        Assert.Equal(before, read.Value);

        static Key Counted(Atom<int> calls, Key key) {
            _ = calls.Swap(static count => count + 1);
            return key;
        }
    }

    [Theory]
    [InlineData("zinc", 0)]
    [InlineData("brick", 1)]
    public void ATableWithASearchFieldKeepsItsHeaderAndSaysWhenNothingMatches(string words, int found) {
        Column<Key> column = new(new Key.Named("name"), "Name") { Text = Some<Func<Key, string>>(static key => key.Identifier) };
        CollectionView<Key> table = Tabled<Key>([new Key.Named("brick"), new Key.Named("slate")], identity, [column]) with {
            Query = Some(new Bound<string>(new Key.Named("query"), "Search", Some(words), static _ => unitIO) { Settable = true }),
        };

        Seq<View> drawn = Flattened(table, ui.Context);

        Assert.Equal(found, drawn.OfType<View.List>().Sum(static list => list.Keys.Count));
        Assert.Equal(found is 0, Texts(drawn).Exists(text => text.Contains("Nothing matches", StringComparison.Ordinal) && text.Contains(words, StringComparison.Ordinal)));
        Assert.Contains("Name", Texts(drawn), StringComparer.Ordinal);
    }

    [Fact]
    public void ARowMovesInItsTableWhateverFormTheTableHandsItOnIn() {
        Seq<Key> keys = [new Key.Named("brick"), new Key.Named("slate"), new Key.Named("glass")];
        Atom<Seq<(Seq<Key> Rows, Key Beside, Placement At)>> moved = Atom(Seq<(Seq<Key> Rows, Key Beside, Placement At)>());
        CollectionView<Key> table = Tabled<Key>(keys, identity, [new Column<Key>(new Key.Named("name"), "Name") { Text = Some<Func<Key, string>>(static key => key.Identifier) }]) with {
            Moved = Some<Func<Seq<Key>, Key, Placement, Fin<IO<Unit>>>>((rows, beside, at) => Observe(moved)((rows, beside, at))),
            Lifted = Some<Func<Seq<Seq<Key>>, DataTransfer>>(static _ => new DataTransfer.Text("brick")),
        };
        Mount mount = ui.Open(table, new SKSize(320f, 240f));
        (SKRect from, SKRect to) = (Framed(mount, keys[0]), Framed(mount, keys[2]));
        SKPoint below = new(to.MidX, to.Bottom - 1f);

        _ = Dispatch(mount, (Pointer(EditPhase.Begin, new SKPoint(from.MidX, from.MidY)), 10, None), (Pointer(EditPhase.Preview, below), 40, None),
            (Pointer(EditPhase.Commit, below), 70, None));

        Assert.Equal((Seq(keys[0]), keys[2], Placement.After), Assert.Single(moved.Value));
    }

    [Fact]
    public void AThirdHeaderPressRemovesTheSort() {
        Key colA = new Key.Named("a");
        const string Title = "Alpha";
        Atom<Seq<Edit<Seq<(Key Column, ListSortDirection Direction)>>>> sorts = Atom(Seq<Edit<Seq<(Key Column, ListSortDirection Direction)>>>());
        Func<View> draw = () => Tabled<TableRow>([new(new Key.Ordinal(0u), "one", "g")], static row => row.Key,
            [new Column<TableRow>(colA, Title) { Width = new Sizing.Fixed(new StyleLength(120f)), Text = Some<Func<TableRow, string>>(static row => row.Name) }]) with {
            Sort = new Bound<Seq<(Key Column, ListSortDirection Direction)>>(new Key.Named("sort"), "Sort", Some(Latest(sorts, [])), Observe(sorts)) { Settable = true },
        };

        Mount mount = ui.Open(draw(), new SKSize(400f, 300f));
        SKRect header = Assert.Single(mount.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, colA) && node.Spoken.Label == Some(Title)).Frame;
        SKPoint center = new(header.MidX, header.MidY);

        _ = Dispatch(mount, (Pointer(EditPhase.Begin, center), 10, None), (Pointer(EditPhase.Commit, center), 20, Some(draw)),
            (Pointer(EditPhase.Begin, center), 30, None), (Pointer(EditPhase.Commit, center), 40, Some(draw)),
            (Pointer(EditPhase.Begin, center), 50, None), (Pointer(EditPhase.Commit, center), 60, None));

        Assert.Equal<Seq<(Key Column, ListSortDirection Direction)>>([[(colA, ListSortDirection.Ascending)], [(colA, ListSortDirection.Descending)], []],
            sorts.Value.Filter(static edit => edit.Phase == EditPhase.Commit).Map(static edit => edit.Change([]).ThrowIfFail()));
    }
}
