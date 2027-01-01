using System.ComponentModel;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Sessions;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Collections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TableTests(RasterFixture ui) {
    internal sealed record Sample(string Name, double Count, Option<LocalDate> Taken);

    [Fact]
    public void NamesSortByTheNumbersInThemWithinEachEqualCount()
        => Assert.Equal(["item 20", "item 2", "item 10"], Sorted([new("item 10", 2d, None), new("item 20", 1d, None), new("item 2", 2d, None)],
            (Row.Of(static (Sample sample) => sample.Count), ListSortDirection.Ascending), (Row.Of(static (Sample sample) => sample.Name), ListSortDirection.Ascending)),
            StringComparer.Ordinal);

    [Theory]
    [InlineData(ListSortDirection.Ascending, new[] { "b", "a", "c" }, new[] { "a", "b", "c" })]
    [InlineData(ListSortDirection.Descending, new[] { "c", "a", "b" }, new[] { "b", "a", "c" })]
    public void AFieldColumnSortsByItsValueAndKeepsBlanksLast(ListSortDirection direction, string[] counts, string[] dates) {
        Seq<Sample> samples = [new("a", 0.5d, new LocalDate(2025, 12, 3)), new("b", 0.25d, new LocalDate(2026, 2, 13)), new("c", 1200d, None)];

        Assert.Equal(counts, Sorted(samples, (Row.Of(static (Sample sample) => sample.Count), direction)), StringComparer.Ordinal);
        Assert.Equal(dates, Sorted(samples, (Row.Of(static (Sample sample) => sample.Taken), direction)), StringComparer.Ordinal);
    }

    [Fact]
    public void ARowMovesInItsTableWhateverFormTheTableHandsItOnIn() {
        Seq<Key> keys = [new Key.Named("brick"), new Key.Named("slate"), new Key.Named("glass")];
        Atom<Seq<(Seq<Key> Rows, Key Beside, DropPosition At)>> moved = Atom(Seq<(Seq<Key> Rows, Key Beside, DropPosition At)>());
        CollectionView<Key> table = Tabled(keys, identity, [new Column<Key>(new Key.Named("name"), "Name") { Text = Some<Func<Key, string>>(static key => key.Identifier) }]) with {
            Moved = Some<Func<Seq<Key>, Key, DropPosition, Fin<IO<Unit>>>>((rows, beside, at) => Observe(moved)((rows, beside, at))),
            Lifted = Some<Func<Seq<Seq<Key>>, DataTransfer>>(static _ => "brick"),
        };
        Mount mount = ui.Open(table, new SKSize(320f, 240f));
        (SKRect from, SKRect to) = (Framed(mount, keys[0]), Framed(mount, keys[2]));
        SKPoint below = new(to.MidX, to.Bottom - 1f);

        _ = Dispatch(mount, (Pointer(EditPhase.Begin, new SKPoint(from.MidX, from.MidY)), 10), (Pointer(EditPhase.Preview, below), 40),
            (Pointer(EditPhase.Commit, below), 70));

        Assert.Equal((Seq(keys[0]), keys[2], DropPosition.After), Assert.Single(moved.Value));
    }

    [Fact]
    public void AThirdHeaderPressRemovesTheSort() {
        Key column = new Key.Named("name");
        Atom<Seq<Edit<Seq<(Key Column, ListSortDirection Direction)>>>> sorts = Atom(Seq<Edit<Seq<(Key Column, ListSortDirection Direction)>>>());
        View Draw() => Tabled([new Key.Named("brick")], identity, [new Column<Key>(column, "Name") { Text = Some<Func<Key, string>>(static key => key.Identifier) }]) with {
            Sort = Recorded(new Key.Named("sort"), "Sort", Some(Latest(sorts, [])), sorts),
        };
        Mount mount = ui.Open(Draw(), new SKSize(400f, 300f));
        SKRect header = Assert.Single(mount.Accessibility[Pane].Flattened, node => node.Path.Last == Some(column) && node.Properties.Label == Some("Name")).Frame;
        SKPoint center = new(header.MidX, header.MidY);

        _ = Enumerable.Range(1, 3).Aggregate(mount, (held, press) => {
            int commit = press * 20;
            Mount sorted = Dispatch(held, (Pointer(EditPhase.Begin, center), commit - 10), (Pointer(EditPhase.Commit, center), commit));
            return Show(sorted, Draw(), NodaTime.Duration.FromMilliseconds(commit + 1));
        });

        Assert.Equal<Seq<(Key Column, ListSortDirection Direction)>>([[(column, ListSortDirection.Ascending)], [(column, ListSortDirection.Descending)], []],
            sorts.Value.Filter(static edit => edit.Phase == EditPhase.Commit).Map(static edit => edit.Change([]).ThrowIfFail()));
    }

    private static CollectionView<T> Tabled<T>(Seq<T> rows, Func<T, Key> identity, params Seq<Column<T>> columns) where T : notnull
        => new(Bound.ReadOnly(Pane, "Rows", rows), Item.Of, identity) { Arrangement = new Arrangement.Table(), Columns = columns };

    private Seq<string> Sorted(Seq<Sample> samples, params Seq<(Field<Sample> By, ListSortDirection Direction)> sorts) {
        CollectionView<Sample> table = Tabled(samples, static sample => new Key.Named(sample.Name), sorts.Map(static sort => new Column<Sample>(sort.By))) with {
            Sort = Bound.ReadOnly(new Key.Named("sort"), "Sort", sorts.Map(static sort => (Column: sort.By.Property.Key, sort.Direction))),
        };
        return Assert.Single(Flattened(table, ui.Context).OfType<View.List>()).Keys.Map(static key => key.Identifier);
    }
}
