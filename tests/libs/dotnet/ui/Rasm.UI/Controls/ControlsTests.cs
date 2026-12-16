using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.UI.Accessibility;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Controls;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ControlsTests {

    // --- [FIXTURES]

    private static readonly Key s_pane = new Key.Named("pane");

    private static bool Shows(AccessibilityNode node, Key key) => node.Key is Key.Path { Segments: var path } && path.Last == Some(key);

    private static readonly Key s_current = new Key.Named("current");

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

    private static Bound<Key> Current(Key at) => new(s_current, "Current", Some(at), static _ => unitIO);

    private static Seq<string> Texts(Seq<View> views) => views.Choose(static view => view.Case<View.Text>()).Map(static text => text.Content);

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

    private static Bound<T> Measured<T>(T value, Scale scale) where T : notnull
        => new(new Key.Named("bar"), "Bar", Some(value), static _ => unitIO) { Domain = new Domain<T>.Measured(scale), Settable = true };

    private static Part.Drag<T> Dragged<T>(Bar<T> bar, Context context) where T : notnull
        => Flattened(bar, context).Choose(static view => view.Behavior.Part).OfType<Part.Drag<T>>().First();

    private static T Moved<T>(Part.Drag<T> drag, T value, uint thumb, float share) where T : notnull
        => drag.Grips.Moved(value, [new Grip(new Key.Ordinal(thumb), new Vector2(share, 0.5f))], KeyModifiers.None).Value;

    // --- [OVERFLOW]

    [Fact]
    public void TabsTooNarrowForEveryItemKeepTheChosenOneAndOfferTheRest() {
        using Shaping shaping = new();
        Seq<Key> items = [new Key.Named("one"), new Key.Named("two"), new Key.Named("three"), new Key.Named("four")];
        Key active = items[2];
        Tabs tabs = new(items, static key => new Item<Key>(key.Identifier), new Bound<Key>(new Key.Named("tabs"), "Tabs", Some(active), static _ => unitIO));

        Seq<AccessibilityNode> shown = Mount.Over(new Stage(SKRect.Create(90f, 40f), 1f), ThemeTests.Solved(ThemeTests.Appearance(shaping)), shaping)
            .Show([new PaneContent(s_pane, new Place.Floating(UnitPoint.Start), Tier.Panel, tabs) { Width = Sizing.Fill }], NodaTime.Duration.Zero)
            .ThrowIfFail().Next.Spoken[s_pane].Flattened;
        Assert.Contains(shown, node => Shows(node, active));
        Assert.True(items.Exists(item => !shown.Exists(node => Shows(node, item))));
        Assert.Contains(shown, static node => node.Role == AccessRole.PopUpButton);
    }

    // --- [PAGES]

    [Fact]
    public void StepsRefusesUnknownCurrentGatesInvalidStepAndShowsCompletedSummary() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Key s1 = new Key.Named("s1");
        Key s2 = new Key.Named("s2");

        Steps missing = new([new Step(s1, "One", new View.Layers())], Current(new Key.Named("unknown")), unitIO);
        View.Text refused = Assert.Single(Flattened(missing.Drawn(context), context).Choose(static view => view.Case<View.Text>()));
        Assert.Contains(UIReason.Missing.Message, refused.Content, StringComparison.Ordinal);
        Assert.Contains(StyleState.Refused, refused.Style.States);

        Steps firstPage = new([new Step(s1, "Step One", new View.Text("Body 1")), new Step(s2, "Step Two", new View.Text("Body 2"))], Current(s1), unitIO);
        Assert.Contains("Body 1", Texts(Flattened(firstPage.Drawn(context), context)), StringComparer.Ordinal);

        Steps gated = new(
            [
                new Step(s1, "Step One", new View.Text("Body 1")) { Summary = Some("Done 1") },
                new Step(s2, "Step Two", new View.Text("Body 2")) { Valid = Fault.Of(UIReason.Missing, "required") },
            ],
            Current(s2),
            unitIO);
        Seq<View> view = Flattened(gated.Drawn(context), context);
        Assert.Contains("Done 1", Texts(view), StringComparer.Ordinal);
        View finishButton = view.Find(static node => node.Style.Role == Some(StyleRole.Button) && node.Style.States.Contains(StyleState.Primary))
            .IfNone(static () => throw new InvalidOperationException("Finish button missing"));
        Assert.Contains(StyleState.Disabled, finishButton.Style.States);
    }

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

    // --- [FLATTENING]

    [Fact]
    public void OutlinerFlattenRespectsCollapseDepthAndAncestorRetention() {
        TreeItem leafA = new("a", []);
        TreeItem leafB = new("b", []);
        TreeItem branch1 = new("branch-1", [leafA, leafB]);
        TreeItem leafC = new("c", []);
        TreeItem branch2 = new("branch-2", [leafC]);
        TreeItem root = new("root", [branch1, branch2]);

        HashSet<string> opened = ["root", "branch-1"];
        Seq<OutlineRow<TreeItem>> rows = Outliner.Flatten(
            [root],
            static node => node.Children,
            static node => new Key.Named(node.Name),
            node => opened.Contains(node.Name),
            static node => node.Name is "b" or "c");

        Assert.Equal(
            Seq(("root", 0, Some(value: true)), ("branch-1", 1, Some(value: true)), ("b", 2, None), ("branch-2", 1, Some(value: false))),
            rows.Map(static row => (row.Item.Name, row.Depth, row.Open)));
    }

    // --- [SEARCH]

    [Fact]
    public void SearchFoldsCaseAndDiacriticsSupportsWildcardsAndConservesMarkedText() {
        CultureInfo culture = CultureInfo.InvariantCulture;
        Search accented = Search.Of("cafe");
        Assert.True(accented.Matches("CAFÉ Latte", culture));
        Assert.False(accented.Matches("Espresso", culture));

        Search wildcard = Search.Of("r*me");
        Assert.True(wildcard.Matches("Résumé", culture));
        Seq<Span> marked = wildcard.Marked("My Résumé File", culture);
        Assert.Equal("My Résumé File", string.Concat(marked.Map(static span => span.Text)), StringComparer.Ordinal);
        Assert.Equal(2, marked.Filter(static span => span.Role == Some(StyleRole.Mark)).Count);

        Seq<Span> unmatched = wildcard.Marked("Plain Text", culture);
        Span single = Assert.Single(unmatched);
        Assert.Equal("Plain Text", single.Text, StringComparer.Ordinal);
        Assert.True(single.Role.IsNone);
    }

    // --- [GRIPS]

    [Fact]
    public void TimelineMovesClipAndPointGripsAndSimultaneousEdgeDragPreservesBothEnds() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(new AxisRange(0f, 100f)));
        Lens<ClipItem, Cue> timed = Lens<ClipItem, Cue>.New(static item => item.Cue, static value => item => item with { Cue = value });
        ClipItem clip = new("c1", new Cue.Clip(new AxisRange(10f, 20f)));
        ClipItem mark = new("p1", new Cue.Point(50f) { Role = StyleRole.Handle });
        Lane<ClipItem> lane = new(new Key.Named("lane"), "Audio", [clip, mark]);
        Timeline<ClipItem> timeline = new(plane, new Bound<Seq<Lane<ClipItem>>>(new Key.Named("lanes"), "Lanes", Some(Seq(lane)), static _ => unitIO) { Settable = true },
            static item => new Key.Named(item.Id), timed);

        Part.Drag<Seq<ClipItem>> handles = Flattened(timeline.Drawn(context), context).Choose(static view => view.Behavior.Part).OfType<Part.Drag<Seq<ClipItem>>>().First();

        (Seq<ClipItem> shifted, _) = handles.Grips.Moved(
            [clip, mark],
            [
                new Grip(new Key.Ordinal(0u), new Vector2(35f, 0.5f)),
                new Grip(new Key.Ordinal(4u), new Vector2(90f, 0.5f)),
                new Grip(new Key.Ordinal(3u), new Vector2(70f, 0.5f)),
            ],
            KeyModifiers.None);
        Assert.Equal(new Cue.Clip(new AxisRange(30f, 40f)), shifted[0].Cue);
        Assert.Equal(new Cue.Point(70f) { Role = StyleRole.Handle }, shifted[1].Cue);

        (Seq<ClipItem> simultaneousRight, _) = handles.Grips.Moved(
            [clip, mark],
            [
                new Grip(new Key.Ordinal(1u), new Vector2(25f, 0.5f)),
                new Grip(new Key.Ordinal(2u), new Vector2(35f, 0.5f)),
            ],
            KeyModifiers.None);
        Assert.Equal(new Cue.Clip(new AxisRange(25f, 35f)), simultaneousRight[0].Cue);

        (Seq<ClipItem> simultaneousLeft, _) = handles.Grips.Moved(
            [clip, mark],
            [
                new Grip(new Key.Ordinal(2u), new Vector2(8f, 0.5f)),
                new Grip(new Key.Ordinal(1u), new Vector2(2f, 0.5f)),
            ],
            KeyModifiers.None);
        Assert.Equal(new Cue.Clip(new AxisRange(2f, 8f)), simultaneousLeft[0].Cue);
    }

    // --- [LAYOUT_AND_WIRING]

    [Fact]
    public void NodeGraphSugiyamaLayoutIsDeterministicAndPortWiringRespectsAcceptsAndMany() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Key n1 = new Key.Named("n1");
        Key n2 = new Key.Named("n2");
        Key n3 = new Key.Named("n3");
        Key outPort = new Key.Named("out");
        Key inSingle = new Key.Named("in-single");
        Key inMany = new Key.Named("in-many");
        Key inOther = new Key.Named("in-other");

        Seq<Wire> wires = [new(new Socket(n1, outPort), new Socket(n2, inSingle))];
        Atom<Seq<Edit<Seq<Wire>>>> rewired = Atom(Seq<Edit<Seq<Wire>>>());
        PlotPlane.Cartesian plane = new(new Axis.Linear(new AxisRange(0f, 400f)), new Axis.Linear(new AxisRange(0f, 300f)));
        Seq<GraphNode> nodes = [
            new(n1, n1.Identifier) { Outputs = [new Port(outPort, new DataSeries(0))] },
            new(n2, n2.Identifier) { Inputs = [new Port(inSingle, new DataSeries(0)), new Port(inMany, new DataSeries(0)) { Many = true }, new Port(inOther, new DataSeries(1))] },
            new(n3, n3.Identifier) { Outputs = [new Port(outPort, new DataSeries(0))] },
        ];
        NodeGraph Make(Seq<Wire> current)
            => new(nodes, new Vector2(80f, 24f), new Part.Navigate(new Bound<PlotPlane>(new Key.Named("view"), "View", Some<PlotPlane>(plane), static _ => unitIO))) {
                Wires = new Bound<Seq<Wire>>(new Key.Named("wires"), "Wires", Some(current), Observe(rewired)) { Settable = true },
            };

        Assert.Equal(Make(wires).Layered, Make(wires).Layered);

        Seq<Drop> drops = Flattened(Make(wires).Drawn(context), context).Choose(static view => view.Behavior.Drop);
        Transfer fromN3 = new Transfer.Keys([Seq(n3, outPort)]);
        Seq<IO<Unit>> accepted = drops.Choose(drop => drop.Accepted(fromN3, None, Placement.Inside).ToOption());
        Assert.True(accepted.Count >= 2);
        accepted.Head.IfSome(static effect => effect.Run());
        Wire wired = Assert.Single(Latest(rewired, []));
        Assert.Equal(new Wire(new Socket(n3, outPort), new Socket(n2, inSingle)), wired);
    }

    // --- [HUNKS]

    [Fact]
    public void DiffDrawnPairsOrderedHunksWithLinkedScroll() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        CodeView left = new(["a", "b", "c", "d"]);
        CodeView right = new(["a", "B1", "B2", "c", "d"]);
        Key diffKey = new Key.Named("diff");
        Diff diff = new(left, right, [(1..2, 1..3)]) { Key = diffKey };

        Seq<View> view = Flattened(diff.Drawn(context), context);
        Seq<View.Scroll> linked = view.Choose(static node => node.Case<View.Scroll>()).Filter(scroll => scroll.Rules.Follows == Some(Seq(diffKey)));
        Assert.Equal(2, linked.Count);
        Seq<View.List> panes = view.Choose(static node => node.Case<View.List>());
        Assert.Equal(2, panes.Count);
        Assert.Equal(panes[0].Keys.Count, panes[1].Keys.Count);
        Assert.Equal(5, panes[0].Keys.Count);

        Diff unsorted = new(left, right, [(3..4, 4..5), (1..2, 1..3)]) { Key = diffKey };
        Seq<View.List> unsortedPanes = Flattened(unsorted.Drawn(context), context).Choose(static node => node.Case<View.List>());
        Assert.Equal(2, unsortedPanes.Count);
        Assert.Equal(5, unsortedPanes[0].Keys.Count);
        Assert.Equal(5, unsortedPanes[1].Keys.Count);
    }

    // --- [MARKDOWN]

    [Fact]
    public void DocumentViewDrawnRendersMarkdownBlocksInlinesLinksAndPipeTables() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Atom<Seq<Uri>> followed = Atom(Seq<Uri>());
        const string Markdown = """
            # Main Title

            Hello *italic* **bold** `code` and [docs](https://example.com/guide).

            ```csharp
            int x = 1;
            ```

            - alpha
            - beta

            | Col | Val |
            | --- | --: |
            | A   |   1 |
            """;
        DocumentView doc = new(Markdown) {
            Followed = Some(Observe(followed)),
            Tokens = static (lang, line) => [new Span(line) { Role = lang == Some("csharp") ? Some(StyleRole.Accent) : None }],
        };

        Seq<View> all = Flattened(doc.Drawn(context), context);
        Assert.True(all.Exists(static view => view.Case<View.Text>().Exists(static text => text.Role == TypeRole.Title)));
        Assert.True(all.Exists(static view => view.Case<View.Grid>().Exists(static grid => grid.Spoken.Role == Some(AccessRole.Grid))));
        Assert.True(all.Exists(static view => view.Spoken.Role == Some(AccessRole.List)));

        Seq<Span> allSpans = all.Choose(static view => view.Case<View.Text>()).Bind(static text => text.Spans);
        Assert.True(allSpans.Exists(static span => span.Role == Some(StyleRole.Emphasis) && string.Equals(span.Text, "italic", StringComparison.Ordinal)));
        Assert.True(allSpans.Exists(static span => span.Role == Some(StyleRole.Strong) && string.Equals(span.Text, "bold", StringComparison.Ordinal)));
        Assert.True(allSpans.Exists(static span => span.Role == Some(StyleRole.Accent) && string.Equals(span.Text, "int x = 1;", StringComparison.Ordinal)));

        Span linkSpan = allSpans.Find(static span => span.Role == Some(StyleRole.Link)).IfNone(static () => throw new InvalidOperationException("Link span missing"));
        Part.Press linkPress = Assert.IsType<Part.Press>(linkSpan.Part.IfNone(static () => throw new InvalidOperationException()));
        linkPress.Run(SKRect.Empty).Run();
        Assert.Equal(new Uri("https://example.com/guide"), Assert.Single(followed.Value));
    }

    // --- [NUMBERS]

    [Fact]
    public void AValueTypedBeyondTheUsualRangeDoesNotStretchTheTrack() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Scale scale = Scale.Free.Within(-10d, 10d) with { Usual = Some((-4d, 4d)) };
        Part.Drag<double> bar = Dragged(new Bar<double>(Measured(9d, scale)), context);

        Gen.Int[0, 64].Sample(sample => Assert.Equal(sample / 8d - 4d, Moved(bar, 9d, 0u, sample / 64f), 1e-5d), threads: 1);
    }

    [Fact]
    public void AnUnboundedTrackMovesInBothDirectionsAroundItsCurrentValue() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Part.Drag<double> bar = Dragged(new Bar<double>(Measured(-13d, Scale.Free)), context);

        double lower = Moved(bar, -13d, 0u, 0.25f);
        double upper = Moved(bar, -13d, 0u, 0.75f);
        Assert.True(double.IsFinite(lower) && lower < -13d && -13d < upper && double.IsFinite(upper));
    }

    [Fact]
    public void ASecondConfirmationClampsTypedOverflowWithoutPublishingTheFirstAttempt() {
        using Shaping shaping = new();
        Atom<Seq<Edit<double>>> changes = Atom(Seq<Edit<double>>());
        Bound<double> gain = new(new Key.Named("gain"), "Gain", Some(1d), Observe(changes)) {
            Domain = new Domain<double>.Measured(Scale.Free.Within(-8d, 8d)),
            Settable = true,
        };
        Mount shown = Shown(Mount.Over(new Stage(SKRect.Create(400f, 300f), 1f), ThemeTests.Solved(ThemeTests.Appearance(shaping)), shaping), new Bar<double>(gain), 0);
        InputEvent.Perform confirm = new(Act.Confirm, new Target.Focused());
        Mount refused = Send(shown,
            (new InputEvent.Perform(Act.Next, new Target.Focused()), 1, None),
            (new InputEvent.Pressed('9'), 2, None),
            (confirm, 3, None));
        Assert.DoesNotContain(changes.Value, static edit => edit.Phase == EditPhase.Commit);
        _ = Send(refused, (confirm, 4, None));

        Edit<double> committed = Assert.Single(changes.Value.Filter(static edit => edit.Phase == EditPhase.Commit));
        Assert.Equal(8d, committed.Change(1d).ThrowIfFail());
    }

    [Fact]
    public void TypedPercentagesAreRelativeToTheRangeInsteadOfThePreviousValue() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Atom<Seq<Edit<double>>> changes = Atom(Seq<Edit<double>>());
        Scale scale = Scale.Free.Within(-10d, 30d);
        Bound<double> bound = new(new Key.Named("gain"), "Gain", Some(12d), Observe(changes)) {
            Domain = new Domain<double>.Measured(scale),
            Settable = true,
        };
        View.Opening opening = Assert.Single(Flattened(new Bar<double>(bound), context).OfType<View.Opening>(), static face => face.Trigger is Trigger.Typed);
        TextField entry = Assert.IsType<TextField>(opening.Opened.Value);
        _ = entry.Value.Write(EditPhase.Commit, "25%").Run();

        Assert.Equal(0d, Assert.Single(changes.Value).Change(12d).ThrowIfFail(), 1e-5d);
    }

    [Fact]
    public void OrderedThumbsCannotPassTheirNeighbours() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Scale domain = Scale.Free.Within(0d, 100d);
        Part.Drag<Seq<double>> dual = Dragged(new Bar<Seq<double>>(Measured(Seq(20d, 60d), domain with { Step = 5d })), context);
        Assert.Equal(Seq(60d, 60d), Moved(dual, Seq(20d, 60d), 0u, 0.83f));

        Part.Drag<Seq<double>> descending = Dragged(new Bar<Seq<double>>(Measured(Seq(80d, 20d), domain with { Step = 5d })), context);
        Assert.Equal(Seq(80d, 30d), Moved(descending, Seq(80d, 20d), 1u, 0.3f));
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(-5d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void BarIgnoresNonPositiveOrNonFiniteStepWithoutOverflow(double badStep) {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Bar<double> bar = new(Measured(42.5d, Scale.Free.Within(0d, 100d) with { Step = badStep }));
        View drawn = bar.Drawn(context);
        Assert.DoesNotContain(StyleState.Refused, drawn.Style.States);
        Assert.Equal(55.25d, Moved(Dragged(bar, context), 42.5d, 0u, 0.5525f), 1e-4);
    }

    // --- [FORMS]

    [Fact]
    public void FormLinkedVectorScalesProportionallyAndSkipsReadOnly() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Scaled held = new(new Extent(2d, 4d, 6d));
        Atom<Seq<Edit<Scaled>>> edits = Atom(Seq<Edit<Scaled>>());
        Property<Scaled, Extent> scale = Property.Of<Scaled, Extent>(static model => model.Scale);
        Property<Scaled, Extent> doubled = Property.Of<Scaled, Extent>(static model => model.Doubled);
        Form<Scaled> form = new(new Snapshot<Scaled>([held], (_, edit) => Observe(edits)(edit)), new Group<Scaled>(new Field<Scaled, Extent>(scale), new Field<Scaled, Extent>(doubled))) {
            Layout = new SessionLayout(new Key.Named("form")) { Linked = [scale.Key, doubled.Key] },
        };

        Seq<View> drawn = Flattened(form.Drawn(context), context);
        Toggle link = Assert.Single(drawn.OfType<Toggle>().DistinctBy(static toggle => toggle.Value.Key));
        Assert.Equal(new Key.Named(nameof(SessionLayout.Linked)).Under(scale.Key), link.Value.Key);
        Assert.Single(drawn.OfType<Reading<Extent>>().DistinctBy(static reading => reading.Value.Key));

        Assert.Single(drawn.OfType<Bar<Extent>>().DistinctBy(static bar => bar.Value.Key)).Value.Write(EditPhase.Commit, new Extent(6d, 4d, 6d)).Run();
        Assert.Equal(new Extent(6d, 12d, 18d), edits.Value.Last.ToFin(Fault.Of(UIReason.Missing, scale.Key)).Bind(edit => edit.Change(held)).Map(static model => model.Scale).ThrowIfFail());
    }

    [Fact]
    public void FormFiltersByLabelAndReadoutUnfoldsMatchingGroupAndPinsFields() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Snapshot<Exposed> state = new([new Exposed(42d, "secret-token", "full")], static (_, _) => unitIO);
        Field<Exposed, double> exposure = new(Property.Of<Exposed, double>(static model => model.Exposure));
        Group<Exposed> general = new(exposure, new Field<Exposed, string>(Property.Of<Exposed, string>(static model => model.Opacity)));
        Group<Exposed> advanced = new(new Field<Exposed, string>(Property.Of<Exposed, string>(static model => model.Note))) { Name = "Advanced", Folded = true };

        Form<Exposed> filtered = new(state, general, advanced) { Layout = new SessionLayout(new Key.Named("form")), Filter = Search.Of("secret") };
        Seq<string> texts = Texts(Flattened(filtered.Drawn(context), context));
        Assert.Contains("Advanced", texts, StringComparer.Ordinal);
        Assert.Contains("Note", texts, StringComparer.Ordinal);
        Assert.DoesNotContain("Opacity", texts, StringComparer.Ordinal);

        Form<Exposed> pinned = new(state, general) { Layout = new SessionLayout(new Key.Named("form")) { Pinned = [exposure.Property.Key] } };
        Assert.True(Flattened(pinned.Drawn(context), context).Exists(static view => view.Style.Role == Some(StyleRole.Pin)));
    }

    [Fact]
    public void ChoosingAFrameWritesTheTouchedOrderBackToTheCollection() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Catalogued start = new([new Tagged("A", "a"), new Tagged("B", "b"), new Tagged("C", "c")]) { Chosen = [new Key.Named("c")] };
        Atom<Seq<Edit<Catalogued>>> changes = Atom(Seq<Edit<Catalogued>>());
        Items<Catalogued, Tagged> frames = new(Property.Of(static (Catalogued state) => state.Rows)) {
            Selected = Some<Field<Catalogued>>(new Field<Catalogued, Seq<Key>>(Property.Of(static (Catalogued state) => state.Chosen))),
            Arrangement = new Arrangement.Frames(),
        };
        Form<Catalogued> form = new(new Snapshot<Catalogued>([start], (_, edit) => Observe(changes)(edit)), new Group<Catalogued>(frames));
        Elements<Tagged> strip = Assert.Single(Flattened(form, context).OfType<Elements<Tagged>>());
        Bound<Selection> selection = Assert.Single(strip.Chosen.ToSeq());
        Selection current = Assert.Single(selection.Value.ToSeq());
        Seq<Key> keys = start.Rows.Map(strip.Identity);
        _ = selection.Write(EditPhase.Commit, current.Pressed(keys, new Key.Named("a"), KeyModifiers.Primary, clicked: true)).Run();

        Catalogued edited = Assert.Single(changes.Value).Change(start).ThrowIfFail();
        Assert.Equal<Key>([new Key.Named("c"), new Key.Named("a")], edited.Chosen);
        Assert.Equal(start.Rows, edited.Rows);
    }

    [Fact]
    public void AnUnnamedReadOnlyTimelineFollowsTheStripWithoutAddingAnotherVerticalScroller() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Lane<ClipItem> lane = new(new Key.Named("track"), string.Empty, [new ClipItem("beat", new Cue.Point(0.5f))]);
        Seq<Key> strip = [new Key.Named("frames")];
        Timeline<ClipItem> timeline = new(PlotPlane.Track.Unit(PhysicalAxis.Horizontal),
            new Bound<Seq<Lane<ClipItem>>>(lane.Key, "Lane", Some(Seq(lane)), static _ => unitIO),
            static item => new Key.Named(item.Id), Lens<ClipItem, Cue>.New(static item => item.Cue, static cue => item => item with { Cue = cue })) {
            Follows = Some(strip),
            Ends = Some(("Start", "End")),
        };
        Seq<View> views = Flattened(timeline, context);
        Assert.DoesNotContain(views, static view => view is View.Scroll scroll && scroll.Axis == PhysicalAxis.Vertical);
        Assert.Contains(views, view => view is View.Scroll scroll && scroll.Rules.Follows == Some(strip));
        Assert.Contains("End", Texts(views), StringComparer.Ordinal);
    }

    [Fact]
    public void ATranslatedClauseCanMoveANameAcrossAPluralizedCount() {
        Messages words = new(static (culture, _) => culture.Name == "en" ? Some("{count, plural, one {# sheet} other {# sheets}} for {owner}") : None);

        Assert.Equal("2 sheets for Ada", words.Write(CultureInfo.GetCultureInfo("en-GB"), "caption", ("owner", "Ada"), ("count", 2)));
    }


    private sealed record TableRow(string Id, string Name, string Group);

    private sealed record TreeItem(string Name, Seq<TreeItem> Children);

    private sealed record ClipItem(string Id, Cue Cue);

    [Fact]
    public void ItemNameFormatsValueWithTheHostCulture()
        => Assert.Equal("1,5", Item.Named(unit, 1.5d).In(CultureInfo.GetCultureInfo("de-DE")).Name);

    internal sealed record Tagged(string Name, [property: System.ComponentModel.DataAnnotations.Key] string Code);

    internal sealed record Catalogued(Seq<Tagged> Rows) {
        public Seq<Key> Chosen { get; init; }
    }

    internal sealed record Extent(double X, double Y, double Z);

    internal sealed record Scaled(Extent Scale) {
        public Extent Doubled => new(Scale.X * 2d, Scale.Y * 2d, Scale.Z * 2d);
    }

    internal sealed record Exposed(double Exposure, string Note, string Opacity);
}
