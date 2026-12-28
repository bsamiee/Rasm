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
using Rasm.Skia.Mounting;
using Rasm.Skia.Panels;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using Rasm.Traversals;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Mounting;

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
            BoxSizing = new(Fixed(80f), Fixed(30f)),
            Style = StyleRole.Button,
            Behavior = Behavior.None with { Interaction = new Interaction.Press(_ => run) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    // --- [PLACEMENT]

    [Fact]
    public void APanelBelowItsMinimumHeightCannotReceiveFocusAndCanReturn() {
        Key pane = new Key.Named("inspector");
        Key edit = new Key.Named("edit");
        PaneContent inspector = Floating(pane, Button(edit, unitIO)) with {
            Height = Fixed(140f) with { Limits = new Limits(Some(new StyleLength(120f)), None) },
        };
        Mount closed = Over(height: 100f).Show([inspector], NodaTime.Duration.Zero).ThrowIfFail().Next;

        Assert.DoesNotContain(closed.Panes, held => held.Pane == pane);
        Mount refusedFocus = closed.Focus(Some(edit.Under(pane)), NodaTime.Duration.Zero).Next;
        Assert.True(refusedFocus.Focused.IsNone);

        Mount reopened = refusedFocus.Measured(new Stage(SKRect.Create(360f, 240f), 1f), raster.Solved, NodaTime.Duration.FromSeconds(1)).Next;
        Assert.Equal(140f, Assert.Single(reopened.Panes, held => held.Pane == pane).Frame.Height, 0.01f);
        Assert.Equal(Some(edit.Under(pane)), reopened.Focus(Some(edit.Under(pane)), NodaTime.Duration.FromSeconds(2)).Next.Focused);
    }

    [Fact]
    public void AnActivePaneCentersInTheDetachedRegionWhenThatRegionBecomesActive() {
        Key pane = new Key.Named("tools");
        Key docked = new Key.Ordinal(1u);
        Key torn = new Key.Ordinal(2u);
        SKRect window = SKRect.Create(640f, 80f, 320f, 240f);
        StageRegion main = new(docked, SKRect.Create(400f, 300f));
        StageRegion apart = new(torn, window) { Window = Some(window) };
        Stage stage = new(SKRect.Create(400f, 300f), 1f) { Regions = [main, apart] };
        PaneContent tools = Floating(pane, new View.Layers { BoxSizing = new(Fixed(80f), Fixed(40f)) }) with {
            Place = new Place.Floating(UnitPoint.Center) { Region = Region.Active },
        };
        Mount mounted = raster.Over(stage).Show([tools], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Assert.Equal(Some(docked), Assert.Single(mounted.Panes).Region);

        Mount activated = mounted.Measured(stage with { Regions = [apart, main] }, raster.Solved, NodaTime.Duration.FromSeconds(1)).Next;
        MountedPane placed = Assert.Single(activated.Advance(NodaTime.Duration.FromSeconds(10)).Next.Panes);

        Assert.Equal(Some(torn), placed.Region);
        Assert.Equal(SKRect.Create(760f, 180f, 80f, 40f), placed.Frame);
    }

    [Fact]
    public void AWidenedPaneRedrawsItsComponentAsIfOpenedAtTheNewWidth() {
        Key pane = new Key.Named("shelf");
        Seq<Key> cards = toSeq(Range(0, 4)).Map(static index => (Key)new Key.Ordinal((uint)index)).Strict();
        PaneContent shelf = Floating(pane, new CollectionView<Key>(new Bound<Seq<Key>>(new Key.Named("cards"), "Cards", Some(cards), static _ => unitIO),
            static key => new Item<Key>(key.Identifier), identity) { Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new StyleLength(100f)) } }) with { Width = Sizing.Fill };
        int Rows(Mount mount)
            => cards.Map(key => Assert.Single(mount.Spoken[pane].Flattened,
                node => node.Key is Key.Path { Segments: var path } && path.Last == Some(key) && !path.Init.Exists(segment => segment == key)).Frame.Top).Distinct().Count;
        Mount narrow = Over(150f, 900f).Show([shelf], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Mount fresh = Over(900f, 900f).Show([shelf], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Assert.True(Rows(fresh) < Rows(narrow));

        Mount widened = narrow.Measured(new Stage(SKRect.Create(900f, 900f), 1f), raster.Solved, NodaTime.Duration.FromSeconds(1)).Next;

        Assert.Equal(Rows(fresh), Rows(widened));
    }

    // --- [DEADLINES]

    [Fact]
    public void HoverOpeningWaitsTheFullDelayFromPointerEntry() {
        Key pane = new Key.Named("toolbar");
        Key owner = new Key.Named("owner");
        Key popup = owner.Under(pane);
        NodaTime.Duration entered = NodaTime.Duration.FromMilliseconds(50);
        NodaTime.Duration delay = NodaTime.Duration.FromMilliseconds(150);
        View opening = new View.Opening(Button(owner, unitIO), new Lazy<View>(() => new View.Text("Tip"))) {
            Key = owner,
            Tier = Tier.Tag,
            Trigger = new Trigger.Hover(delay),
        };
        Mount mounted = Over().Show([Floating(pane, opening)], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Mount hovered = mounted.Receive(pane, new InputEvent.Hover(Some(new SKPoint(20f, 10f))), entered).Next;

        Mount before = hovered.Advance(entered + delay - NodaTime.Duration.FromMilliseconds(1)).Next;
        Mount due = before.Advance(entered + delay).Next;

        Assert.DoesNotContain(before.Panes, held => held.Pane == popup);
        Assert.Contains(due.Panes, held => held.Pane == popup);
    }

    [Fact]
    public async Task AnExpiryKeepsOnlyItsUnspentTimeWhileThePointerRestsOverIt() {
        Key pane = new Key.Named("status");
        Atom<int> expirations = Atom(0);
        View status = new View.Layers {
            BoxSizing = new(Fixed(80f), Fixed(30f)),
            Behavior = Behavior.None with {
                Expires = new Expiry(NodaTime.Duration.FromMilliseconds(200), expirations.SwapIO(static count => count + 1).Map(static _ => unit)),
            },
        };
        Mount mounted = Over().Show([Floating(pane, status)], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Mount hovered = mounted.Receive(pane, new InputEvent.Hover(Some(new SKPoint(20f, 10f))), NodaTime.Duration.FromMilliseconds(80)).Next;
        (Mount rested, Dispatch held) = hovered.Advance(NodaTime.Duration.FromMilliseconds(580));
        Mount left = rested.Receive(pane, new InputEvent.Hover(None), NodaTime.Duration.FromMilliseconds(580)).Next;
        (Mount before, Dispatch early) = left.Advance(NodaTime.Duration.FromMilliseconds(699));
        (Mount after, Dispatch due) = before.Advance(NodaTime.Duration.FromMilliseconds(700));
        Dispatch later = after.Advance(NodaTime.Duration.FromMilliseconds(800)).Dispatch;
        Assert.Empty(held.Effects);
        Assert.Empty(early.Effects);

        await due.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);
        int atDeadline = expirations.Value;
        await later.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal((1, 1), (atDeadline, expirations.Value));
    }

    // --- [KEYBOARD]

    [Fact]
    public void AModalTrapsFocusAndEscapeReturnsItToTheOpeningOwner() {
        Key pane = new Key.Named("main");
        Key owner = new Key.Named("open");
        Key outside = new Key.Named("outside");
        Key inside = new Key.Named("inside");
        View opening = new View.Opening(new View.Text("Open") { BoxSizing = new(Fixed(80f), Fixed(30f)) }, new Lazy<View>(() => new View.Layers(Button(inside, unitIO)))) {
            Key = owner,
            Tier = Tier.Modal,
        };
        Mount mounted = Over().Show([Floating(pane, new View.Flex(PhysicalAxis.Vertical, opening, Button(outside, unitIO)))], NodaTime.Duration.Zero)
            .ThrowIfFail().Next;
        Mount atOwner = mounted.Focus(Some(owner.Under(pane)), NodaTime.Duration.FromMilliseconds(10)).Next;
        Assert.Equal(Some(owner.Under(pane)), atOwner.Focused);
        Mount opened = atOwner.Receive(pane, new InputEvent.Perform(InputAction.Press, new EventTarget.Focused()), NodaTime.Duration.FromMilliseconds(20)).Next;
        Assert.Equal(Some(inside.Under(owner.Under(pane))), opened.Focused);

        (Mount traversed, _) = opened.Receive(pane, new InputEvent.Pressed(ConsoleKey.Tab), NodaTime.Duration.FromMilliseconds(30));
        Assert.Equal(opened.Focused, traversed.Focused);
        Assert.Empty(traversed.Spoken.Find(pane).ToSeq().Bind(static tree => tree.Flattened));

        Mount dismissed = traversed.Receive(pane, new InputEvent.Pressed(ConsoleKey.Escape), NodaTime.Duration.FromMilliseconds(40)).Next;
        Assert.Equal(atOwner.Focused, dismissed.Focused);
    }

    private static readonly Key s_entry = new Key.Named("tree");
    private static readonly Key s_matches = new Key.Named("matches").Under(Pane);

    private Mount Completing(Atom<Seq<Edit<string>>> edits) {
        View Listed(Seq<string> names) => new View.Flex(PhysicalAxis.Vertical, names.Map<View>(name =>
            Button(new Key.Named(name), edits.SwapIO(held => held.Add(Edit.To(EditPhase.Commit, name))).Map(static _ => unit)))) {
            Spoken = Accessible.Derived with { Role = AccessRole.Menu },
        };
        View entry = new View.Text("") {
            Key = s_entry,
            BoxSizing = new(Fixed(80f), Fixed(30f)),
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
        => mount.Spoken.Find(s_matches).ToSeq().Bind(static tree => tree.Flattened).Filter(static node => node.Role == AccessRole.Button)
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
        Key pane = new Key.Named("panel");
        Key first = new Key.Named("first");
        Key second = new Key.Named("second");
        Shortcut.Pressed shortcut = new(ConsoleKey.Tab) { Modifiers = KeyModifiers.Shift };
        View button = Button(second, actions.SwapIO(static count => count + 1).Map(static _ => unit));
        View shown = button with { Spoken = button.Spoken with { Shortcut = shortcut } };
        Mount mounted = Over().Show([Floating(pane, new View.Flex(PhysicalAxis.Vertical, Button(first, unitIO), shown))], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Mount focused = mounted.Focus(Some(first.Under(pane)), NodaTime.Duration.Zero).Next;

        (Mount activated, Dispatch matched) = focused.Receive(pane,
            new InputEvent.Pressed(ConsoleKey.Tab) { Modifiers = KeyModifiers.Shift }, NodaTime.Duration.FromMilliseconds(10));
        await matched.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(1, actions.Value);
        Assert.Equal(focused.Focused, activated.Focused);
    }

    [Theory]
    [InlineData(99, 1)]
    [InlineData(100, 0)]
    public async Task AChordCanCompleteOnlyBeforeItsDeadline(int elapsed, int expected) {
        Key pane = new Key.Named("panel");
        Key key = new Key.Named("control");
        Atom<int> actions = Atom(0);
        Shortcut.Pressed prefix = new(ConsoleKey.K) { Then = new Shortcut.Pressed(ConsoleKey.L) };
        View control = Button(key, actions.SwapIO(static count => count + 1).Map(static _ => unit));
        HostAppearance host = raster.Host with { Waits = new Waits { Chord = NodaTime.Duration.FromMilliseconds(100) } };
        Mount initial = raster.Over(new Stage(SKRect.Create(360f, 240f), 1f), Theme.Of(host).Solved(host).ThrowIfFail());
        Mount mounted = initial.Show([Floating(pane, control with { Spoken = control.Spoken with { Shortcut = prefix } })], NodaTime.Duration.Zero).ThrowIfFail().Next;
        InputEvent.Pressed first = new('k') { Modifiers = KeyModifiers.Primary };
        InputEvent.Pressed second = new('L') { Modifiers = KeyModifiers.Primary };

        (Mount armed, Dispatch waiting) = mounted.Receive(pane, first, NodaTime.Duration.Zero);
        Assert.True(waiting.Taken);
        Assert.Empty(waiting.Effects);
        NodaTime.Duration now = NodaTime.Duration.FromMilliseconds(elapsed);
        (_, Dispatch completed) = armed.Receive(pane, second, now);
        await completed.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(expected, actions.Value);
    }

    [Fact]
    public async Task ARepeatedHeldShortcutStaysOnUntilTheKeyIsReleased() {
        Key pane = new Key.Named("panel");
        Key control = new Key.Named("hold");
        Atom<Seq<bool>> transitions = Atom(Seq<bool>());
        View button = Button(control, transitions.SwapIO(static held => held.Add(held.Last.ForAll(static previous => !previous))).Map(static _ => unit));
        Shortcut.Held shortcut = new(ConsoleKey.K);
        Mount mounted = Over().Show([Floating(pane, button with { Spoken = button.Spoken with { Shortcut = shortcut } })], NodaTime.Duration.Zero).ThrowIfFail().Next;
        InputEvent.Pressed first = new('k') { Modifiers = KeyModifiers.Primary };
        (Mount held, Dispatch pressed) = mounted.Receive(pane, first, NodaTime.Duration.FromMilliseconds(10));
        (Mount repeated, Dispatch repeatedOutput) = held.Receive(pane, first with { Repeated = true }, NodaTime.Duration.FromMilliseconds(100));
        (_, Dispatch released) = repeated.Receive(pane, new InputEvent.Released('K') { Modifiers = KeyModifiers.Primary }, NodaTime.Duration.FromMilliseconds(110));

        await (pressed.Effects + repeatedOutput.Effects + released.Effects).MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal<bool>([true, false], transitions.Value);
    }

    [Fact]
    public void ArrowNavigationSpeaksSuccessiveDataFromTheFocusedPlot() {
        Key pane = new Key.Named("pane");
        Key plot = new Key.Named("plot");
        Axis x = new Axis.Linear(AxisRange.Validated(0f, 10f).ThrowIfFail()) { Notation = new Notation.Number(0) };
        Axis y = new Axis.Linear(AxisRange.Validated(0f, 10f).ThrowIfFail()) { Notation = new Notation.Number(0) };
        View.Mark series = new(new Figure.Path([new Vector2(1f, 7f), new Vector2(4f, 2f), new Vector2(9f, 8f)])) {
            Key = new Key.Named("line"),
            Spoken = Accessible.Derived with { Label = "Signal" },
        };
        View.Plotted plotted = new(new PlotPlane.Cartesian(x, y), new Pinned(Vector2.Zero, series) { Span = Vector2.One }) {
            Key = plot,
            BoxSizing = new(Fixed(100f), Fixed(100f)),
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
            Crosshair = Some<Func<Nearest, View>>(static _ => new View.Layers { BoxSizing = new(Fixed(4f), Fixed(4f)) }),
        };
        Mount mounted = Over().Show([Floating(pane, plotted)], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Mount focused = mounted.Focus(Some(plot.Under(pane)), NodaTime.Duration.Zero).Next;
        Assert.Equal(Some(plot.Under(pane)), focused.Focused);
        InputEvent.Pressed right = new(ConsoleKey.RightArrow);

        (Mount first, Dispatch initial) = focused.Receive(pane, right, NodaTime.Duration.FromMilliseconds(10));
        (_, Dispatch next) = first.Receive(pane, right, NodaTime.Duration.FromMilliseconds(20));

        string[] labels = [.. (initial.Requests + next.Requests).OfType<HostRequest.Announce>().Select(static announced => announced.Text)];
        Assert.Equal(["Signal 1, 7", "Signal 4, 2"], labels);
    }

    // --- [POINTER]

    [Fact]
    public async Task DeactivatingDuringAPressDisarmsThePendingRelease() {
        Atom<int> calls = Atom(0);
        Key pane = new Key.Named("panel");
        Key key = new Key.Named("control");
        SKPoint inside = new(20f, 15f);
        Mount mounted = Over().Show([Floating(pane, Button(key, calls.SwapIO(static count => count + 1).Map(static _ => unit)))], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Mount held = mounted.Receive(pane, Pointer(EditPhase.Begin, inside), NodaTime.Duration.FromMilliseconds(10)).Next;
        Assert.Equal(Some(key.Under(pane)), held.Captured);

        (Mount inactive, Dispatch deactivated) = held.Measured(held.Stage with { Activity = Activity.Inactive }, raster.Solved, NodaTime.Duration.FromMilliseconds(20));
        (_, Dispatch released) = inactive.Receive(pane, Pointer(EditPhase.Commit, inside), NodaTime.Duration.FromMilliseconds(30));
        await (deactivated.Effects + released.Effects).MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.True(inactive.Captured.IsNone);
        Assert.Equal(0, calls.Value);
    }

    [Fact]
    public async Task ASequenceOfMagnificationTicksKeepsItsAnchorAndMultipliesTheZoom() {
        Key pane = new Key.Named("plot");
        Key property = new Key.Named("plane");
        PlotPlane.Cartesian original = new(new Axis.Linear(AxisRange.Validated(0f, 120f).ThrowIfFail()), new Axis.Linear(AxisRange.Validated(0f, 60f).ThrowIfFail()));
        Atom<Seq<Edit<PlotPlane>>> zoomed = Atom(Seq<Edit<PlotPlane>>());
        Bound<PlotPlane> bound = new(property, nameof(PlotPlane), Some<PlotPlane>(original), Observe(zoomed)) { Settable = true };
        View plot = new View.Plotted(original, new Pinned(Vector2.Zero, new View.Layers())) {
            BoxSizing = new(Fixed(240f), Fixed(120f)),
            Behavior = Behavior.None with { Interaction = new Interaction.Navigate(bound) },
        };
        Mount mounted = Over().Show([Floating(pane, plot)], NodaTime.Duration.Zero).ThrowIfFail().Next;
        SKPoint center = new(120f, 60f);
        Mount began = mounted.Receive(pane, new InputEvent.Magnify(EditPhase.Begin, center, 0f), NodaTime.Duration.FromMilliseconds(10)).Next;
        Mount once = began.Receive(pane, new InputEvent.Magnify(EditPhase.Preview, center, 0.5f), NodaTime.Duration.FromMilliseconds(20)).Next;

        (_, Dispatch released) = once.Receive(pane, new InputEvent.Magnify(EditPhase.Commit, center, 1f), NodaTime.Duration.FromMilliseconds(30));
        await released.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Edit<PlotPlane> committed = Assert.Single(zoomed.Value, static edit => edit.Phase == EditPhase.Commit);
        PlotPlane.Cartesian final = Assert.IsType<PlotPlane.Cartesian>(committed.Change(original).ThrowIfFail());
        Assert.Equal(40f, final.X.Domain.Low, 1e-4f);
        Assert.Equal(80f, final.X.Domain.High, 1e-4f);
        Assert.Equal(20f, final.Y.Domain.Low, 1e-4f);
        Assert.Equal(40f, final.Y.Domain.High, 1e-4f);
    }

    // --- [DROPS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task OnlyASoleUnsupportedPayloadLetsTheParentAcceptTheDrop(bool additionalRefusal) {
        Key pane = new Key.Named("folder");
        Atom<int> writes = Atom(0);
        Drop parent = Drop.Of<Transfer.Text>((_, _, _) => writes.SwapIO(static count => count + 1).Map(static _ => unit));
        Drop child = new((payload, _, _) => {
            Error unsupported = Fault.Of(SkiaReason.Unfit, payload);
            return new ManyErrors(additionalRefusal ? [unsupported, Fault.Of(SkiaReason.Refused, pane)] : [unsupported]);
        });
        View row = new View.Layers { Key = new Key.Named("row"), BoxSizing = new(Fixed(80f), Fixed(60f)), Behavior = Behavior.None with { Drop = child } };
        View folder = new View.Flex(PhysicalAxis.Vertical, row) { Behavior = Behavior.None with { Drop = parent } };
        Mount mounted = Over().Show([Floating(pane, folder)], NodaTime.Duration.Zero).ThrowIfFail().Next;

        (Mount after, Dispatch result) = mounted.Receive(pane, new InputEvent.Drop(EditPhase.Commit, new SKPoint(40f, 30f), new Transfer.Text("note")), NodaTime.Duration.Zero);
        await result.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(!additionalRefusal, result.Taken);
        Assert.Equal(additionalRefusal, Presented(mounted, after, result).Cursor == CursorShape.NotAllowed);
        Assert.Equal(additionalRefusal ? 0 : 1, writes.Value);
    }

    [Fact]
    public async Task IncompatibleDropsShowTheRefusalCursorAndRunNoTransfer() {
        Key pane = new Key.Named("drop");
        Atom<int> transferred = Atom(0);
        Drop files = Drop.Of<Transfer.Files>((_, _, _) => transferred.SwapIO(static count => count + 1).Map(static _ => unit));
        View target = new View.Layers { BoxSizing = new(Fixed(100f), Fixed(40f)), Behavior = Behavior.None with { Drop = files } };
        Mount mounted = Over().Show([Floating(pane, target)], NodaTime.Duration.Zero).ThrowIfFail().Next;

        InputEvent.Drop input = new(EditPhase.Commit, new SKPoint(50f, 20f), new Transfer.Text("incompatible payload"));
        Expect.FailedReason(files.Accepted(input.Transfer, None, Placement.Inside), SkiaReason.Unfit);
        (Mount after, Dispatch refused) = mounted.Receive(pane, input, NodaTime.Duration.FromMilliseconds(10));
        await refused.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(CursorShape.NotAllowed, Presented(mounted, after, refused).Cursor);
        Assert.Equal(0, transferred.Value);
    }

    public static TheoryData<float, Placement> DropBands
        => new() {
            { 10f, Placement.Before },
            { 30f, Placement.Inside },
            { 50f, Placement.After },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(DropBands))]
    public async Task AContainerDropReportsTheBandOfItsChild(float y, Placement expected) {
        Key pane = new Key.Named("pane");
        Key row = new Key.Named("row");
        Atom<Seq<(Option<Key> Child, Placement At)>> handled = Atom(Seq<(Option<Key> Child, Placement At)>());
        Drop text = Drop.Of<Transfer.Text>((_, child, at) => handled.SwapIO(prior => prior.Add((child, at))).Map(static _ => unit)) with { Nests = true };
        View dropZone = new View.Flex(PhysicalAxis.Vertical, new View.Layers { Key = row, BoxSizing = new(Fixed(80f), Fixed(60f)) }) {
            Behavior = Behavior.None with { Drop = text },
        };
        Mount mounted = Over().Show([Floating(pane, dropZone)], NodaTime.Duration.Zero).ThrowIfFail().Next;

        (_, Dispatch result) = mounted.Receive(pane, new InputEvent.Drop(EditPhase.Commit, new SKPoint(40f, y), new Transfer.Text("sample")), NodaTime.Duration.Zero);
        await result.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal((Some(row), expected), Assert.Single(handled.Value));
    }

    // --- [UPDATES]

    [Fact]
    public void AChangedLiveValueAnnouncesItsNewTextExactlyOnce() {
        Key pane = new Key.Named("status");
        Key value = new Key.Named("value");
        View initial = new View.Layers {
            Key = value,
            BoxSizing = new(Fixed(100f), Fixed(24f)),
            Spoken = Accessible.Derived with { Role = AccessRole.Text, Value = new AccessValue.Text("0%"), Live = AccessLive.Polite },
        };
        Mount mounted = Over().Show([Floating(pane, initial)], NodaTime.Duration.Zero).ThrowIfFail().Next;
        View updated = initial with { Spoken = initial.Spoken with { Value = new AccessValue.Text("100%") } };

        (Mount after, Dispatch changed) = mounted.Show([Floating(pane, updated)], NodaTime.Duration.FromSeconds(1)).ThrowIfFail();

        Seq<AccessibilityNotice> notices = Presented(mounted, after, changed).Notices(Shown(mounted), pane);
        AccessibilityNotice.Announced announcement = Assert.Single(notices.OfType<AccessibilityNotice.Announced>());
        Assert.Equal(new AccessibilityNotice.Announced(value.Under(pane), "100%", AccessLive.Polite), announcement);
    }

    [Fact]
    public void DirtyPixelsRepaintAReadingGlassPaneWithoutRepaintingDistantSiblings() {
        Key pane = new Key.Named("pane");
        Key glassKey = new Key.Named("glass");
        Key changedKey = new Key.Named("changed");
        Key distantKey = new Key.Named("distant");
        View glass = new View.Layers {
            Key = glassKey,
            BoxSizing = new(Fixed(50f), Fixed(32f)),
            Style = new ElementStyle(StyleRole.Panel) {
                Rules = new StyleSheet(HashMap((StyleRole.Panel, new ViewStyle { Backdrop = new Backdrop.Glass(GlassStyle.Regular) { Refraction = 12f } }))),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        View change = Button(changedKey, unitIO);
        View space = new View.Layers { BoxSizing = new(Fixed(70f), Fixed(1f)) };
        View distant = Button(distantKey, unitIO);
        View original = new View.Flex(PhysicalAxis.Horizontal, glass, change, space, distant) { Gap = Gap.Row };
        Mount mounted = Over().Show([Floating(pane, original)], NodaTime.Duration.Zero).ThrowIfFail().Next;
        SKRect sampled = mounted.Spoken[pane].Find(glassKey.Under(pane)).IfNone(static () => throw new InvalidOperationException()).Frame;
        SKRect unchanged = mounted.Spoken[pane].Find(distantKey.Under(pane)).IfNone(static () => throw new InvalidOperationException()).Frame;
        View updated = new View.Flex(PhysicalAxis.Horizontal, glass, change.WithState(StyleState.Chosen), space, distant) { Gap = Gap.Row };

        (Mount after, Dispatch output) = mounted.Show([Floating(pane, updated)], NodaTime.Duration.FromSeconds(1)).ThrowIfFail();

        (Painting since, Seq<SKRect> area) = Assert.Single(Presented(mounted, after, output).Find(pane).Bind(static shown => shown.Damage));
        Assert.Same(Shown(mounted).Find(pane).Map(static shown => shown.Painting).ValueUnsafe(), since);
        Assert.Contains(area, rect => rect.Contains(sampled.MidX, sampled.MidY));
        Assert.DoesNotContain(area, rect => rect.Contains(unchanged.MidX, unchanged.MidY));
    }

    // --- [MOTION]

    [Fact]
    public void ASettledPaneStopsRequestingFramesWhileItRemainsOpen() {
        Key pane = new Key.Named("Inspector");
        PaneContent left = Floating(pane, new View.Layers { BoxSizing = new(Fixed(60f), Fixed(30f)) }) with { Place = new Place.Floating(UnitPoint.Leading) };
        Mount mounted = Over().Show([left], NodaTime.Duration.Zero).ThrowIfFail().Next;
        (Mount moving, Dispatch start) = mounted.Show([left with { Place = new Place.Floating(UnitPoint.Trailing) }], NodaTime.Duration.FromSeconds(1)).ThrowIfFail();
        Assert.IsType<FrameSchedule.Frame>(start.Schedule);

        (Mount settled, Dispatch finish) = moving.Advance(NodaTime.Duration.FromSeconds(30));

        Assert.Equal(pane, Assert.Single(settled.Panes).Pane);
        Assert.IsType<FrameSchedule.Event>(finish.Schedule);
    }

    [Fact]
    public void ANewMotionTargetPreservesThePanePositionAndIncomingVelocity() {
        Key pane = new Key.Named("moving");
        PaneContent atLeft = Floating(pane, new View.Layers { BoxSizing = new(Fixed(60f), Fixed(30f)) }) with {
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
