using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Controls.Sequences;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Skia.Text;
using Rasm.Testing;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ControlsTests(RasterFixture ui) {
    private sealed record TableRow(Key Key, string Name, string Group);

    private sealed record TreeItem(string Name, Seq<TreeItem> Children);

    internal sealed record Tagged(string Name, [property: System.ComponentModel.DataAnnotations.Key] string Code);

    internal sealed record Catalogued(Seq<Tagged> Rows) {
        public Seq<Key> Chosen { get; init; }
    }

    internal sealed record Switched(bool On);

    private static readonly Key s_current = new Key.Named("current");

    private static bool Shows(AccessibilityNode node, Key key)
        => node.Key is Key.Path { Segments: var path }
            && path.Last == Some(key) && !path.Init.Exists(segment => segment == key);

    // --- [COMMANDS]

    [Fact]
    public void PrintingAValidInterfaceIncludesItsToolWithoutRepeatingValidation() {
        Interface<int> declared = new(new Tool<int>("Exposure"));

        Assert.Contains("Exposure", declared.ToString(), StringComparison.Ordinal);
    }

    private static readonly Fault<SkiaReason> s_refusal = Fault.Of(SkiaReason.Missing, RasterFixture.Pane);

    public static TheoryData<Command<int>, int[]> RefusedCommands
        => new() {
            { new Command<int>.Change(static target => target is 0 ? target : s_refusal) { Name = "Export", Help = "Write a copy" }, [0, 1] },
            { new Command<int>.Run(static target => target is 0 ? Fin.Succ(unitIO) : s_refusal) { Name = "Export", Help = "Write a copy" }, [0, 1] },
        };

    [Theory]
    [MemberData(nameof(RefusedCommands), DisableDiscoveryEnumeration = true)]
    public void AToolbarButtonRefusedByAnyTargetSpeaksTheRefusalInPlaceOfItsHelpAndOffersNoAction(Command<int> command, int[] targets) {
        Toolbar<int> strip = new([command], new Snapshot<int>([.. targets], static (_, _) => unitIO));

        View button = Assert.Single(Assert.IsType<View.Overflowing>(strip.Drawn(ui.Context)).Views);
        Assert.Equal(Some(s_refusal.Message), button.Spoken.Help);
        Assert.Empty(button.Behavior.Interaction.ToSeq());
    }

    [Fact]
    public void AnOperationPreparesOneActionPerTargetAndRunsThemOnlyOnPress() {
        Atom<Seq<int>> ran = Atom(Seq<int>());
        Atom<Seq<int>> prepared = Atom(Seq<int>());
        Command<int>.Run operation = new(target => {
            _ = prepared.Swap(prior => prior.Add(target));
            return Observe(ran)(target);
        });
        View button = operation.Button(new Snapshot<int>([3, 5], static (_, _) => unitIO));

        Assert.Equal<int>([3, 5], prepared.Value);
        Assert.Empty(ran.Value);
        _ = Assert.IsType<Interaction.Press>(Assert.Single(button.Behavior.Interaction.ToSeq())).Run(SKRect.Empty).Run();
        Assert.Equal<int>([3, 5], ran.Value);
    }

    [Fact]
    public void ACheckedMenuFlagSpeaksAsACheckedBoxWithoutAnExpansionState() {
        Property<Switched, bool> on = Property.Of(static (Switched model) => model.On);
        Group<Switched> section = new(new Field<Switched, bool>(on)) { Name = "Display" };
        Menu<Switched> menu = new([section], new Snapshot<Switched>([new Switched(On: true)], static (_, _) => unitIO));

        Seq<AccessibilityNode> nodes = ui.Open(menu, new SKSize(240f, 160f)).Spoken[RasterFixture.Pane].Flattened;
        AccessibilityNode heading = Assert.Single(nodes, static node => node.Role == AccessRole.Heading);
        AccessibilityNode box = Assert.Single(nodes, static node => node.Role == AccessRole.CheckBox);
        Assert.True(box.Phase.Has(StyleState.Chosen));
        Assert.True(box.Spoken.Expanded.IsNone);
        Assert.True(box.Frame.Top >= heading.Frame.Bottom);
        Assert.True(box.Frame.Height >= ui.Solved.Control);
    }

    [Fact]
    public void TabsTooNarrowForEveryItemKeepTheChosenOneAndOfferTheRest() {
        Seq<Key> items = [new Key.Named("one"), new Key.Named("two"), new Key.Named("three"), new Key.Named("four")];
        Key active = items[2];
        Tabs tabs = new(items.Map(static key => new Destination(key, new Item<Key>(key.Identifier))), new Bound<Key>(new Key.Named("tabs"), "Tabs", Some(active), static _ => unitIO));

        Seq<AccessibilityNode> shown = ui.Open(tabs, new SKSize(90f, 80f)).Spoken[RasterFixture.Pane].Flattened;
        Assert.Contains(shown, node => Shows(node, active));
        Assert.True(items.Exists(item => !shown.Exists(node => Shows(node, item))));
        Assert.Contains(shown, static node => node.Role == AccessRole.PopUpButton);
    }

    [Fact]
    public void ConfirmingTheFinalStepCannotFinishWithAnEarlierRefusal() {
        Key first = new Key.Ordinal(0u);
        Key last = new Key.Ordinal(1u);
        Atom<Seq<Unit>> finished = Atom(Seq<Unit>());
        Steps flow = new([
            new(first, new Item<Key>("Check")),
            new(last, new Item<Key>("Finish")),
        ], new Bound<Key>(s_current, "Current", Some(last), static _ => unitIO), Observe(finished)(unit)) {
            Valid = key => key == first ? Fault.Of(SkiaReason.Missing, first) : unit,
        };
        Mount shown = ui.Open(flow, new SKSize(360f, 180f));
        AccessibilityNode done = Assert.Single(shown.Spoken[RasterFixture.Pane].Flattened,
            static node => node.Role == AccessRole.Button && node.Phase.Has(StyleState.Primary));

        _ = Dispatch(shown, (new InputEvent.Perform(InputAction.Confirm, new EventTarget.Element(done.Key)), 1, None));

        Assert.True(done.Phase.Has(StyleState.Disabled));
        Assert.Empty(finished.Value);
    }

    // --- [ROWS]

    [Fact]
    public void NumericCollationBreaksTiesWithinEachGroup() {
        Context context = ui.Context;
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
        Table<TableRow> table = new(new Content<Seq<TableRow>>.Ready(items), static row => row.Key, columns) {
            Sort = new Bound<Seq<(Key Column, ListSortDirection Direction)>>(new Key.Named("sort"), "Sort",
                Some(Seq((groupCol, ListSortDirection.Ascending), (nameCol, ListSortDirection.Ascending))), static _ => unitIO),
        };

        Seq<View> drawn = Flattened(table.Drawn(context), context);
        View.List body = Assert.Single(drawn.OfType<View.List>());
        Assert.Equal<Key>([items[1].Key, items[2].Key, items[0].Key], body.Keys);
    }

    [Fact]
    public void AThirdHeaderPressRemovesTheSort() {
        Key colA = new Key.Named("a");
        const string Title = "Alpha";
        Atom<Seq<Edit<Seq<(Key Column, ListSortDirection Direction)>>>> sorts = Atom(Seq<Edit<Seq<(Key Column, ListSortDirection Direction)>>>());
        Func<View> draw = () => new Table<TableRow>(new Content<Seq<TableRow>>.Ready([new(new Key.Ordinal(0u), "one", "g")]), static row => row.Key,
            [new Column<TableRow>(colA, Title) { Width = new Sizing.Fixed(new StyleLength(120f)), Text = Some<Func<TableRow, string>>(static row => row.Name) }]) {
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

    [Fact]
    public void FilteringAnOutlineKeepsMatchingAncestorsAtTheirOriginalDepth() {
        TreeItem leafA = new("a", []);
        TreeItem leafB = new("b", []);
        TreeItem branch1 = new("branch-1", [leafA, leafB]);
        TreeItem leafC = new("c", []);
        TreeItem branch2 = new("branch-2", [leafC]);
        TreeItem root = new("root", [branch1, branch2]);

        HashSet<string> opened = ["root", "branch-1"];
        Seq<OutlineRow<TreeItem>> rows = OutlineRow<TreeItem>.Flatten(
            [root],
            static node => node.Children,
            static node => new Key.Named(node.Name),
            (node, _) => opened.Contains(node.Name),
            Some<Func<TreeItem, bool>>(static node => node.Name is "b" or "c"));

        Assert.Equal(
            Seq(("root", 0, DisclosureState.Open), ("branch-1", 1, DisclosureState.Open), ("b", 2, DisclosureState.Leaf), ("branch-2", 1, DisclosureState.Closed)),
            rows.Map(static row => (row.Item.Name, row.Depth, row.Disclosure)));
        Assert.Equal<Option<bool>>([true, true, None, false], rows.Map(static row => row.Disclosure.Expanded));
    }

    public static TheoryData<string, string, string[]> SearchHits
        => new() {
            { "cafe", "CAFÉ Latte", ["CAFÉ"] },
            { "r*me", "My Résumé File", ["R", "mé"] },
            { "file my", "My Résumé File", ["My", "File"] },
            { "cafe", "Espresso", [] },
        };

    [Theory]
    [MemberData(nameof(SearchHits))]
    public void SearchMarksOnlyTheMatchedCharactersWithoutRewritingTheSource(string query, string source, string[] expected) {
        Seq<Span> marked = Search.Of(query).Marked(source, CultureInfo.InvariantCulture);

        Assert.Equal(source, string.Concat(marked.Map(static span => span.Text)));
        Assert.Equal(expected, marked.Filter(static span => span.Role == Some(StyleRole.Mark)).Map(static span => span.Text), StringComparer.Ordinal);
    }

    // --- [TEXT]

    [Theory]
    [InlineData(1d, "1 sheet for Ada")]
    [InlineData(3d, "3 sheets for Ada")]
    public void AParentCultureTranslationReordersNamedArgumentsAroundAPlural(double count, string expected) {
        Messages messages = new(static (culture, _) => culture.Equals(CultureInfo.GetCultureInfo("en"))
            ? Some("{count, plural, one {# sheet} other {# sheets}} for {owner}")
            : None);

        Assert.Equal(expected, messages.Write(CultureInfo.GetCultureInfo("en-GB"), "{owner} has {count}", ("owner", "Ada"), (nameof(count), count)));
    }

    // --- [QUANTITIES]

    [Theory]
    [InlineData(1, 0)]
    [InlineData(2, 1)]
    [InlineData(3, 3)]
    public void AClosedMeasurementLabelsEachDistinctEdgeOnce(int vertices, int edges) {
        Seq<Vector2> points = Seq(Vector2.Zero, Vector2.UnitX, Vector2.UnitY).Take(vertices);
        Interaction.Navigate navigation = new(new Bound<PlotPlane>(RasterFixture.Pane, "View", Some<PlotPlane>(PlotPlane.Cartesian.Unit), static _ => unitIO));
        SeriesViewer<Key> viewer = new(navigation, [], identity) {
            Tool = new ViewerTool.Measure(new Bound<Seq<Vector2>>(RasterFixture.Pane, "Measure", Some(points), static _ => unitIO)) { Closed = true },
        };

        Assert.Equal(edges, Flattened(viewer, ui.Context).OfType<View.Mark>().Count(static mark => mark.Figure is Figure.Label));
    }

    // --- [COLLECTIONS]

    [Fact]
    public void AnAddCommandCannotRunForOnlyTheFirstOfTwoSelectedCollections() {
        Catalogued empty = new([]);
        Catalogued full = new([new Tagged("First", "a")]);
        Atom<Seq<Catalogued>> added = Atom(Seq<Catalogued>());
        Items<Catalogued, Tagged> items = new(Property.Of(static (Catalogued state) => state.Rows)) {
            Added = Some<Command<Catalogued>>(new Command<Catalogued>.Run(state => state.Rows.IsEmpty ? Fin.Succ(Observe(added)(state)) : s_refusal)),
        };
        Snapshot<Catalogued> selected = new([empty, full], static (_, _) => unitIO);

        Assert.True(Assert.IsType<CollectionView<Tagged>>(Form.Control(items, selected)).Added.IsNone);
        CollectionView<Tagged> allowed = Assert.IsType<CollectionView<Tagged>>(Form.Control(items, selected with { Targets = [empty] }));
        _ = Assert.Single(allowed.Added.ToSeq()).Run();
        Assert.Equal<Catalogued>([empty], added.Value);
    }

    [Theory]
    [InlineData(true, false)]
    [InlineData(false, true)]
    public void TabbedItemsOfferReorderingAndDismissalEachOnlyWhereAllowed(bool ordered, bool removable) {
        Seq<Key> keys = [new Key.Named("a"), new Key.Named("b")];
        Atom<Seq<Edit<Seq<Key>>>> edits = Atom(Seq<Edit<Seq<Key>>>());
        CollectionView<Key> tabs = new(new Bound<Seq<Key>>(RasterFixture.Pane, "Tabs", Some(keys), Observe(edits)) { Settable = true },
            key => new Item<Key>(key.Identifier) { Pinned = key == keys[0] }, identity) {
            Arrangement = new Arrangement.Tabs(),
            Chosen = new Bound<Selection>(new Key.Named("chosen"), "Chosen", Some<Selection>(new Selection.One(keys.Head)), static _ => unitIO) { Settable = true },
            Ordered = ordered,
            Removable = removable,
        };

        Seq<View> drawn = Flattened(tabs, ui.Context);
        Interaction.Choose choose = Assert.Single(drawn.Choose(static view => view.Behavior.Interaction).OfType<Interaction.Choose>());
        drawn.Filter(static view => view.Style.Role == Some(StyleRole.Dismiss))
            .Iter(view => Assert.IsType<Interaction.Press>(Assert.Single(view.Behavior.Interaction.ToSeq())).Run(SKRect.Empty).Run());
        Key later = new Key.Named("c");
        Assert.Equal<Seq<Key>>(removable ? [[keys[0], later]] : [], edits.Value.Map(edit => edit.Change(keys.Add(later)).ThrowIfFail()));
        Assert.Equal((ordered, removable), (choose.Ordered, choose.Removable));
        Assert.True(choose.Order.Exists(static order => order.Settable));
    }

    [Fact]
    public void ASearchTermFindsTheCardWithoutBecomingItsCaption() {
        Tagged wanted = new("Veil", "a");
        Tagged other = new("Glow", "b");
        CollectionView<Tagged> gallery = new(new Bound<Seq<Tagged>>(s_current, "Tiles", Some(Seq(wanted, other)), static _ => unitIO),
            item => new Item<Tagged>(item.Name) { Terms = item == wanted ? ["haze", "mist"] : ["light"] },
            static item => new Key.Named(item.Code)) {
            Find = Search.Of("MIST"),
            Arrangement = new Arrangement.Gallery(),
        };
        Seq<AccessibilityNode> nodes = ui.Open(gallery, new SKSize(480f, 320f)).Spoken[RasterFixture.Pane].Flattened;

        Assert.Equal(Some(wanted.Name), Assert.Single(nodes, node => Shows(node, new Key.Named(wanted.Code))).Spoken.Label);
        Assert.DoesNotContain(nodes, node => Shows(node, new Key.Named(other.Code)));
    }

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
            return keys.Map(key => Assert.Single(shown.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, key)).Frame)
                .Add(Assert.Single(shown.Spoken[RasterFixture.Pane].Flattened, static node => node.Role == AccessRole.List).Frame).Strict();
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
        float natural = Assert.Single(ordinary.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, keys[0])).Frame.Height;
        CollectionView<Key> compact = list with { Arrangement = rows with { Compact = true } };
        Mount initial = ui.Open(compact, size);
        CollectionView<Key> moved = compact with { Chosen = Some(selection with { Value = Some<Selection>(new Selection.One(Some(keys[27]))) }) };
        Mount settled = Show(initial, moved, NodaTime.Duration.FromMilliseconds(10)).Advance(NodaTime.Duration.FromSeconds(1)).Next;
        SKRect row = Assert.Single(settled.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, keys[27])).Frame;
        SKRect viewport = Assert.Single(settled.Spoken[RasterFixture.Pane].Flattened, static node => node.Role == AccessRole.List).VisibleFrame.IfNone(SKRect.Empty);

        Assert.Equal(72f, viewport.Height, 0.5f);
        Assert.True(row.Height > 0f && row.Height < natural);
        Assert.Equal(Assert.Single(initial.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, keys[0])).Frame.Height, row.Height, 0.5f);
        Assert.InRange(row.Top, viewport.Top, viewport.Bottom);
        Assert.InRange(row.Bottom, row.Top, viewport.Bottom);
    }

    [Fact]
    public void OpenSheetBodiesFollowTheirOwnersEvenWhenTheyWereChosenInReverse() {
        Seq<Tagged> rows = [new("First", "north"), new("Middle", "east"), new("Last", "south")];
        Selection.Many selection = new([new Key.Named(rows[2].Code), new Key.Named(rows[0].Code)]);
        Group<Tagged> detail = new(new Display<Tagged, View>(static (item, _) => Some<View>(new View.Text(item.Code))));
        CollectionView<Tagged> sheets = new(new Bound<Seq<Tagged>>(s_current, "Sheets", Some(rows), static _ => unitIO),
            item => new Item<Tagged>(item.Name) { Body = [detail] }, static item => new Key.Named(item.Code)) {
            Arrangement = new Arrangement.Sheets(SKMatrix.Identity, new StyleLength(120f), Factor.Unit, Limits.Open),
            Chosen = Some(new Bound<Selection>(new Key.Named(nameof(selection)), "Open", Some<Selection>(selection), static _ => unitIO) { Settable = true }),
        };
        Seq<AccessibilityNode> nodes = ui.Open(sheets, new SKSize(440f, 860f)).Spoken[RasterFixture.Pane].Flattened;
        SKRect first = Assert.Single(nodes, node => Shows(node, new Key.Named(rows[0].Code))).Frame;
        SKRect middle = Assert.Single(nodes, node => Shows(node, new Key.Named(rows[1].Code))).Frame;
        SKRect last = Assert.Single(nodes, node => Shows(node, new Key.Named(rows[2].Code))).Frame;
        SKRect north = Assert.Single(nodes, node => node.Spoken.Label == Some(rows[0].Code)).Frame;
        SKRect south = Assert.Single(nodes, node => node.Spoken.Label == Some(rows[2].Code)).Frame;

        Assert.True(first.Top < north.Top && north.Bottom <= middle.Top);
        Assert.True(last.Top < south.Top);
        Assert.DoesNotContain(nodes, node => node.Spoken.Label == Some(rows[1].Code));
    }

    public static TheoryData<View> ZeroWidthCards
        => [
            new Board<Key>([new Key.Ordinal(0), new Key.Ordinal(1)], static key => new Item<Key>(key.Identifier), identity, new StyleLength(0f)),
            new CollectionView<Key>(new Bound<Seq<Key>>(RasterFixture.Pane, "Tiles", Some<Seq<Key>>([new Key.Ordinal(0), new Key.Ordinal(1)]), static _ => unitIO),
                static key => new Item<Key>(key.Identifier), identity) { Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new StyleLength(0f)) } },
        ];

    [Theory]
    [MemberData(nameof(ZeroWidthCards), DisableDiscoveryEnumeration = true)]
    public void AZeroTileWidthKeepsCardsInOneColumn(View cards) {
        Seq<View.Grid> grids = toSeq(Flattened(cards, ui.Context).OfType<View.Grid>()).Strict();
        Assert.All(grids, static grid => Assert.Single(grid.Columns.Sizes));
        Assert.Equal<Key>([new Key.Ordinal(0), new Key.Ordinal(1)], grids.Bind(static grid => grid.Rows.Flatten()).Choose(static view => view.Key));
    }

    [Fact]
    public void OnlyTheOddSectionSpansItsLeadingTileAcrossBothColumns() {
        Seq<Key> keys = [new Key.Named("a"), new Key.Named("b"), new Key.Named("c"), new Key.Named("d"), new Key.Named("e")];
        CollectionView<Key> gallery = new(new Bound<Seq<Key>>(new Key.Named("tiles"), "Tiles", Some(keys), static _ => unitIO),
            key => new Item<Key>(key.Identifier) { Section = keys.Take(3).Exists(taken => taken == key) ? "Paper" : "Glass" }, identity) {
            Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new StyleLength(96f)) },
        };
        Mount mount = ui.Open(gallery, new SKSize(250f, 640f));
        Seq<SKRect> tiles = keys.Map(key => Assert.Single(mount.Spoken[RasterFixture.Pane].Flattened, node => Shows(node, key)).Frame).Strict();

        Assert.Equal(tiles[1].Left, tiles[0].Left, 0.5f);
        Assert.Equal(tiles[2].Right, tiles[0].Right, 0.5f);
        Assert.True(tiles[0].Bottom <= tiles[1].Top);
        Assert.Equal(tiles[1].Top, tiles[2].Top, 0.5f);
        Assert.True(tiles[3].Right <= tiles[4].Left);
        Assert.Equal(tiles[3].Top, tiles[4].Top, 0.5f);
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
        Seq<View> drawn = Flattened(list.Drawn(ui.Context), ui.Context);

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

        Assert.Equal(2, Flattened(list.Drawn(ui.Context), ui.Context).Count(static view => view.Style.Role == Some(StyleRole.Divider)));
        Assert.Equal(0, Flattened((list with { Arrangement = new Arrangement.List() }).Drawn(ui.Context), ui.Context)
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
        Seq<View> drawn = Flattened(list.Drawn(ui.Context), ui.Context);
        View well = Assert.Single(drawn, static view => view.Style.Role == Some(StyleRole.Well));
        Figure.Region share = Assert.Single(Flattened(well, ui.Context).OfType<View.Mark>().Select(static mark => mark.Figure).OfType<Figure.Region>());

        Assert.Equal(Some((0f, 0.75f)), share.First.Map(static span => (span.From, span.To)));
        Assert.Empty(drawn.OfType<ProgressIndicator>());
        Assert.Contains("Due 03:11", Texts(drawn), StringComparer.Ordinal);
        Assert.Contains("Retry last", Texts(drawn), StringComparer.Ordinal);
        Assert.DoesNotContain("Rename", Texts(drawn), StringComparer.Ordinal);
    }
}
