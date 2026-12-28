using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Traversals;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Sessions;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MountTests(RasterFixture raster) {
    private Mount Over(float width = 360f, float height = 240f) => raster.Over(new Stage(SKRect.Create(width, height), 1f));

    private static Presentation Shown(Mount mount) => mount.Presenting(mount, Presentation.Empty, [], animates: false);

    private static Presentation Presented(Mount before, Mount after, Dispatch turn) => after.Presenting(before, Shown(before), turn.Damaged, animates: false);

    private static PaneContent Floating(Key pane, View content)
        => new(pane, new Place.Floating(UnitPoint.Center), Tier.Body, content.Key.IsSome ? new View.Layers(content) : content) { Entrance = new Entrance.Cut() };

    private static View.Layers Button(Key key, IO<Unit> run)
        => new() {
            Key = key,
            Width = Fixed(80f), Height = Fixed(30f),
            Style = StyleRole.Button,
            Behavior = Behavior.None with { Interaction = new Interaction.Press(_ => run) },
            Accessibility = new() { Role = AccessibilityRole.Button },
        };

    private Mount Opened(View content, SolvedTheme? theme = null)
        => raster.Over(new Stage(SKRect.Create(360f, 240f), 1f), theme).Show([Floating(Pane, content)], NodaTime.Duration.Zero).ThrowIfFail().Next;

    private static IO<Unit> Counted(Atom<int> calls) => calls.SwapIO(static count => count + 1).Map(static _ => unit);

    private static async Task RanAsync(params Seq<Dispatch> turns)
        => await turns.Bind(static turn => turn.Effects).MapM(identity).RunAsync(TestContext.Current.CancellationToken);

    // --- [PLACEMENT]

    [Fact]
    public void APanelBelowItsMinimumHeightCannotReceiveFocusAndCanReturn() {
        Key edit = new Key.Named("edit");
        PaneContent inspector = Floating(Pane, Button(edit, unitIO)) with {
            Height = Fixed(140f) with { Limits = new Limits(Some(new StyleLength(120f)), None) },
        };
        Mount closed = Over(height: 100f).Show([inspector], NodaTime.Duration.Zero).ThrowIfFail().Next;

        Assert.DoesNotContain(closed.Panes, held => held.Key == Pane);
        Mount refusedFocus = closed.Focus(Some(edit.Under(Pane)), NodaTime.Duration.Zero).Next;
        Assert.True(refusedFocus.Focused.IsNone);

        Mount reopened = refusedFocus.Measured(new Stage(SKRect.Create(360f, 240f), 1f), raster.Solved, NodaTime.Duration.FromSeconds(1)).Next;
        Assert.Equal(140f, Assert.Single(reopened.Panes, held => held.Key == Pane).Frame.Height, 0.01f);
        Assert.Equal(Some(edit.Under(Pane)), reopened.Focus(Some(edit.Under(Pane)), NodaTime.Duration.FromSeconds(2)).Next.Focused);
    }

    [Fact]
    public void AnActivePaneCentersInTheDetachedRegionWhenThatRegionBecomesActive() {
        Key docked = new Key.Ordinal(1u);
        Key torn = new Key.Ordinal(2u);
        SKRect window = SKRect.Create(640f, 80f, 320f, 240f);
        StageRegion main = new(docked, SKRect.Create(400f, 300f));
        StageRegion apart = new(torn, window) { Window = Some(window) };
        Stage stage = new(SKRect.Create(400f, 300f), 1f) { Regions = [main, apart] };
        PaneContent tools = Floating(Pane, new View.Layers { Width = Fixed(80f), Height = Fixed(40f) }) with {
            Place = new Place.Floating(UnitPoint.Center) { Region = Region.Active },
        };
        Mount mounted = raster.Over(stage).Show([tools], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Assert.Equal(Some(docked), Assert.Single(mounted.Panes).Region);

        Mount activated = mounted.Measured(stage with { Regions = [apart, main] }, raster.Solved, NodaTime.Duration.FromSeconds(1)).Next;
        PresentedPane placed = Assert.Single(activated.Advance(NodaTime.Duration.FromSeconds(10)).Next.Panes);

        Assert.Equal(Some(torn), placed.Region);
        Assert.Equal(SKRect.Create(760f, 180f, 80f, 40f), placed.Frame);
    }

    [Fact]
    public void AWidenedPaneRedrawsItsComponentAsIfOpenedAtTheNewWidth() {
        Seq<Key> cards = toSeq(Range(0, 4)).Map(static index => (Key)new Key.Ordinal((uint)index)).Strict();
        PaneContent shelf = Floating(Pane, new CollectionView<Key>(new Bound<Seq<Key>>(new Key.Named("cards"), "Cards", Some(cards), static _ => unitIO),
            static key => new Item<Key>(key.Identifier), identity) { Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new StyleLength(100f)) } }) with { Width = Sizing.Fill };
        int Rows(Mount mount) => cards.Map(key => Framed(mount, key).Top).Distinct().Count;
        Mount narrow = Over(150f, 900f).Show([shelf], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Mount fresh = Over(900f, 900f).Show([shelf], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Assert.True(Rows(fresh) < Rows(narrow));

        Mount widened = narrow.Measured(new Stage(SKRect.Create(900f, 900f), 1f), raster.Solved, NodaTime.Duration.FromSeconds(1)).Next;

        Assert.Equal(Rows(fresh), Rows(widened));
    }

    // --- [DEADLINES]

    [Fact]
    public void HoverOpeningWaitsTheFullDelayFromPointerEntry() {
        Key owner = new Key.Named("owner");
        Key popup = owner.Under(Pane);
        NodaTime.Duration entered = NodaTime.Duration.FromMilliseconds(50);
        NodaTime.Duration delay = NodaTime.Duration.FromMilliseconds(150);
        View opening = new View.Opening(Button(owner, unitIO), new Lazy<View>(() => new View.Text("Tip"))) {
            Key = owner,
            Tier = Tier.Tag,
            Trigger = new Trigger.Hover(delay),
        };
        Mount mounted = Opened(opening);
        Mount hovered = mounted.Receive(Pane, new InputEvent.Hover(Some(new SKPoint(20f, 10f))), entered).Next;

        Mount before = hovered.Advance(entered + delay - NodaTime.Duration.FromMilliseconds(1)).Next;
        Mount due = before.Advance(entered + delay).Next;

        Assert.DoesNotContain(before.Panes, held => held.Key == popup);
        Assert.Contains(due.Panes, held => held.Key == popup);
    }

    [Fact]
    public async Task AnExpiryKeepsOnlyItsUnspentTimeWhileThePointerRestsOverIt() {
        Atom<int> expirations = Atom(0);
        View status = new View.Layers {
            Width = Fixed(80f), Height = Fixed(30f),
            Behavior = Behavior.None with {
                Expires = new Expiry(NodaTime.Duration.FromMilliseconds(200), Counted(expirations)),
            },
        };
        Mount mounted = Opened(status);
        Mount hovered = mounted.Receive(Pane, new InputEvent.Hover(Some(new SKPoint(20f, 10f))), NodaTime.Duration.FromMilliseconds(80)).Next;
        (Mount rested, Dispatch held) = hovered.Advance(NodaTime.Duration.FromMilliseconds(580));
        Mount left = rested.Receive(Pane, new InputEvent.Hover(None), NodaTime.Duration.FromMilliseconds(580)).Next;
        (Mount before, Dispatch early) = left.Advance(NodaTime.Duration.FromMilliseconds(699));
        (Mount after, Dispatch due) = before.Advance(NodaTime.Duration.FromMilliseconds(700));
        Dispatch later = after.Advance(NodaTime.Duration.FromMilliseconds(800)).Dispatch;
        Assert.Empty(held.Effects);
        Assert.Empty(early.Effects);

        await RanAsync(due);
        int atDeadline = expirations.Value;
        await RanAsync(later);

        Assert.Equal((1, 1), (atDeadline, expirations.Value));
    }

    // --- [KEYBOARD]

    [Fact]
    public void AModalTrapsFocusAndEscapeReturnsItToTheOpeningOwner() {
        Key owner = new Key.Named("open");
        Key outside = new Key.Named("outside");
        Key inside = new Key.Named("inside");
        View opening = new View.Opening(new View.Text("Open") { Width = Fixed(80f), Height = Fixed(30f) }, new Lazy<View>(() => new View.Layers(Button(inside, unitIO)))) {
            Key = owner,
            Tier = Tier.Modal,
        };
        Mount mounted = Opened(new View.Flex(PhysicalAxis.Vertical, opening, Button(outside, unitIO)));
        Mount atOwner = mounted.Focus(Some(owner.Under(Pane)), NodaTime.Duration.FromMilliseconds(10)).Next;
        Assert.Equal(Some(owner.Under(Pane)), atOwner.Focused);
        Mount opened = atOwner.Receive(Pane, new InputEvent.Perform(InputAction.Press, new EventTarget.Focused()), NodaTime.Duration.FromMilliseconds(20)).Next;
        Assert.Equal(Some(inside.Under(owner.Under(Pane))), opened.Focused);

        (Mount traversed, _) = opened.Receive(Pane, new InputEvent.Pressed(ConsoleKey.Tab), NodaTime.Duration.FromMilliseconds(30));
        Assert.Equal(opened.Focused, traversed.Focused);
        Assert.Empty(traversed.Accessibility.Find(Pane).ToSeq().Bind(static tree => tree.Flattened));

        Mount dismissed = traversed.Receive(Pane, new InputEvent.Pressed(ConsoleKey.Escape), NodaTime.Duration.FromMilliseconds(40)).Next;
        Assert.Equal(atOwner.Focused, dismissed.Focused);
    }

    private static readonly Key s_entry = new Key.Named("tree");
    private static readonly Key s_matches = new Key.Named("matches").Under(Pane);

    private Mount Completing(Atom<Seq<Edit<string>>> edits) {
        View Listed(Seq<string> names) => new View.Flex(PhysicalAxis.Vertical, names.Map<View>(name =>
            Button(new Key.Named(name), edits.SwapIO(held => held.Add(new Edit<string>(EditPhase.Commit, name))).Map(static _ => unit)))) {
            Accessibility = new() { Role = AccessibilityRole.Menu },
        };
        View entry = new View.Text("") {
            Key = s_entry,
            Width = Fixed(80f), Height = Fixed(30f),
            Behavior = Behavior.None with { Interaction = new Interaction.Enter(new Bound<string>(s_entry, "Tree", Some(""), Observe(edits)) { Settable = true }, new TextRules()) },
        };
        Seq<string> trees = ["oak", "olive", "ash"];
        return raster.Open(new View.Layers(new View.Opening(entry, () => Listed(trees)) {
            Key = new Key.Named("matches"),
            Matching = Some<Func<string, Option<View>>>(typed => Some(trees.Filter(name => name.StartsWith(typed, StringComparison.Ordinal)))
                .Filter(static names => !names.IsEmpty).Map(Listed)),
        }), new SKSize(360f, 240f)).Focus(Some(s_entry.Under(s_matches)), NodaTime.Duration.Zero).Next;
    }

    private static Seq<string> Offered(Mount mount)
        => mount.Accessibility.Find(s_matches).ToSeq().Bind(static tree => tree.Flattened).Filter(static node => node.Role == AccessibilityRole.Button)
            .Choose(static node => node.Key is Key.Path { Segments: var path } ? path.Last.Map(static key => key.Identifier) : None);

    [Fact]
    public void AListOpenedByTypingFollowsTheTextAndEscapeClosesItBeforeTheText() {
        Mount one = Dispatch(Completing(Atom(Seq<Edit<string>>())), (new InputEvent.Inserted("o"), 10, None));
        Assert.Equal(["oak", "olive"], Offered(one), StringComparer.Ordinal);
        Assert.Equal(Some(s_entry.Under(s_matches)), one.Focused);

        Mount closed = Dispatch(one, (new InputEvent.Pressed(ConsoleKey.Escape), 20, None));
        Assert.Empty(Offered(closed));
        Assert.Equal(Some(s_entry.Under(s_matches)), closed.Focused);

        Assert.Equal(["oak"], Offered(Dispatch(closed, (new InputEvent.Inserted("a"), 30, None))), StringComparer.Ordinal);
        Assert.Empty(Offered(Dispatch(one, (new InputEvent.Inserted("x"), 30, None))));
    }

    [Fact]
    public void ChoosingFromAListOpenedByTypingDropsTheTypedTextBeforeItsOwnEditAndReturnsToTheText() {
        Atom<Seq<Edit<string>>> edits = Atom(Seq<Edit<string>>());
        Mount entered = Dispatch(Completing(edits), (new InputEvent.Inserted("o"), 10, None), (new InputEvent.Pressed(ConsoleKey.DownArrow), 20, None));
        Assert.Equal(Some(new Key.Named("oak").Under(s_matches)), entered.Focused);
        Assert.Equal(["oak", "olive"], Offered(entered), StringComparer.Ordinal);

        Mount chosen = Dispatch(entered, (new InputEvent.Pressed(ConsoleKey.Enter), 30, None));

        Assert.Equal<EditPhase>([EditPhase.Preview, EditPhase.Cancel, EditPhase.Commit], edits.Value.Map(static edit => edit.Phase));
        Assert.Empty(Offered(chosen));
        Assert.Equal(Some(s_entry.Under(s_matches)), chosen.Focused);
    }

    [Fact]
    public async Task ASpokenShortcutWinsOverTheSameKeysDefaultNavigation() {
        Atom<int> actions = Atom(0);
        Key first = new Key.Named("first");
        Key second = new Key.Named("second");
        Shortcut.Pressed shortcut = new(ConsoleKey.Tab) { Modifiers = KeyModifiers.Shift };
        View button = Button(second, Counted(actions));
        View shown = button with { Accessibility = button.Accessibility with { Shortcut = shortcut } };
        Mount mounted = Opened(new View.Flex(PhysicalAxis.Vertical, Button(first, unitIO), shown));
        Mount focused = mounted.Focus(Some(first.Under(Pane)), NodaTime.Duration.Zero).Next;

        (Mount activated, Dispatch matched) = focused.Receive(Pane,
            new InputEvent.Pressed(ConsoleKey.Tab) { Modifiers = KeyModifiers.Shift }, NodaTime.Duration.FromMilliseconds(10));
        await RanAsync(matched);

        Assert.Equal(1, actions.Value);
        Assert.Equal(focused.Focused, activated.Focused);
    }

    [Theory]
    [InlineData(99, 1)]
    [InlineData(100, 0)]
    public async Task AChordCanCompleteOnlyBeforeItsDeadline(int elapsed, int expected) {
        Key key = new Key.Named("control");
        Atom<int> actions = Atom(0);
        Shortcut.Pressed prefix = new(ConsoleKey.K) { Then = new Shortcut.Pressed(ConsoleKey.L) };
        View control = Button(key, Counted(actions));
        HostAppearance host = raster.Host with { Waits = new Waits { Chord = NodaTime.Duration.FromMilliseconds(100) } };
        Mount mounted = Opened(control with { Accessibility = control.Accessibility with { Shortcut = prefix } }, host.Solved().ThrowIfFail());
        InputEvent.Pressed first = new('k') { Modifiers = KeyModifiers.Primary };
        InputEvent.Pressed second = new('L') { Modifiers = KeyModifiers.Primary };

        (Mount armed, Dispatch waiting) = mounted.Receive(Pane, first, NodaTime.Duration.Zero);
        Assert.True(waiting.Taken);
        Assert.Empty(waiting.Effects);
        NodaTime.Duration now = NodaTime.Duration.FromMilliseconds(elapsed);
        (_, Dispatch completed) = armed.Receive(Pane, second, now);
        await RanAsync(completed);

        Assert.Equal(expected, actions.Value);
    }

    [Fact]
    public async Task ARepeatedHeldShortcutStaysOnUntilTheKeyIsReleased() {
        Key control = new Key.Named("hold");
        Atom<Seq<bool>> transitions = Atom(Seq<bool>());
        View button = Button(control, transitions.SwapIO(static held => held.Add(held.Last.ForAll(static previous => !previous))).Map(static _ => unit));
        Shortcut.Held shortcut = new(ConsoleKey.K);
        Mount mounted = Opened(button with { Accessibility = button.Accessibility with { Shortcut = shortcut } });
        InputEvent.Pressed first = new('k') { Modifiers = KeyModifiers.Primary };
        (Mount held, Dispatch pressed) = mounted.Receive(Pane, first, NodaTime.Duration.FromMilliseconds(10));
        (Mount repeated, Dispatch repeatedOutput) = held.Receive(Pane, first with { Repeated = true }, NodaTime.Duration.FromMilliseconds(100));
        (_, Dispatch released) = repeated.Receive(Pane, new InputEvent.Released('K') { Modifiers = KeyModifiers.Primary }, NodaTime.Duration.FromMilliseconds(110));

        await RanAsync(pressed, repeatedOutput, released);

        Assert.Equal<bool>([true, false], transitions.Value);
    }

    [Fact]
    public void ArrowNavigationSpeaksSuccessiveDataFromTheFocusedPlot() {
        Key plot = new Key.Named("plot");
        Axis x = new Axis.Continuous(AxisRange.Validated(0f, 10f).ThrowIfFail(), new Notation.Number(0));
        Axis y = new Axis.Continuous(AxisRange.Validated(0f, 10f).ThrowIfFail(), new Notation.Number(0));
        View.Mark series = new(new Figure.Path([new Vector2(1f, 7f), new Vector2(4f, 2f), new Vector2(9f, 8f)])) {
            Key = new Key.Named("line"),
            Accessibility = new() { Label = "Signal" },
        };
        View.Plotted plotted = new(new PlotPlane.Cartesian(x, y), new Positioned(Vector2.Zero, series) { Span = Vector2.One }) {
            Key = plot,
            Width = Fixed(100f), Height = Fixed(100f),
            Accessibility = new() { Role = AccessibilityRole.Group },
            Crosshair = Some<Func<Nearest, View>>(static _ => new View.Layers { Width = Fixed(4f), Height = Fixed(4f) }),
        };
        Mount mounted = Opened(plotted);
        Mount focused = mounted.Focus(Some(plot.Under(Pane)), NodaTime.Duration.Zero).Next;
        Assert.Equal(Some(plot.Under(Pane)), focused.Focused);
        InputEvent.Pressed right = new(ConsoleKey.RightArrow);

        (Mount first, Dispatch initial) = focused.Receive(Pane, right, NodaTime.Duration.FromMilliseconds(10));
        (_, Dispatch next) = first.Receive(Pane, right, NodaTime.Duration.FromMilliseconds(20));

        string[] labels = [.. (initial.Requests + next.Requests).OfType<HostRequest.Announce>().Select(static announced => announced.Text)];
        Assert.Equal(["Signal 1, 7", "Signal 4, 2"], labels);
    }

    // --- [POINTER]

    [Fact]
    public async Task DeactivatingDuringAPressDisarmsThePendingRelease() {
        Atom<int> calls = Atom(0);
        Key key = new Key.Named("control");
        SKPoint inside = new(20f, 15f);
        Mount mounted = Opened(Button(key, Counted(calls)));
        Mount held = mounted.Receive(Pane, Pointer(EditPhase.Begin, inside), NodaTime.Duration.FromMilliseconds(10)).Next;
        Assert.Equal(Some(key.Under(Pane)), held.Captured);

        (Mount inactive, Dispatch deactivated) = held.Measured(held.Stage with { Phase = StagePhase.Inactive }, raster.Solved, NodaTime.Duration.FromMilliseconds(20));
        (_, Dispatch released) = inactive.Receive(Pane, Pointer(EditPhase.Commit, inside), NodaTime.Duration.FromMilliseconds(30));
        await RanAsync(deactivated, released);

        Assert.True(inactive.Captured.IsNone);
        Assert.Equal(0, calls.Value);
    }

    [Fact]
    public async Task ASequenceOfMagnificationTicksKeepsItsAnchorAndMultipliesTheZoom() {
        Key property = new Key.Named("plane");
        PlotPlane.Cartesian original = new(AxisRange.Validated(0f, 120f).ThrowIfFail(), AxisRange.Validated(0f, 60f).ThrowIfFail());
        Atom<Seq<Edit<PlotPlane>>> zoomed = Atom(Seq<Edit<PlotPlane>>());
        Bound<PlotPlane> bound = new(property, nameof(PlotPlane), Some<PlotPlane>(original), Observe(zoomed)) { Settable = true };
        View plot = new View.Plotted(original, new Positioned(Vector2.Zero, new View.Layers())) {
            Width = Fixed(240f), Height = Fixed(120f),
            Behavior = Behavior.None with { Interaction = new Interaction.Navigate(bound) },
        };
        Mount mounted = Opened(plot);
        SKPoint center = new(120f, 60f);
        Mount began = mounted.Receive(Pane, new InputEvent.Magnify(EditPhase.Begin, center, 0f), NodaTime.Duration.FromMilliseconds(10)).Next;
        Mount once = began.Receive(Pane, new InputEvent.Magnify(EditPhase.Preview, center, 0.5f), NodaTime.Duration.FromMilliseconds(20)).Next;

        (_, Dispatch released) = once.Receive(Pane, new InputEvent.Magnify(EditPhase.Commit, center, 1f), NodaTime.Duration.FromMilliseconds(30));
        await RanAsync(released);

        Edit<PlotPlane> committed = Assert.Single(zoomed.Value, static edit => edit.Phase == EditPhase.Commit);
        PlotPlane.Cartesian final = Assert.IsType<PlotPlane.Cartesian>(committed.Change(original).ThrowIfFail());
        Assert.Equal(40f, final.X.Domain.Low, 1e-4f);
        Assert.Equal(80f, final.X.Domain.High, 1e-4f);
        Assert.Equal(20f, final.Y.Domain.Low, 1e-4f);
        Assert.Equal(40f, final.Y.Domain.High, 1e-4f);
    }

    // --- [DROPS]

    [Theory]
    [InlineData(false, true, 1)]
    [InlineData(true, true, 0)]
    [InlineData(false, false, 0)]
    public async Task ADropTheChildCannotTakePassesToItsParentAndOneItRefusesStopsThere(bool refused, bool nested, int expected) {
        Atom<int> writes = Atom(0);
        Drop child = new((payload, _, _) => {
            Error unsupported = Fault.Of(SkiaReason.Unfit, payload);
            return new ManyErrors(refused ? [unsupported, Fault.Of(SkiaReason.Refused, Pane)] : [unsupported]);
        });
        View row = new View.Layers { Key = new Key.Named("row"), Width = Fixed(80f), Height = Fixed(60f), Behavior = Behavior.None with { Drop = child } };
        Mount mounted = Opened(new View.Flex(PhysicalAxis.Vertical, row) {
            Behavior = Behavior.None with { Drop = nested ? Some(Drop.Of<string>((_, _, _) => Counted(writes))) : None },
        });

        (Mount after, Dispatch result) = mounted.Receive(Pane, new InputEvent.Drop(EditPhase.Commit, new SKPoint(40f, 30f), "note"), NodaTime.Duration.Zero);
        await RanAsync(result);

        Assert.Equal(expected, writes.Value);
        Assert.Equal(expected is 0, Presented(mounted, after, result).Cursor == CursorShape.NotAllowed);
    }

    public static TheoryData<float, Placement> DropBands => new() { { 10f, Placement.Before }, { 30f, Placement.Inside }, { 50f, Placement.After } };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(DropBands))]
    public async Task AContainerDropReportsTheBandOfItsChild(float y, Placement expected) {
        Key row = new Key.Named("row");
        Atom<Seq<(Option<Key> Child, Placement At)>> handled = Atom(Seq<(Option<Key> Child, Placement At)>());
        Drop text = Drop.Of<string>((_, child, at) => handled.SwapIO(prior => prior.Add((child, at))).Map(static _ => unit)) with { Nests = true };
        View dropZone = new View.Flex(PhysicalAxis.Vertical, new View.Layers { Key = row, Width = Fixed(80f), Height = Fixed(60f) }) {
            Behavior = Behavior.None with { Drop = text },
        };
        Mount mounted = Opened(dropZone);

        (_, Dispatch result) = mounted.Receive(Pane, new InputEvent.Drop(EditPhase.Commit, new SKPoint(40f, y), "sample"), NodaTime.Duration.Zero);
        await RanAsync(result);

        Assert.Equal((Some(row), expected), Assert.Single(handled.Value));
    }

    // --- [UPDATES]

    [Fact]
    public void AChangedLiveValueAnnouncesItsNewTextExactlyOnce() {
        Key value = new Key.Named("value");
        View initial = new View.Layers {
            Key = value,
            Width = Fixed(100f), Height = Fixed(24f),
            Accessibility = new() { Role = AccessibilityRole.Text, Value = "0%", Live = LiveRegion.Polite },
        };
        Mount mounted = Opened(initial);
        View updated = initial with { Accessibility = initial.Accessibility with { Value = "100%" } };

        (Mount after, Dispatch changed) = mounted.Show([Floating(Pane, updated)], NodaTime.Duration.FromSeconds(1)).ThrowIfFail();

        Seq<AccessibilityNotice> notices = Presented(mounted, after, changed).Notices(Shown(mounted), Pane);
        AccessibilityNotice.Announced announcement = Assert.Single(notices.OfType<AccessibilityNotice.Announced>());
        Assert.Equal(new AccessibilityNotice.Announced(value.Under(Pane), "100%", LiveRegion.Polite), announcement);
    }

    [Fact]
    public void DirtyPixelsRepaintAReadingGlassPaneWithoutRepaintingDistantSiblings() {
        Key glassKey = new Key.Named("glass");
        Key changedKey = new Key.Named("changed");
        Key distantKey = new Key.Named("distant");
        View glass = new View.Layers {
            Key = glassKey,
            Width = Fixed(50f), Height = Fixed(32f),
            Style = new ElementStyle(StyleRole.Panel) {
                Rules = new StyleSheet(HashMap((StyleRole.Panel, new ViewStyle { Backdrop = new Backdrop.Glass(GlassStyle.Regular) { Refraction = 12f } }))),
            },
            Accessibility = new() { Role = AccessibilityRole.Group },
        };
        View change = Button(changedKey, unitIO);
        View space = new View.Layers { Width = Fixed(70f), Height = Fixed(1f) };
        View distant = Button(distantKey, unitIO);
        View original = new View.Flex(PhysicalAxis.Horizontal, glass, change, space, distant) { Gap = Gap.Row };
        Mount mounted = Opened(original);
        SKRect sampled = Framed(mounted, glassKey);
        SKRect unchanged = Framed(mounted, distantKey);
        View updated = new View.Flex(PhysicalAxis.Horizontal, glass, change.WithState(StyleState.Chosen), space, distant) { Gap = Gap.Row };

        (Mount after, Dispatch output) = mounted.Show([Floating(Pane, updated)], NodaTime.Duration.FromSeconds(1)).ThrowIfFail();

        (Painting since, Seq<SKRect> area) = Assert.Single(Presented(mounted, after, output).Find(Pane).Bind(static shown => shown.Damage));
        Assert.Same(Shown(mounted).Find(Pane).Map(static shown => shown.Painting).ValueUnsafe(), since);
        Assert.Contains(area, rect => rect.Contains(sampled.MidX, sampled.MidY));
        Assert.DoesNotContain(area, rect => rect.Contains(unchanged.MidX, unchanged.MidY));
    }

    // --- [MOTION]

    [Fact]
    public void ASettledPaneStopsRequestingFramesWhileItRemainsOpen() {
        PaneContent left = Floating(Pane, new View.Layers { Width = Fixed(60f), Height = Fixed(30f) }) with { Place = new Place.Floating(UnitPoint.Leading) };
        Mount mounted = Over().Show([left], NodaTime.Duration.Zero).ThrowIfFail().Next;
        (Mount moving, Dispatch start) = mounted.Show([left with { Place = new Place.Floating(UnitPoint.Trailing) }], NodaTime.Duration.FromSeconds(1)).ThrowIfFail();
        Assert.IsType<FrameSchedule.Frame>(start.Schedule);

        (Mount settled, Dispatch finish) = moving.Advance(NodaTime.Duration.FromSeconds(30));

        Assert.Equal(Pane, Assert.Single(settled.Panes).Key);
        Assert.IsType<FrameSchedule.Event>(finish.Schedule);
    }

    [Fact]
    public void ANewMotionTargetPreservesThePanePositionAndIncomingVelocity() {
        PaneContent atLeft = Floating(Pane, new View.Layers { Width = Fixed(60f), Height = Fixed(30f) }) with {
            Place = new Place.Floating(new UnitPoint(Fraction.Clamped(0.15f), Fraction.Half)),
        };
        PaneContent atRight = atLeft with { Place = new Place.Floating(new UnitPoint(Fraction.Clamped(0.85f), Fraction.Half)) };
        Mount mounted = Over().Show([atLeft], NodaTime.Duration.Zero).ThrowIfFail().Next;
        NodaTime.Duration start = NodaTime.Duration.FromSeconds(1);
        Mount moving = mounted.Show([atRight], start).ThrowIfFail().Next;
        NodaTime.Duration cut = start + NodaTime.Duration.FromMilliseconds(80);
        NodaTime.Duration delta = NodaTime.Duration.FromMilliseconds(1);
        float a = Assert.Single(moving.Advance(cut - delta).Next.Panes).Frame.MidX;
        Mount atCut = moving.Advance(cut).Next;
        float b = Assert.Single(atCut.Panes).Frame.MidX;
        Assert.True(b - a > 0.1f);

        Mount retargeted = atCut.Show([atLeft], cut).ThrowIfFail().Next;
        float c = Assert.Single(retargeted.Panes).Frame.MidX;
        float d = Assert.Single(retargeted.Advance(cut + delta).Next.Panes).Frame.MidX;

        Assert.Equal(b, c, 0.005f);
        Assert.Equal(b - a, d - c, 0.06f);
    }
}
