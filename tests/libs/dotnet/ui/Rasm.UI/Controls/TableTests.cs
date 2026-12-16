using System.ComponentModel;
using System.Globalization;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Controls;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TableTests {

    // --- [FIXTURES]

    private static readonly Key s_pane = new Key.Named("pane");

    private static Seq<View> Flattened(View root, Context context)
        => root.Cons((root switch {
            View.Flex flex => flex.Views,
            View.Grid grid => grid.Rows.Flatten(),
            View.List list => list.Keys.Map(list.Element),
            View.Scroll scroll => [scroll.Content],
            View.Layers layers => layers.Views,
            View.Fitted fitted => fitted.First.Cons(fitted.Others),
            View.Overflowing overflowing => overflowing.Views,
            View.Opening opening => [opening.Owner],
            View.Plotted plotted => plotted.Views.Map(static pinned => pinned.View),
            View.Component component => [component.Drawn(context)],
            View.Mark or View.Text or View.Glyph or View.Image or View.Native => [],
        }).Bind(child => Flattened(child, context)));

    private static Mount Shown(Mount mount, View content, int at)
        => mount.Show([new PaneContent(s_pane, new Place.Floating(UnitPoint.Start), Tier.Panel, content) { Width = Sizing.Fill }], NodaTime.Duration.FromMilliseconds(at))
            .ThrowIfFail().Next;

    private static Mount Send(Mount mount, params (InputEvent Event, int At, Option<Func<View>> Rebuild)[] steps)
        => steps.Aggregate(mount, static (current, step) => {
            (Mount next, Output output) = current.Receive(s_pane, step.Event, NodaTime.Duration.FromMilliseconds(step.At));
            output.Effects.Iter(static effect => effect.Run());
            return step.Rebuild.Map(rebuild => Shown(next, rebuild(), step.At + 1)).IfNone(next);
        });

    private static InputEvent.Pointer Pointer(EditPhase phase, SKPoint at) => new(phase, new PointerSample(at), PointerButton.Primary, 1);

    private static Func<T, IO<Unit>> Observe<T>(Atom<Seq<T>> events) where T : notnull => value => events.SwapIO(prior => prior.Add(value)).Map(static _ => unit);

    private static T Latest<T>(Atom<Seq<Edit<T>>> events, T initial) where T : notnull => events.Value.Rev().Choose(static edit => edit.Value).Head.IfNone(initial);

    private static Seq<string> Texts(Seq<View> views) => views.Choose(static view => view.Case<View.Text>()).Map(static text => text.Content);

    // --- [SORTING]

    [Fact]
    public void TableSortsNumericallyWithTieBreakersRespectsPinnedHiddenAndFooter() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Key nameCol = new Key.Named("name");
        Key groupCol = new Key.Named("group");
        Key hiddenCol = new Key.Named("hidden");
        Key pinnedCol = new Key.Named("pinned");
        Seq<TableRow> items = [
            new("r1", "item 10", "B"),
            new("r2", "item 2", "A"),
            new("r3", "item 1", "B"),
        ];
        Seq<Column<TableRow>> columns = [
            new(nameCol, "Name") {
                Text = Some<Func<TableRow, string>>(static row => row.Name),
                Footer = Some<Func<Seq<TableRow>, View>>(static rows => new View.Text(rows.Count.ToString(CultureInfo.InvariantCulture))),
            },
            new(hiddenCol, "Hidden") { Text = Some<Func<TableRow, string>>(static row => row.Id) },
            new(groupCol, "Group") { Text = Some<Func<TableRow, string>>(static row => row.Group) },
            new(pinnedCol, "Pinned") { Text = Some<Func<TableRow, string>>(static row => row.Id) },
        ];
        Table<TableRow> table = new(new Content<Seq<TableRow>>.Ready(items), static row => new Key.Named(row.Id), columns) {
            Sort = new Bound<Seq<ColumnSort>>(new Key.Named("sort"), "Sort",
                Some(Seq(new ColumnSort(groupCol, ListSortDirection.Ascending), new ColumnSort(nameCol, ListSortDirection.Ascending))), static _ => unitIO),
            Layout = new Bound<Seq<ColumnLayout>>(new Key.Named("layout"), "Layout",
                Some(Seq(new ColumnLayout(nameCol), new ColumnLayout(hiddenCol) { Hidden = true }, new ColumnLayout(groupCol), new ColumnLayout(pinnedCol) { Pinned = true })),
                static _ => unitIO),
        };

        Seq<View> drawn = Flattened(table.Drawn(context), context);
        View.List body = Assert.Single(drawn.Choose(static view => view.Case<View.List>()));
        Assert.Equal(Seq<Key>(new Key.Named("r2"), new Key.Named("r3"), new Key.Named("r1")), body.Keys);

        Seq<string> texts = Texts(drawn);
        Assert.Contains("3", texts, StringComparer.Ordinal);
        Assert.DoesNotContain("Hidden", texts, StringComparer.Ordinal);
        int pinnedPos = texts.Map(static (text, index) => (Text: text, Index: index)).Find(static held => string.Equals(held.Text, "Pinned", StringComparison.Ordinal))
            .Map(static held => held.Index).IfNone(-1);
        int namePos = texts.Map(static (text, index) => (Text: text, Index: index)).Find(static held => string.Equals(held.Text, "Name", StringComparison.Ordinal))
            .Map(static held => held.Index).IfNone(-1);
        Assert.True(pinnedPos >= 0 && pinnedPos < namePos);
    }

    [Fact]
    public void TableHeaderSortCyclesAscendingDescendingThenRemoved() {
        using Shaping shaping = new();
        Key colA = new Key.Named("a");
        Atom<Seq<Edit<Seq<ColumnSort>>>> sorts = Atom(Seq<Edit<Seq<ColumnSort>>>());
        Func<View> draw = () => new Table<TableRow>(new Content<Seq<TableRow>>.Ready([new("r1", "one", "g")]), static row => new Key.Named(row.Id),
            [new Column<TableRow>(colA, "Alpha") { Width = new Sizing.Fixed(new Metric.Points(120f)), Text = Some<Func<TableRow, string>>(static row => row.Name) }]) {
            Sort = new Bound<Seq<ColumnSort>>(new Key.Named("sort"), "Sort", Some(Latest(sorts, [])), Observe(sorts)) { Settable = true },
        };

        Mount mount = Shown(Mount.Over(new Stage(SKRect.Create(400f, 300f), 1f), ThemeTests.Solved(ThemeTests.Appearance(shaping)), shaping), draw(), 0);
        SKPoint center = mount.Spoken.Find(s_pane).Bind(tree => tree.Flattened.Find(node => node.Key is Key.Path { Segments: var path } && path.Last == Some(colA)))
            .Map(static node => new SKPoint(node.Frame.MidX, node.Frame.MidY))
            .IfNone(() => throw new InvalidOperationException($"{colA.Identifier} is not shown"));

        Mount ascending = Send(mount, (Pointer(EditPhase.Begin, center), 10, None), (Pointer(EditPhase.Commit, center), 20, Some(draw)));
        Assert.Equal(Seq(new ColumnSort(colA, ListSortDirection.Ascending)), Latest(sorts, []));

        Mount descending = Send(ascending, (Pointer(EditPhase.Begin, center), 30, None), (Pointer(EditPhase.Commit, center), 40, Some(draw)));
        Assert.Equal(Seq(new ColumnSort(colA, ListSortDirection.Descending)), Latest(sorts, []));

        _ = Send(descending, (Pointer(EditPhase.Begin, center), 50, None), (Pointer(EditPhase.Commit, center), 60, Some(draw)));
        Assert.Empty(Latest(sorts, []));
    }

    // --- [SUPPORT]

    private sealed record TableRow(string Id, string Name, string Group);
}
