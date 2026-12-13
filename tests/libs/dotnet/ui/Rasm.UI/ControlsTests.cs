using System.Globalization;
using System.Numerics;
using Rasm.Testing;
using Rasm.UI.Automation;
using Rasm.UI.Controls;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.UI.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ControlsTests {

    // --- [FIXTURES]

    private static readonly Host s_host = CoreStateTests.DefaultHost(size: new SKSize(400f, 300f));
    private static readonly SKSizeI s_tileSize = new(16, 16);

    private static SKImage SolidImage(SKColor color, int width = 8, int height = 8) {
        using SKSurface surface = SKSurface.Create(new SKImageInfo(width, height, SKColorType.Rgba8888, SKAlphaType.Premul));
        surface.Canvas.Clear(color);
        return surface.Snapshot();
    }

    private static Seq<View> DirectChildren(View view)
        => view.Switch(
            box: static _ => [],
            flex: static flex => flex.Children,
            grid: static grid => grid.Rows.Flatten(),
            lazy: static lazy => toSeq(lazy.Realized.Values),
            overlay: static overlay => overlay.Base.Cons(overlay.Above),
            layer: static layer => [layer.Content],
            choice: static choice => choice.Alternatives,
            scroll: static scroll => [scroll.Content],
            plot: static plot => plot.Children,
            pin: static pin => [pin.Content],
            mark: static _ => [],
            text: static _ => [],
            glyph: static _ => [],
            image: static _ => [],
            slot: static _ => []);

    private static Seq<View> Flatten(View root)
        => Seq(root) + DirectChildren(root).Bind(Flatten);

    private static Seq<LayoutNode> Flatten(LayoutNode root)
        => Seq(root) + root.Children.Bind(Flatten);

    private static Seq<string> AllTexts(View root)
        => Flatten(root).Choose(static view => Optional(view as View.Text)).Map(static text => string.Concat(text.Spans.Map(static span => span.Text)));

    private static Mount Send(Mount mount, params (InputEvent Event, int At, Func<View>? Rebuild)[] steps)
        => steps.Aggregate(mount, static (current, step) => {
            Mount next = current.Receive(step.Event, NodaTime.Duration.FromMilliseconds(step.At));
            next.Output.Effects.Iter(static effects => effects.Iter(static effect => effect.Run()));
            return step.Rebuild is { } rebuild ? next.Show(rebuild(), NodaTime.Duration.FromMilliseconds(step.At + 1)).ThrowIfFail() : next;
        });

    private static Func<T, IO<Unit>> Observe<T>(Atom<Seq<T>> events) where T : notnull
        => value => events.SwapIO(prior => prior.Add(value)).Map(unit);

    private static T Latest<T>(Atom<Seq<Edit<T>>> events, T initial)
        => events.Value.Rev().Choose(static edit => edit.Value).Head.IfNone(initial);

    private static InputEvent.Pointer PointerEvent(EditPhase phase, SKPoint at, int clicks = 1)
        => new(Edit.Of(phase, new PointerSample(at)), clicks);

    // --- [TILE_CACHE]

    [Fact]
    public void TileCacheTracksRevisionsReleasesStaleAndEvictedImages() {
        Key a = new Key.Named("a");
        Key b = new Key.Named("b");
        using SKImage imgA1 = SolidImage(SKColors.Red);
        using SKImage imgA2 = SolidImage(SKColors.Green);
        using SKImage imgB = SolidImage(SKColors.Blue);

        (TileCache<string> cache1, Seq<Tile<string>> wanted1, Seq<SKImage> released1) =
            new TileCache<string>().Requested([(a, "alpha"), (b, "beta")], s_tileSize);
        Assert.Equal(2, wanted1.Count);
        Assert.Empty(released1);

        (TileCache<string> cache2, Seq<SKImage> released2) = cache1.Arrived(wanted1[0], imgA1);
        Assert.Empty(released2);
        Assert.Equal(Some(imgA1), cache2.Shown(a).Current);

        (TileCache<string> cache3, Seq<Tile<string>> wanted3, Seq<SKImage> released3) =
            cache2.Requested([(a, "alpha"), (b, "beta")], s_tileSize);
        Assert.Empty(wanted3);
        Assert.Empty(released3);

        (TileCache<string> cache4, Seq<SKImage> released4) = cache3.Arrived(wanted1[1], imgB);
        Assert.Empty(released4);

        TileCache<string> reloaded = cache4.Reloaded;
        (TileCache<string> cache5, Seq<Tile<string>> wanted5, Seq<SKImage> released5) =
            reloaded.Requested([(a, "alpha")], s_tileSize);
        Tile<string> reloadedA = Assert.Single(wanted5);
        Assert.Equal(a, reloadedA.Key);
        SKImage evicted = Assert.Single(released5);
        Assert.Same(imgB, evicted);

        (TileCache<string> cache6, Seq<SKImage> staleReleased) = cache5.Arrived(wanted1[0], imgA2);
        Assert.Same(imgA2, Assert.Single(staleReleased));
        Assert.Equal(Some(imgA1), cache6.Shown(a).Current);

        (TileCache<string> cache7, Seq<SKImage> replaced) = cache6.Arrived(reloadedA, imgA2);
        Assert.Same(imgA1, Assert.Single(replaced));
        Assert.Equal(Some(imgA2), cache7.Shown(a).Current);
    }

    // --- [SEARCH_AND_ROWS]

    [Fact]
    public void SearchFoldsCaseAndDiacriticsSupportsWildcardsAndConservesMarkedText() {
        CultureInfo culture = CultureInfo.InvariantCulture;
        Search accented = new("cafe");
        Assert.True(accented.Matches("CAFÉ Latte", culture));
        Assert.False(accented.Matches("Espresso", culture));

        Search wildcard = new("r*me");
        Assert.True(wildcard.Matches("Résumé", culture));
        Seq<Span> marked = wildcard.Marked("My Résumé File", culture);
        Assert.Equal("My Résumé File", string.Concat(marked.Map(static span => span.Text)), StringComparer.Ordinal);
        Assert.Equal(2, marked.Filter(static span => span.Role == Some(StyleRole.Mark)).Count);

        Seq<Span> unmatched = wildcard.Marked("Plain Text", culture);
        Span single = Assert.Single(unmatched);
        Assert.Equal("Plain Text", single.Text, StringComparer.Ordinal);
        Assert.True(single.Role.IsNone);
    }

    [Fact]
    public void RowFlattenRespectsCollapseDepthAndAncestorRetention() {
        TreeItem leafA = new("a", []);
        TreeItem leafB = new("b", []);
        TreeItem branch1 = new("branch-1", [leafA, leafB]);
        TreeItem leafC = new("c", []);
        TreeItem branch2 = new("branch-2", [leafC]);
        TreeItem root = new("root", [branch1, branch2]);

        HashSet<string> opened = ["root", "branch-1"];
        Seq<Row<TreeItem>> rows = Row.Flatten(
            [root],
            static node => node.Children,
            static node => new Key.Named(node.Name),
            node => opened.Contains(node.Name),
            static node => node.Name is "b" or "c");

        Assert.Equal(
            Seq(("root", 0, Some(value: true)), ("branch-1", 1, Some(value: true)), ("b", 2, None), ("branch-2", 1, Some(value: false))),
            rows.Map(static row => (row.Item.Name, row.Depth, row.Open)));
    }

    // --- [TABLE]

    [Fact]
    public void TableSortsNumericallyWithTieBreakersRespectsPinnedHiddenAndFooter() {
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
            new(nameCol, new View.Text(["Name"])) { Text = Some<Func<TableRow, string>>(static row => row.Name), Footer = Some<Func<Seq<TableRow>, View>>(static rows => new View.Text([rows.Count.ToString(CultureInfo.InvariantCulture)])) },
            new(hiddenCol, new View.Text(["Hidden"])) { Hidden = true, Text = Some<Func<TableRow, string>>(static row => row.Id) },
            new(groupCol, new View.Text(["Group"])) { Text = Some<Func<TableRow, string>>(static row => row.Group) },
            new(pinnedCol, new View.Text(["Pinned"])) { Pinned = true, Text = Some<Func<TableRow, string>>(static row => row.Id) },
        ];
        Table<TableRow> table = new(
            new Content<Seq<TableRow>>.Ready(items),
            static row => new Key.Named(row.Id),
            columns,
            static keys => new Part.Choice(keys, Selection.Unselected, static _ => IO.pure(unit))) {
            Realized = [new Key.Named("r1"), new Key.Named("r2"), new Key.Named("r3")],
            Sort = [new ColumnSort(groupCol, Descending: false), new ColumnSort(nameCol, Descending: false)],
        };

        View drawn = table.Drawn(CultureInfo.InvariantCulture);
        View.Lazy body = Assert.Single(Flatten(drawn).Choose(static view => Optional(view as View.Lazy)));
        Assert.Equal(Seq<Key>(new Key.Named("r2"), new Key.Named("r3"), new Key.Named("r1")), body.Items);

        Seq<string> texts = AllTexts(drawn);
        Assert.Contains("3", texts, StringComparer.Ordinal);
        Assert.DoesNotContain("Hidden", texts, StringComparer.Ordinal);
        int pinnedPos = texts.Map(static (text, index) => (Text: text, Index: index)).Find(static held => string.Equals(held.Text, "Pinned", StringComparison.Ordinal)).Map(static held => held.Index).IfNone(-1);
        int namePos = texts.Map(static (text, index) => (Text: text, Index: index)).Find(static held => string.Equals(held.Text, "Name", StringComparison.Ordinal)).Map(static held => held.Index).IfNone(-1);
        Assert.True(pinnedPos >= 0 && pinnedPos < namePos);
    }

    [Fact]
    public void TableHeaderSortCyclesAscendingDescendingThenRemoved() {
        using Shaping shaping = new();
        Key colA = new Key.Named("a");
        Atom<Seq<Edit<Seq<ColumnSort>>>> sorts = Atom(Seq<Edit<Seq<ColumnSort>>>());
        Table<TableRow> Make()
            => new(new Content<Seq<TableRow>>.Ready([new("r1", "one", "g")]),
                static row => new Key.Named(row.Id),
                [new Column<TableRow>(colA, new View.Text(["Alpha"])) { Width = new Sizing.Fixed(120f), Text = Some<Func<TableRow, string>>(static row => row.Name) }],
                static keys => new Part.Choice(keys, Selection.Unselected, static _ => IO.pure(unit))) {
                Sort = Latest(sorts, []),
                Sorted = Some(Observe(sorts)),
            };
        View Draw() => Make().Drawn(CultureInfo.InvariantCulture);

        Mount mount = Mount.Create(s_host, StyleSheet.Base, Draw(), shaping).ThrowIfFail();
        LayoutNode headerCell = Flatten(mount.Scene.Layout).Find(node => node.View.Key == Some(colA)).IfNone(static () => throw new InvalidOperationException("Header cell missing"));
        SKRect frame = mount.Scene.Frame(headerCell.Path).IfNone(static () => throw new InvalidOperationException("Header frame missing"));
        SKPoint center = new(frame.MidX, frame.MidY);

        Mount ascending = Send(mount, (PointerEvent(EditPhase.Begin, center), 10, null), (PointerEvent(EditPhase.Commit, center), 20, Draw));
        Assert.Equal(Seq(new ColumnSort(colA, Descending: false)), Latest(sorts, []));

        Mount descending = Send(ascending, (PointerEvent(EditPhase.Begin, center), 30, null), (PointerEvent(EditPhase.Commit, center), 40, Draw));
        Assert.Equal(Seq(new ColumnSort(colA, Descending: true)), Latest(sorts, []));

        _ = Send(descending, (PointerEvent(EditPhase.Begin, center), 50, null), (PointerEvent(EditPhase.Commit, center), 60, Draw));
        Assert.Empty(Latest(sorts, []));
    }

    // --- [IMAGE_REGION]

    [Fact]
    public void ImageRegionMovedSupportsAllNineAnchorsAndAspectLock() {
        ImageRegion initial = ImageRegion.Validated(new SKRect(0.2f, 0.2f, 0.6f, 0.6f)).ThrowIfFail();

        ImageRegion translated = initial.Moved(new Vector2(0.5f, 0.5f), new Vector2(0.95f, 0.95f), None).IfNone(static () => throw new InvalidOperationException());
        Assert.Equal(0.4f, translated.Bounds.Width, 3);
        Assert.Equal(0.4f, translated.Bounds.Height, 3);
        Assert.Equal(1f, translated.Bounds.Right, 3);
        Assert.Equal(1f, translated.Bounds.Bottom, 3);

        ImageRegion locked = initial.Moved(new Vector2(1f, 1f), new Vector2(0.8f, 0.5f), Some(2f)).IfNone(static () => throw new InvalidOperationException());
        Assert.Equal(0.6f, locked.Bounds.Width, 3);
        Assert.Equal(0.3f, locked.Bounds.Height, 3);
        Assert.Equal(2f, locked.Bounds.Width / locked.Bounds.Height, 3);

        ImageRegion topEdge = initial.Moved(new Vector2(0.5f, 0f), new Vector2(0.5f, 0.3f), Some(2f)).IfNone(static () => throw new InvalidOperationException());
        Assert.Equal(0.3f, topEdge.Bounds.Height, 3);
        Assert.Equal(0.6f, topEdge.Bounds.Width, 3);
    }

    [Theory]
    [InlineData(0f)]
    [InlineData(-2f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    public void ImageRegionMovedRejectsNonPositiveOrNonFiniteAspect(float aspect) {
        ImageRegion initial = ImageRegion.Validated(new SKRect(0.2f, 0.5f, 0.4f, 0.8f)).ThrowIfFail();
        Option<ImageRegion> moved = initial.Moved(new Vector2(1f, 1f), new Vector2(0.4f, 0.8f), Some(aspect));
        Assert.True(moved.IsNone);
    }

    // --- [SLIDER]

    [Fact]
    public void SliderAutoExpandsSoftRangeAndRespectsNonCrossingMultiThumb() {
        AxisRange domain = new(0f, 100f);
        AxisRange soft = new(0f, 10f);
        Slider expanded = new(PhysicalAxis.Horizontal, domain, [25f], static _ => IO.pure(unit)) {
            SoftRange = Some(soft),
            Step = Some(0.5f),
            Role = StyleRole.Field,
        };
        View drawn = expanded.Drawn(CultureInfo.InvariantCulture);
        Assert.DoesNotContain(StyleState.Faulted, drawn.States);
        View.Plot plot = Flatten(drawn).Choose(static view => Optional(view as View.Plot)).Head.IfNone(static () => throw new InvalidOperationException());
        PlotPlane.Track track = Assert.IsType<PlotPlane.Track>(plot.Plane);
        Assert.True(track.Axis.Domain.High >= 25f);

        Slider dual = new(PhysicalAxis.Horizontal, domain, [20f, 60f], static _ => IO.pure(unit)) { Step = Some(5f) };
        View dualView = dual.Drawn(CultureInfo.InvariantCulture);
        Handles<Seq<float>> handles = Assert.IsType<Handles<Seq<float>>>(dualView.Part.IfNone(static () => throw new InvalidOperationException()));
        (Seq<float> moved, _) = handles.Points.Moved(
            [20f, 60f],
            [new HandlePoint(new Key.Ordinal(0u), new Vector2(83f, 0.5f))],
            KeyModifiers.Unmodified);
        Assert.Equal(Seq(60f, 60f), moved);
    }

    [Theory]
    [InlineData(0f)]
    [InlineData(-5f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    public void SliderIgnoresNonPositiveOrNonFiniteStepWithoutOverflow(float badStep) {
        Slider slider = new(PhysicalAxis.Horizontal, new AxisRange(0f, 100f), [42.5f], static _ => IO.pure(unit)) {
            Step = Some(badStep),
            Role = StyleRole.Field,
        };
        View drawn = slider.Drawn(CultureInfo.InvariantCulture);
        Assert.DoesNotContain(StyleState.Faulted, drawn.States);
        Handles<Seq<float>> handles = Assert.IsType<Handles<Seq<float>>>(
            Flatten(drawn).Choose(static view => view.Part).Head.IfNone(static () => throw new InvalidOperationException()));
        (Seq<float> moved, _) = handles.Points.Moved(
            [42.5f],
            [new HandlePoint(new Key.Ordinal(0u), new Vector2(55.25f, 0.5f))],
            KeyModifiers.Unmodified);
        Assert.Equal(Seq(55.25f), moved);
    }

    // --- [INSPECTOR_AND_FIELD]

    [Fact]
    public void FieldVectorLinkedScalesProportionallyAndSkipsReadOnly() {
        Atom<Seq<(int Axis, Edit<float> Edit)>> changes = Atom(Seq<(int Axis, Edit<float> Edit)>());
        Func<(int Axis, Edit<float> Edit), IO<Unit>> record = Observe(changes);
        AxisRange range = new(0f, 100f);
        Field.Vector vector = new("Scale", Seq((Name: "X", At: 2f, Locked: false), (Name: "Y", At: 4f, Locked: false), (Name: "Z", At: 6f, Locked: true))
            .Map((axis, index) => new Field.Number(axis.Name, Some(axis.At), edit => record((index, edit)), range) {
                Key = new Key.Ordinal((uint)index), ReadOnly = axis.Locked,
            })) {
            Key = new Key.Named("scale"),
            Linked = new Field.Boolean("Lock", Some(value: true), static _ => IO.pure(unit)) { Key = new Key.Named("lock") },
        };

        View drawn = vector.Drawn(CultureInfo.InvariantCulture);
        Handles<Seq<float>> xSlider = Flatten(drawn).Choose(static view => view.Part).OfType<Handles<Seq<float>>>().First();
        xSlider.Edited(Edit.Of(EditPhase.Commit, Seq(6f))).Run();

        Assert.Equal(Seq((0, Edit.Of(EditPhase.Commit, 6f)), (1, Edit.Of(EditPhase.Commit, 12f))), changes.Value);
    }

    [Fact]
    public void InspectorFiltersByLabelAndReadoutAutoExpandsMatchingGroupAndPinsFields() {
        Key matchKey = new Key.Named("exposure");
        Key groupKey = new Key.Named("advanced");
        Key otherKey = new Key.Named("unrelated");
        Field.Number exposure = new("Exposure", Some(42f), static _ => IO.pure(unit), new AxisRange(0f, 100f)) { Key = matchKey };
        Field.Text note = new("Note", Some("secret-token"), static _ => IO.pure(unit)) { Key = new Key.Named("note") };
        Field.Group collapsedGroup = new("Advanced", [note]) { Key = groupKey, Expanded = false };
        Field.Text unrelated = new("Opacity", Some("full"), static _ => IO.pure(unit)) { Key = otherKey };

        Inspector byReadout = new([exposure, collapsedGroup, unrelated]) {
            Filter = new TextField(Some("secret"), static _ => IO.pure(unit)),
        };
        View filtered = byReadout.Drawn(CultureInfo.InvariantCulture);
        Seq<string> filteredTexts = AllTexts(filtered);
        Assert.Contains("Advanced", filteredTexts, StringComparer.Ordinal);
        Assert.Contains("Note", filteredTexts, StringComparer.Ordinal);
        Assert.DoesNotContain("Opacity", filteredTexts, StringComparer.Ordinal);

        Inspector pinned = new([exposure, unrelated]) { Pinned = [matchKey] };
        View pinnedView = pinned.Drawn(CultureInfo.InvariantCulture);
        Assert.True(Flatten(pinnedView).Exists(static view => view.Role == Some(StyleRole.Pin)));
    }

    // --- [NAVIGATION]

    [Fact]
    public void TabsOverflowAlternativesAlwaysKeepActiveValueVisible() {
        Seq<Key> items = [new Key.Named("one"), new Key.Named("two"), new Key.Named("three"), new Key.Named("four")];
        Key active = items[2];
        Tabs tabs = new(items, Some(active), static key => key.Identifier, static _ => IO.pure(unit));

        View.Choice choice = Assert.IsType<View.Choice>(tabs.Drawn);
        Assert.True(choice.Alternatives.Count >= 4);
        Assert.All(choice.Alternatives, static alt => Assert.Contains(AllTexts(alt), static text => string.Equals(text, "three", StringComparison.Ordinal)));
    }

    [Fact]
    public void StepsValidatesCurrentGatesInvalidStepAndShowsCompletedSummary() {
        Key s1 = new Key.Named("s1");
        Key s2 = new Key.Named("s2");
        CommandPresentation back = new(new Key.Named("back"), "Back");
        CommandPresentation next = new(new Key.Named("next"), "Next");
        DialogAction finish = new(new CommandPresentation(new Key.Named("finish"), "Finish"), IO.pure(unit));

        Steps missing = new(
            [new Step(s1, "One", new View.Box())],
            new Key.Named("unknown"),
            static _ => IO.pure(unit),
            back,
            next,
            finish);
        Expect.FailedReason(missing.Drawn(CultureInfo.InvariantCulture), UIReason.Missing);

        Steps firstPage = new(
            [
                new Step(s1, "Step One", new View.Text(["Body 1"])),
                new Step(s2, "Step Two", new View.Text(["Body 2"])),
            ],
            s1,
            static _ => IO.pure(unit),
            back,
            next,
            finish);
        View firstView = firstPage.Drawn(CultureInfo.InvariantCulture).ThrowIfFail();
        Assert.Contains("Body 1", AllTexts(firstView), StringComparer.Ordinal);

        Steps gated = new(
            [
                new Step(s1, "Step One", new View.Text(["Body 1"])) { Summary = Some("Done 1") },
                new Step(s2, "Step Two", new View.Text(["Body 2"])) { Valid = Fault.Of(UIReason.Missing, "required") },
            ],
            s2,
            static _ => IO.pure(unit),
            back,
            next,
            finish);
        View view = gated.Drawn(CultureInfo.InvariantCulture).ThrowIfFail();
        Assert.Contains("Done 1", AllTexts(view), StringComparer.Ordinal);
        View finishButton = Flatten(view).Find(static node => node.Key == Some<Key>(new Key.Named("finish"))).IfNone(static () => throw new InvalidOperationException());
        Assert.Contains(StyleState.Disabled, finishButton.States);
    }

    // --- [TIMELINE]

    [Fact]
    public void TimelineMovesClipAndPointHandlesAndSimultaneousEdgeDragPreservesBothEnds() {
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(new AxisRange(0f, 100f)));
        Lens<ClipItem, Timing> timed = Lens<ClipItem, Timing>.New(static item => item.Timing, static value => item => item with { Timing = value });
        ClipItem clip = new("c1", new Timing.Clip(new AxisRange(10f, 20f)));
        ClipItem mark = new("p1", new Timing.Point(50f, StyleRole.Handle));
        Lane<ClipItem> lane = new(new Key.Named("lane"), "Audio", [clip, mark]);
        Timeline<ClipItem> timeline = new(plane, [lane], static item => new Key.Named(item.Id), timed, static _ => IO.pure(unit));

        Handles<Seq<ClipItem>> handles = Assert.IsType<Handles<Seq<ClipItem>>>(
            Flatten(timeline.Drawn).Choose(static view => view.Part).OfType<Handles<Seq<ClipItem>>>().First());

        (Seq<ClipItem> shifted, _) = handles.Points.Moved(
            [clip, mark],
            [
                new HandlePoint(new Key.Ordinal(0u), new Vector2(35f, 0.5f)),
                new HandlePoint(new Key.Ordinal(4u), new Vector2(90f, 0.5f)),
                new HandlePoint(new Key.Ordinal(3u), new Vector2(70f, 0.5f)),
            ],
            KeyModifiers.Unmodified);
        Assert.Equal(new Timing.Clip(new AxisRange(30f, 40f)), shifted[0].Timing);
        Assert.Equal(new Timing.Point(70f, StyleRole.Handle), shifted[1].Timing);

        (Seq<ClipItem> simultaneousRight, _) = handles.Points.Moved(
            [clip, mark],
            [
                new HandlePoint(new Key.Ordinal(1u), new Vector2(25f, 0.5f)),
                new HandlePoint(new Key.Ordinal(2u), new Vector2(35f, 0.5f)),
            ],
            KeyModifiers.Unmodified);
        Assert.Equal(new Timing.Clip(new AxisRange(25f, 35f)), simultaneousRight[0].Timing);

        (Seq<ClipItem> simultaneousLeft, _) = handles.Points.Moved(
            [clip, mark],
            [
                new HandlePoint(new Key.Ordinal(2u), new Vector2(8f, 0.5f)),
                new HandlePoint(new Key.Ordinal(1u), new Vector2(2f, 0.5f)),
            ],
            KeyModifiers.Unmodified);
        Assert.Equal(new Timing.Clip(new AxisRange(2f, 8f)), simultaneousLeft[0].Timing);
    }

    // --- [DOCUMENTS_AND_DIFF]

    [Fact]
    public void CodeViewSpannedWithInvertedRangeIsEmpty() {
        Assert.Empty(CodeView.Spanned(4..1).Take(10));
        Assert.Empty(CodeView.Spanned(3..3));
        Assert.Equal(Seq(1, 2), CodeView.Spanned(1..3));
    }

    [Fact]
    public void DiffDrawnPairsOrderedHunksWithLinkedScroll() {
        CodeView left = new(["a", "b", "c", "d"], static keys => new Part.Choice(keys, Selection.Unselected, static _ => IO.pure(unit))) {
            Realized = [new Key.Ordinal(0u), new Key.Ordinal(1u), new Key.Ordinal(2u), new Key.Ordinal(3u)],
        };
        CodeView right = new(["a", "B1", "B2", "c", "d"], static keys => new Part.Choice(keys, Selection.Unselected, static _ => IO.pure(unit))) {
            Realized = [new Key.Ordinal(0u), new Key.Ordinal(1u), new Key.Ordinal(2u), new Key.Ordinal(3u), new Key.Ordinal(4u)],
        };
        Key diffKey = new Key.Named("diff");
        Diff diff = new(diffKey, left, right, [(1..2, 1..3)]);

        View view = diff.Drawn(CultureInfo.InvariantCulture);
        Seq<View.Scroll> linked = Flatten(view).Choose(static node => Optional(node as View.Scroll)).Filter(scroll => scroll.Follows == Some(Seq(diffKey)));
        Assert.Equal(2, linked.Count);
        Seq<View.Lazy> panes = Flatten(view).Choose(static node => Optional(node as View.Lazy));
        Assert.Equal(2, panes.Count);
        Assert.Equal(panes[0].Items.Count, panes[1].Items.Count);
        Assert.Equal(5, panes[0].Items.Count);

        Diff unsorted = new(diffKey, left, right, [(3..4, 4..5), (1..2, 1..3)]);
        View unsortedView = unsorted.Drawn(CultureInfo.InvariantCulture);
        Seq<View.Lazy> unsortedPanes = Flatten(unsortedView).Choose(static node => Optional(node as View.Lazy));
        Assert.Equal(2, unsortedPanes.Count);
        Assert.Equal(5, unsortedPanes[0].Items.Count);
        Assert.Equal(5, unsortedPanes[1].Items.Count);
    }

    [Fact]
    public void DocumentDrawnRendersMarkdownBlocksInlinesLinksAndPipeTables() {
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
        Document doc = new(Markdown) {
            Followed = Some(Observe(followed)),
            Tokens = static (lang, line) => [new Span(line) { Role = lang == Some("csharp") ? Some(StyleRole.Accent) : None }],
        };

        View drawn = doc.Drawn(CultureInfo.InvariantCulture);
        Seq<View> all = Flatten(drawn);
        Assert.True(all.Exists(static view => view is View.Text { Role.IsSome: true } text && text.Role == Some(StyleRole.Title)));
        Assert.True(all.Exists(static view => view is View.Grid { Accessible.Role.IsSome: true } grid && grid.Accessible.Role == Some(AccessRole.Grid)));
        Assert.True(all.Exists(static view => view.Accessible.Role == Some(AccessRole.List)));

        Seq<Span> allSpans = all.Choose(static view => Optional(view as View.Text)).Bind(static text => text.Spans);
        Assert.True(allSpans.Exists(static span => span.Role == Some(StyleRole.Emphasis) && string.Equals(span.Text, "italic", StringComparison.Ordinal)));
        Assert.True(allSpans.Exists(static span => span.Role == Some(StyleRole.Strong) && string.Equals(span.Text, "bold", StringComparison.Ordinal)));
        Assert.True(allSpans.Exists(static span => span.Role == Some(StyleRole.Accent) && string.Equals(span.Text, "int x = 1;", StringComparison.Ordinal)));

        Span linkSpan = allSpans.Find(static span => span.Role == Some(StyleRole.Link)).IfNone(static () => throw new InvalidOperationException("Link span missing"));
        Part.Press linkPress = Assert.IsType<Part.Press>(linkSpan.Part.IfNone(static () => throw new InvalidOperationException()));
        linkPress.Run(SKRect.Empty).Run();
        Assert.Equal(new Uri("https://example.com/guide"), Assert.Single(followed.Value));
    }

    // --- [GRAPH]

    [Fact]
    public void GraphSugiyamaLayoutIsDeterministicAndPortWiringRespectsAcceptsAndMany() {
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
        Graph<Key> Make(Seq<Wire> current)
            => new([n1, n2, n3], static k => k, static k => k.Identifier, new Vector2(80f, 24f), plane, new Part.Viewport(plane, static _ => IO.pure(unit))) {
                Inputs = key => key == n2
                    ? [new Port(inSingle, new DataSeries(0)), new Port(inMany, new DataSeries(0)) { Many = true }, new Port(inOther, new DataSeries(1))]
                    : [],
                Outputs = key => key == n1 || key == n3 ? [new Port(outPort, new DataSeries(0))] : [],
                Wires = current,
                Wired = Some(Observe(rewired)),
            };

        static Seq<(Option<Key> Key, Vector2 At)> Pins(View root)
            => Flatten(root).Choose(static view => Optional(view as View.Pin)).Filter(static pin => pin.Role == Some(StyleRole.Card)).Map(static pin => (pin.Key, pin.At));

        View first = Make(wires).Drawn;
        View second = Make(wires).Drawn;
        Assert.Equal(Pins(first), Pins(second));

        Seq<Drop> drops = Flatten(first).Choose(static view => view.Drop);
        Transfer fromN3 = new Transfer.Keys([Seq(n3, outPort)]);
        Seq<IO<Unit>> accepted = drops.Choose(drop => drop.Accepted(fromN3, None, Placement.Inside));
        Assert.True(accepted.Count >= 2);
        accepted.Head.IfSome(static effect => effect.Run());
        Wire wired = Assert.Single(Latest(rewired, []));
        Assert.Equal(new Wire(new Socket(n3, outPort), new Socket(n2, inSingle)), wired);
    }

    // --- [MOUNT_INTERACTIONS]

    [Fact]
    public void PartPressAndPartChoiceRespondToPointerAndKeyboardThroughMount() {
        using Shaping shaping = new();
        Atom<Seq<SKRect>> presses = Atom(Seq<SKRect>());
        View button = new View.Flex(PhysicalAxis.Vertical, [
            new Part.Press(Observe(presses)).Drawn(new View.Box {
                Key = new Key.Named("btn"),
                Width = new Sizing.Fixed(80f),
                Height = new Sizing.Fixed(30f),
            }),
        ]);
        Mount btnMount = Mount.Create(s_host, StyleSheet.Base, button, shaping).ThrowIfFail();
        SKPoint center = new(40f, 15f);
        Mount pressed = Send(btnMount, (PointerEvent(EditPhase.Begin, center), 10, null), (PointerEvent(EditPhase.Commit, center), 20, null));
        Assert.Single(presses.Value);

        _ = Send(pressed, (PointerEvent(EditPhase.Begin, center), 30, null), (PointerEvent(EditPhase.Commit, new SKPoint(250f, 250f)), 40, null));
        Assert.Single(presses.Value);

        Key k1 = new Key.Named("k1");
        Key k2 = new Key.Named("k2");
        Key k3 = new Key.Named("k3");
        Atom<Seq<Either<Seq<Key>, Edit<Selection>>>> choices = Atom(Seq<Either<Seq<Key>, Edit<Selection>>>());
        Func<Either<Seq<Key>, Edit<Selection>>, IO<Unit>> record = Observe(choices);
        Selection Selected() => choices.Value.Rev().Choose(static choice => choice.ToOption().Bind(static edit => edit.Value)).Head.IfNone(Selection.Unselected);
        View MakeChoice() => new Part.Choice([k1, k2, k3], Selected(), edit => record(edit)) {
            Removed = Some<Func<Seq<Key>, IO<Unit>>>(keys => record(keys)),
        }.Drawn(
            static key => new View.Box { Key = key, Width = new Sizing.Fixed(100f), Height = new Sizing.Fixed(24f) },
            static items => new View.Flex(PhysicalAxis.Vertical, items));

        Mount choiceMount = Mount.Create(s_host, StyleSheet.Base, MakeChoice(), shaping).ThrowIfFail();
        SKPoint first = new(20f, 12f);
        Mount chosen = Send(choiceMount, (PointerEvent(EditPhase.Begin, first), 10, null), (PointerEvent(EditPhase.Commit, first), 20, MakeChoice));
        Assert.True(Selected().Holds(k1));

        Mount selected = Send(chosen, (new InputEvent.Perform(Act.SelectAll, new Input.Target.Focused()), 30, MakeChoice));
        Assert.True(Seq(k1, k2, k3).ForAll(Selected().Holds));

        _ = Send(selected, (new InputEvent.Perform(Act.Delete, new Input.Target.Focused()), 40, MakeChoice));
        Assert.Equal(Seq(k1, k2, k3), Assert.Single(choices.Value.Choose(static choice => choice.Swap().ToOption())));
    }

    [Fact]
    public void HandlesDragsResetsAndIncrementsThroughMount() {
        using Shaping shaping = new();
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(new AxisRange(0f, 100f)));
        const float Initial = 20f;
        Atom<Seq<Edit<float>>> moves = Atom(Seq<Edit<float>>());
        View Make() => new View.Flex(PhysicalAxis.Vertical, [
            new Handles<float>(Latest(moves, Initial), Points.Scalar(plane, Lens.identity<float>()), Observe(moves)) {
                Rest = Some(50f),
            }.Drawn(plane, [new View.Box()]) with {
                Width = new Sizing.Fixed(200f),
                Height = new Sizing.Fixed(40f),
            },
        ]);

        Mount mount = Mount.Create(s_host, StyleSheet.Base, Make(), shaping).ThrowIfFail();
        SKPoint target = new(120f, 20f);
        Mount dragged = Send(mount,
            (PointerEvent(EditPhase.Begin, new SKPoint(40f, 20f)), 10, null),
            (PointerEvent(EditPhase.Preview, new SKPoint(80f, 20f)), 15, Make),
            (PointerEvent(EditPhase.Preview, target), 20, Make),
            (PointerEvent(EditPhase.Commit, target), 30, Make));
        Seq<EditPhase> phases = moves.Value.Map(static edit => edit.Phase);
        Assert.Contains(EditPhase.Begin, phases);
        Assert.Contains(EditPhase.Preview, phases);
        Assert.Contains(EditPhase.Commit, phases);
        Assert.InRange(Latest(moves, Initial), 55f, 65f);

        Mount reset = Send(dragged, (PointerEvent(EditPhase.Begin, target, clicks: 2), 40, null), (PointerEvent(EditPhase.Commit, target, clicks: 2), 50, Make));
        Assert.Equal(50f, Latest(moves, Initial), 3);

        _ = Send(reset, (new InputEvent.Perform(Act.Right, new Input.Target.Focused()), 60, Make));
        Assert.True(Latest(moves, Initial) > 50f);
    }

    [Fact]
    public void PartViewportTraceAndSelectingRespondToPointerGesturesThroughMount() {
        using Shaping shaping = new();
        PlotPlane rest = new PlotPlane.Cartesian(new Axis.Linear(new AxisRange(0f, 100f)), new Axis.Linear(new AxisRange(0f, 100f)));
        Atom<Seq<Edit<PlotPlane>>> pans = Atom(Seq<Edit<PlotPlane>>());
        View MakeViewport() => new View.Plot(Latest(pans, rest), [new View.Box()]) {
            Width = new Sizing.Fixed(200f),
            Height = new Sizing.Fixed(200f),
            Part = new Part.Viewport(rest, Observe(pans)),
        };

        Mount vpMount = Mount.Create(s_host, StyleSheet.Base, MakeViewport(), shaping).ThrowIfFail();
        SKPoint center = new(100f, 100f);
        SKPoint aside = new(140f, 100f);
        Mount panned = Send(vpMount, (PointerEvent(EditPhase.Begin, center), 10, null),
            (PointerEvent(EditPhase.Preview, aside), 20, MakeViewport), (PointerEvent(EditPhase.Commit, aside), 30, MakeViewport));
        Assert.NotEqual(rest, Latest(pans, rest));

        _ = Send(panned, (PointerEvent(EditPhase.Begin, center, clicks: 2), 40, null), (PointerEvent(EditPhase.Commit, center, clicks: 2), 50, MakeViewport));
        Assert.Equal(rest, Latest(pans, rest));

        Atom<Seq<Edit<Seq<PointerSample>>>> traces = Atom(Seq<Edit<Seq<PointerSample>>>());
        View traceView = new View.Plot(rest, [new View.Box()]) {
            Width = new Sizing.Fixed(200f),
            Height = new Sizing.Fixed(200f),
            Part = new Part.Trace(Observe(traces)) { Closed = true },
        };
        Mount traceMount = Mount.Create(s_host, StyleSheet.Base, traceView, shaping).ThrowIfFail();
        _ = Send(traceMount,
            (PointerEvent(EditPhase.Begin, new SKPoint(20f, 20f)), 10, null),
            (PointerEvent(EditPhase.Preview, new SKPoint(100f, 20f)), 20, null),
            (PointerEvent(EditPhase.Preview, center), 30, null),
            (PointerEvent(EditPhase.Commit, center), 40, null));
        Seq<PointerSample> traced = Latest(traces, []);
        Assert.True(traced.Count >= 4);
        Assert.Equal(traced.Head, traced.Last);

        TextRange initial = new(0);
        Atom<Seq<Edit<TextRange>>> selected = Atom(Seq<Edit<TextRange>>());
        View MakeText() => new View.Text(["Hello World"]) {
            Selected = Some(Latest(selected, initial)),
            Accessible = new Accessible { Role = AccessRole.Text },
            Part = new Part.Selecting(Observe(selected)),
        };
        Mount textMount = Mount.Create(s_host, StyleSheet.Base, MakeText(), shaping).ThrowIfFail();
        SKPoint first = new(10f, 6f);
        Mount selectedWord = Send(textMount,
            (PointerEvent(EditPhase.Begin, first, clicks: 2), 10, null), (PointerEvent(EditPhase.Commit, first, clicks: 2), 20, MakeText));
        Assert.Equal(new TextRange(0, 6), Latest(selected, initial));

        _ = Send(selectedWord, (new InputEvent.Perform(Act.SelectAll, new Input.Target.Focused()), 30, MakeText));
        Assert.Equal(new TextRange(0, 11), Latest(selected, initial));
    }

    // --- [SUPPORT]

    private sealed record TreeItem(string Name, Seq<TreeItem> Children);

    private sealed record TableRow(string Id, string Name, string Group);

    private sealed record ClipItem(string Id, Timing Timing);
}
