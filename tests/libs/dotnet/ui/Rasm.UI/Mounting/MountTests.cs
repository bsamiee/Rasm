using System.Numerics;
using Microsoft.Extensions.Time.Testing;
using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.UI.Tests.Mounting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MountTests {

    // --- [FIXTURES]

    private static Mount Over(Shaping shaping, float width, float height)
        => Mount.Over(new Stage(SKRect.Create(width, height), 1f), ThemeTests.Solved(ThemeTests.Appearance(shaping)), shaping);

    private static BoxSizing Fixed(float width, float height) => new(new Sizing.Fixed(new Metric.Points(width)), new Sizing.Fixed(new Metric.Points(height)));

    private static PaneContent Floating(Key pane, View content) => new(pane, new Place.Floating(UnitPoint.Center), Tier.Body, content);

    private static InputEvent.Pointer Pointer(EditPhase phase, SKPoint at) => new(phase, new PointerSample(at), PointerButton.Primary, 1);

    private static SKPoint Center(Mount mount, Key pane, params Seq<Key> path)
        => mount.Spoken[pane].Find(new Key.Path(pane.Cons(path))).Map(static node => new SKPoint(node.Frame.MidX, node.Frame.MidY))
            .IfNone(static () => throw new InvalidOperationException());

    private static bool Ends(Option<Key> focused, Key last) => focused.Exists(key => key is Key.Path { Segments.Last: var held } && held == Some(last));

    private static async Task RunEffectsAsync(Seq<IO<Unit>> effects) => _ = await effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

    // --- [SHOW]

    [Fact]
    public void ShowEmitsSpokenNoticesAndLiveAnnouncement() {
        using Shaping shaping = new();
        Key pane = new Key.Named("status");
        View initial = new View.Layers {
            BoxSizing = Fixed(100f, 24f),
            Spoken = Accessible.Derived with { Role = AccessRole.Text, Label = "Idle", Value = new AccessValue.Text("0%"), Live = AccessLive.Polite },
        };
        (Mount mounted, Output shown) = Over(shaping, 320f, 240f).Show([Floating(pane, initial)], NodaTime.Duration.Zero).ThrowIfFail();
        Assert.Contains(shown.Changes, change => change is PaneChange.Painted { Pane: var painted, Damage.IsEmpty: true } && painted == pane);

        View updated = initial with { Spoken = initial.Spoken with { Label = "Saved", Value = new AccessValue.Text("100%") } };
        (_, Output after) = mounted.Show([Floating(pane, updated)], NodaTime.Duration.FromMilliseconds(100)).ThrowIfFail();
        Assert.Contains(after.Changes, static change => change is PaneChange.Spoken { Notices: var notices }
            && notices.Exists(static notice => notice is AccessibilityNotice.Announced { Text: var text, Live.Interrupts: false } && text.Contains("Saved", StringComparison.Ordinal)));
        Assert.Contains(after.Changes, static change => change is PaneChange.Spoken { Notices: var notices }
            && notices.Exists(static notice => notice is AccessibilityNotice.Changed { Change: var changed } && changed == ElementChange.Value));
    }

    // --- [MEASURED]

    [Fact]
    public void MeasuredResizesStageAndCancelsCaptureOnInactive() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Key pane = new Key.Named("btn");
        View button = new View.Layers {
            Style = new Look(StyleRole.Button),
            BoxSizing = Fixed(80f, 30f),
            Behavior = Behavior.None with { Part = new Part.Press(static _ => unitIO) },
        };
        (Mount mounted, _) = Mount.Over(new Stage(SKRect.Create(300f, 200f), 1f), theme, shaping).Show([Floating(pane, button)], NodaTime.Duration.Zero).ThrowIfFail();
        (Mount pressed, _) = mounted.Receive(pane, Pointer(EditPhase.Begin, new SKPoint(20f, 15f)), NodaTime.Duration.FromMilliseconds(10));
        Assert.True(pressed.Captured.IsSome);

        (Mount measured, _) = pressed.Measured(new Stage(SKRect.Create(400f, 250f), 1f) { Activity = Activity.Inactive }, theme, NodaTime.Duration.FromMilliseconds(20));
        Assert.True(measured.Captured.IsNone);
        Assert.Equal(SKRect.Create(400f, 250f), measured.Stage.Bounds);
    }

    // --- [REGIONS]

    [Fact]
    public void ActivePaneMovesIntoTheDetachedWindowOfItsRegionAndStaysInside() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Key pane = new Key.Named("tools");
        Key docked = new Key.Ordinal(1u);
        Key torn = new Key.Ordinal(2u);
        SKRect window = SKRect.Create(640f, 80f, 320f, 240f);
        StageRegion main = new(docked, SKRect.Create(400f, 300f));
        StageRegion apart = new(torn, window) { Window = Some(window) };
        Stage stage = new(SKRect.Create(400f, 300f), 1f) { Regions = [main, apart] };
        PaneContent tools = new(pane, new Place.Floating(UnitPoint.Center) { Region = Region.Active }, Tier.Body, new View.Layers { BoxSizing = Fixed(80f, 40f) });
        (Mount mounted, _) = Mount.Over(stage, theme, shaping).Show([tools], NodaTime.Duration.Zero).ThrowIfFail();

        (Mount activated, Output moved) = mounted.Measured(stage with { Regions = [apart, main] }, theme, NodaTime.Duration.FromSeconds(1));
        Assert.Contains(moved.Changes, change => change is PaneChange.Moved { Pane: var held, Region: var region } && held == pane && region == Some(torn));

        (Mount settled, _) = activated.Advance(NodaTime.Duration.FromSeconds(10));
        MountedPane placed = Assert.Single(settled.Panes, held => held.Pane == pane);
        Assert.Equal(Some(torn), placed.Region);
        Assert.True(window.Contains(placed.Frame));
    }

    // --- [OPENINGS]

    [Fact]
    public async Task HoverOpeningOpensAfterDelayAndExpiryHoldsWhileHovered() {
        using Shaping shaping = new();
        Atom<int> expiredCount = Atom(0);
        Key pane = new Key.Named("anchor");
        Key tip = new Key.Path([pane]);
        View anchor = new View.Layers {
            Key = new Key.Named("anchor"),
            BoxSizing = Fixed(80f, 30f),
            Behavior = Behavior.None with {
                Expires = new Expiry(NodaTime.Duration.FromMilliseconds(200), IO.lift(() => {
                    expiredCount.Swap(static n => n + 1);
                    return unit;
                })),
            },
        };
        View opening = new View.Opening(anchor, new Lazy<View>(() => new View.Layers { BoxSizing = Fixed(60f, 20f) })) {
            Trigger = new Trigger.Hover(NodaTime.Duration.FromMilliseconds(150)),
        };
        (Mount mounted, _) = Over(shaping, 300f, 200f).Show([Floating(pane, opening)], NodaTime.Duration.Zero).ThrowIfFail();

        (Mount hovered, _) = mounted.Receive(pane, new InputEvent.Hover(Some(new SKPoint(20f, 10f))), NodaTime.Duration.FromMilliseconds(50));
        Assert.DoesNotContain(hovered.Panes, held => held.Pane == tip);

        (Mount at150, _) = hovered.Advance(NodaTime.Duration.FromMilliseconds(150));
        Assert.DoesNotContain(at150.Panes, held => held.Pane == tip);

        (Mount at210, _) = at150.Advance(NodaTime.Duration.FromMilliseconds(210));
        Assert.Contains(at210.Panes, held => held.Pane == tip);
        Assert.Equal(0, expiredCount.Value);

        (Mount left, _) = at210.Receive(pane, new InputEvent.Hover(None), NodaTime.Duration.FromMilliseconds(220));
        (_, Output expired) = left.Advance(NodaTime.Duration.FromMilliseconds(500));
        await RunEffectsAsync(expired.Effects);
        Assert.Equal(1, expiredCount.Value);
    }

    [Fact]
    public void ModalOpeningMovesFocusInsideAndReturnsFocusOnCancel() {
        using Shaping shaping = new();
        Key pane = new Key.Named("root");
        View modalButton = new View.Layers {
            Key = new Key.Named("inside"),
            Style = new Look(StyleRole.Button),
            BoxSizing = Fixed(80f, 30f),
            Behavior = Behavior.None with { Part = new Part.Press(static _ => unitIO) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };
        View outer = new View.Opening(new View.Text("Open") { BoxSizing = Fixed(80f, 30f) }, new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical, modalButton))) {
            Key = new Key.Named("outer"),
            Tier = Tier.Modal,
        };
        (Mount mounted, _) = Over(shaping, 400f, 300f).Show([Floating(pane, new View.Flex(PhysicalAxis.Vertical, outer))], NodaTime.Duration.Zero).ThrowIfFail();

        (Mount focusedOuter, _) = mounted.Receive(pane, new InputEvent.Perform(Act.Next, new Target.Focused()), NodaTime.Duration.FromMilliseconds(10));
        Option<Key> outerFocus = focusedOuter.Focused;
        Assert.True(Ends(outerFocus, new Key.Named("outer")));

        (Mount withModal, _) = focusedOuter.Receive(pane, new InputEvent.Perform(Act.Press, new Target.Focused()), NodaTime.Duration.FromMilliseconds(20));
        Assert.True(Ends(withModal.Focused, new Key.Named("inside")));

        (Mount afterClose, _) = withModal.Receive(pane, new InputEvent.Perform(Act.Cancel, new Target.Focused()), NodaTime.Duration.FromMilliseconds(30));
        Assert.Equal(outerFocus, afterClose.Focused);
    }

    // --- [RECEIVE]

    [Fact]
    public async Task ReceivePressedResolvesSpokenShortcutBeforeActOf() {
        using Shaping shaping = new();
        Atom<int> pressed = Atom(0);
        Key pane = new Key.Named("save");
        Shortcut.Pressed shortcut = new(ConsoleKey.Tab) { Modifiers = KeyModifiers.Shift };
        View save = new View.Layers {
            BoxSizing = Fixed(60f, 24f),
            Behavior = Behavior.None with {
                Part = new Part.Press(_ => IO.lift(() => {
                    pressed.Swap(static n => n + 1);
                    return unit;
                })),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Shortcut = shortcut },
        };
        (Mount mounted, _) = Over(shaping, 320f, 240f).Show([Floating(pane, save)], NodaTime.Duration.Zero).ThrowIfFail();

        (_, Output matched) = mounted.Receive(pane, new InputEvent.Pressed(ConsoleKey.Tab) { Modifiers = shortcut.Modifiers }, NodaTime.Duration.FromMilliseconds(10));
        Assert.True(matched.Taken);
        await RunEffectsAsync(matched.Effects);
        Assert.Equal(1, pressed.Value);

        Assert.Equal(Some(Act.Previous), Act.Of(ConsoleKey.Tab, shortcut.Modifiers));
    }

    [Fact]
    public async Task ReceiveDispatchesPressDropPlotWalkingAndModalDismiss() {
        using Shaping shaping = new();
        Atom<int> clicks = Atom(0);
        Atom<Option<(string Text, Placement Where)>> dropped = Atom(Option<(string Text, Placement Where)>.None);
        Atom<int> dismissed = Atom(0);
        Key pane = new Key.Named("root");
        Key btn = new Key.Named("btn");
        Key zone = new Key.Named("zone");
        Key row = new Key.Named("row");
        Key plot = new Key.Named("plot");

        View button = new View.Layers {
            Key = btn,
            Style = new Look(StyleRole.Button),
            BoxSizing = Fixed(80f, 30f),
            Behavior = Behavior.None with {
                Part = new Part.Press(_ => IO.lift(() => {
                    clicks.Swap(static n => n + 1);
                    return unit;
                })),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };
        View target = new View.Layers { Key = row, BoxSizing = Fixed(100f, 40f), Spoken = Accessible.Derived with { Role = AccessRole.Group } };
        View dropZone = new View.Flex(PhysicalAxis.Vertical, target) {
            Key = zone,
            Behavior = Behavior.None with {
                Drop = Drop.Of<Transfer.Text>((text, _, where) => IO.lift(() => {
                    dropped.Swap(_ => Some((text.Value, where)));
                    return unit;
                })) with { Nests = true },
            },
        };
        View.Mark series = new(new Figure.Path([new Vector2(0f, 0f), new Vector2(0.5f, 0.5f), new Vector2(1f, 1f)])) {
            Key = new Key.Named("series"),
            Spoken = Accessible.Derived with { Label = "Signal" },
        };
        View plotted = new View.Plotted(PlotPlane.Cartesian.Unit, new Pinned(Vector2.Zero, series) { Span = Vector2.One }) {
            Key = plot,
            BoxSizing = Fixed(100f, 80f),
            Behavior = Behavior.None with { Part = new Part.Press(static _ => unitIO) },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
            Crosshair = Some<Func<Nearest, View>>(static _ => new View.Layers { BoxSizing = Fixed(4f, 4f) }),
        };
        View root = new View.Flex(PhysicalAxis.Vertical, button, dropZone, plotted);
        (Mount mounted, _) = Over(shaping, 300f, 240f).Show([Floating(pane, root)], NodaTime.Duration.Zero).ThrowIfFail();
        SKPoint onButton = Center(mounted, pane, btn);

        (Mount down, _) = mounted.Receive(pane, Pointer(EditPhase.Begin, onButton), NodaTime.Duration.FromMilliseconds(10));
        (Mount upOutside, Output outside) = down.Receive(pane, Pointer(EditPhase.Commit, new SKPoint(250f, 200f)), NodaTime.Duration.FromMilliseconds(20));
        await RunEffectsAsync(outside.Effects);
        Assert.Equal(0, clicks.Value);

        (Mount down2, _) = upOutside.Receive(pane, Pointer(EditPhase.Begin, onButton), NodaTime.Duration.FromMilliseconds(30));
        (Mount upInside, Output inside) = down2.Receive(pane, Pointer(EditPhase.Commit, onButton), NodaTime.Duration.FromMilliseconds(40));
        await RunEffectsAsync(inside.Effects);
        Assert.Equal(1, clicks.Value);

        SKPoint onRow = Center(upInside, pane, zone, row);
        (Mount afterDrop, Output drop) = upInside.Receive(pane, new InputEvent.Drop(EditPhase.Commit, onRow, new Transfer.Text("hello")), NodaTime.Duration.FromMilliseconds(50));
        await RunEffectsAsync(drop.Effects);
        Assert.Equal(Some(("hello", Placement.Inside)), dropped.Value);

        SKPoint onPlot = Center(afterDrop, pane, plot);
        (Mount pressedPlot, _) = afterDrop.Receive(pane, Pointer(EditPhase.Begin, onPlot), NodaTime.Duration.FromMilliseconds(60));
        (Mount focusedPlot, _) = pressedPlot.Receive(pane, Pointer(EditPhase.Commit, onPlot), NodaTime.Duration.FromMilliseconds(70));
        (_, Output walked) = focusedPlot.Receive(pane, new InputEvent.Perform(Act.Right, new Target.Focused()), NodaTime.Duration.FromMilliseconds(80));
        Assert.Contains(walked.Changes, static change => change is PaneChange.Spoken { Notices: var notices }
            && notices.Exists(static notice => notice is AccessibilityNotice.Announced { Text: var text } && text.Contains("Signal", StringComparison.Ordinal)));

        Key modal = new Key.Named("modal");
        Lazy<View> dialog = new(() => new View.Layers { Key = new Key.Named("dlg"), BoxSizing = Fixed(60f, 40f) });
        View withModal = new View.Flex(PhysicalAxis.Vertical, new View.Opening(new View.Text("Open"), dialog) {
            Key = modal,
            Tier = Tier.Modal,
            Dismissed = IO.lift(() => {
                dismissed.Swap(static n => n + 1);
                return unit;
            }),
        });
        (Mount modalMounted, _) = Over(shaping, 300f, 240f).Show([Floating(pane, withModal)], NodaTime.Duration.Zero).ThrowIfFail();
        (Mount opened, _) = modalMounted.Receive(pane, new InputEvent.Perform(Act.Press, new Target.Element(new Key.Path([pane, modal]))),
            NodaTime.Duration.FromMilliseconds(85));
        (_, Output cancelled) = opened.Receive(pane, new InputEvent.Perform(Act.Cancel, new Target.Focused()), NodaTime.Duration.FromMilliseconds(90));
        await RunEffectsAsync(cancelled.Effects);
        Assert.Equal(1, dismissed.Value);
    }

    // --- [HIT_MAP]

    [Fact]
    public void PanesBehindAModalStayInertAndTakeNoHit() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        SKSize size = new(200f, 100f);
        Key below = new Key.Named("pane");
        Key modal = new Key.Named("modal");
        View left = new View.Layers {
            Key = new Key.Named("left"),
            Style = new(StyleRole.Button),
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(80f)), new Sizing.Fixed(new Metric.Points(40f))),
        };
        View dialog = new View.Layers {
            Key = new Key.Named("dialog"),
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(40f)), new Sizing.Fixed(new Metric.Points(40f))),
        };

        PaneTree under = Reconciliation.Of(None, new PaneContent(below, new Place.Panel(), Tier.Panel, new View.Layers(left)),
            Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel), size, new LayoutPass([], [], shaping, theme.Host.Format, Tier.Panel, size.Width)).ThrowIfFail().Tree;
        PaneTree over = Reconciliation.Of(None, new PaneContent(modal, new Place.Modal(), Tier.Modal, dialog), Cascade.Root(theme, theme.Over(Tier.Modal, None), Tier.Modal),
            new SKSize(40f, 40f), new LayoutPass([], [], shaping, theme.Host.Format, Tier.Modal, 40f)).ThrowIfFail().Tree;
        HitMap map = new([
            (new PaneFrame(modal, SKRect.Create(80f, 30f, 40f, 40f), PanePlane.Above, Side.Near), over),
            (new PaneFrame(below, SKRect.Create(size), PanePlane.Docked, Side.Near), under),
        ]);

        Assert.True(map.Inert(below));
        Assert.DoesNotContain(Seq<Key>(below, new Key.Named("left")), map.Hit(below, new SKPoint(10f, 10f)));
    }

    // --- [FOCUS_ORDER]

    [Fact]
    public void TraversedCyclesEntersCompositeAtChosenAndTowardNavigatesSpatially() {
        static AccessibilityNode Leaf(string name, bool chosen = false)
            => new(new Key.Named(name), AccessRole.Button, Accessible.Derived, [Act.Press], Phase.Of(chosen ? [StyleState.Chosen] : []), SKRect.Create(0f, 0f, 20f, 20f), []) {
                Path = [new Key.Named(name)],
            };

        FocusOrder order = new([
            [Leaf("first")],
            [Leaf("group-a"), Leaf("group-b", chosen: true)],
            [Leaf("last")],
        ]);

        Assert.True(new FocusOrder([]).Traversed(None, 1, cycles: true).IsNone);
        Assert.Equal(Some(Seq<Key>(new Key.Named("first"))), order.Traversed(None, 1, cycles: false));
        Assert.Equal(Some(Seq<Key>(new Key.Named("group-b"))), order.Traversed(Some(Seq<Key>(new Key.Named("first"))), 1, cycles: false));
        Assert.True(order.Traversed(Some(Seq<Key>(new Key.Named("last"))), 1, cycles: false).IsNone);
        Assert.Equal(Some(Seq<Key>(new Key.Named("first"))), order.Traversed(Some(Seq<Key>(new Key.Named("last"))), 1, cycles: true));

        SKRect origin = SKRect.Create(0f, 0f, 40f, 40f);
        Seq<(string Item, SKRect Frame)> candidates = [
            ("right-aligned", SKRect.Create(60f, 0f, 40f, 40f)),
            ("right-offset", SKRect.Create(50f, 80f, 40f, 40f)),
            ("below", SKRect.Create(0f, 60f, 40f, 40f)),
        ];
        Assert.Equal(Some("right-aligned"), FocusOrder.Toward(origin, candidates, new Bearing(PhysicalAxis.Horizontal, 1, Granularity.Step)));
        Assert.Equal(Some("below"), FocusOrder.Toward(origin, candidates, new Bearing(PhysicalAxis.Vertical, 1, Granularity.Step)));
        Assert.True(FocusOrder.Toward(origin, candidates, new Bearing(PhysicalAxis.Horizontal, -1, Granularity.Step)).IsNone);

        SKRect zeroOrigin = SKRect.Create(10f, 10f, 0f, 0f);
        Assert.Equal(Some("right-aligned"), FocusOrder.Toward(zeroOrigin, candidates, new Bearing(PhysicalAxis.Horizontal, 1, Granularity.Step)));
    }

    // --- [DAMAGE]

    [Fact]
    public void ReconciliationDamagesOnlyChangedNodesAndSampledGrowsByGlassReach() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Cascade root = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);
        LayoutPass pass = new([], [], shaping, theme.Host.Format, Tier.Panel, 200f);
        SKSize size = new(200f, 100f);
        Key pane = new Key.Named("pane");
        View left = new View.Layers {
            Key = new Key.Named("left"),
            Style = new(StyleRole.Button),
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(80f)), new Sizing.Fixed(new Metric.Points(40f))),
        };
        View right = new View.Layers {
            Key = new Key.Named("right"),
            Style = new(StyleRole.Button),
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(80f)), new Sizing.Fixed(new Metric.Points(40f))),
        };
        View row = new View.Flex(PhysicalAxis.Horizontal, left, right) { Key = new Key.Named("row"), Style = new(StyleRole.Panel) };

        Reconciliation initial = Reconciliation.Of(None, new PaneContent(pane, new Place.Panel(), Tier.Panel, row), root, size, pass).ThrowIfFail();
        View updatedRow = new View.Flex(PhysicalAxis.Horizontal, left, right.WithState(StyleState.Chosen)) { Key = new Key.Named("row"), Style = new(StyleRole.Panel) };
        Reconciliation changed = Reconciliation.Of(Some(initial.Tree), new PaneContent(pane, new Place.Panel(), Tier.Panel, updatedRow), root, size,
            pass with { Prior = initial.Tree.Index, Shown = initial.Tree.Shown }).ThrowIfFail();
        Assert.NotEmpty(changed.Damage.Areas);
        SKRect leftFrame = changed.Tree.Frame([pane, new Key.Named("left")]).IfNone(static () => throw FailException.ForFailure("expected left frame"));
        Assert.True(changed.Damage.Areas.ForAll(rect => !rect.IntersectsWith(leftFrame)));

        View under = new View.Layers {
            Key = new Key.Named("under"),
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(100f)), new Sizing.Fixed(new Metric.Points(100f))),
        };
        View glass = new View.Layers {
            Key = new Key.Named("glass"),
            Style = new(StyleRole.Panel) { Rules = new StyleSheet(HashMap((StyleRole.Panel, new ViewStyle { Backdrop = new Backdrop.Glass(GlassStyle.Regular) }))) },
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(50f)), new Sizing.Fixed(new Metric.Points(50f))),
        };
        Reconciliation glassy = Reconciliation.Of(None, new PaneContent(pane, new Place.Panel(), Tier.Panel, new View.Layers(under, glass)), root, size, pass)
            .ThrowIfFail();
        Seq<SKRect> propagated = new Damage([SKRect.Create(52f, 10f, 10f, 10f)]).Sampled(glassy.Tree).Areas;
        Assert.True(propagated.Count >= 2);
    }

    // --- [MORPH]

    [Fact]
    public void RetargetedPreservesC1PositionAndVelocityContinuity() {
        TimingCurve.Spring curve = new(NodaTime.Duration.FromMilliseconds(400)) { Rest = Factor.Validated(1e-4f).ThrowIfFail() };
        Morph<Fraction> initial = new(Fraction.MinValue, Fraction.MaxValue, NodaTime.Duration.Zero, curve);
        NodaTime.Duration cut = NodaTime.Duration.FromMilliseconds(120);

        float posBefore = (float)initial.At(cut);
        const double Delta = 1e-3d;
        double velBefore = ((float)initial.At(cut + NodaTime.Duration.FromSeconds(Delta)) - (float)initial.At(cut - NodaTime.Duration.FromSeconds(Delta))) / (2d * Delta);

        Morph<Fraction> retargeted = initial.Retargeted(Fraction.MinValue, cut, curve);
        float posAfter = (float)retargeted.At(cut);
        double velAfter = ((float)retargeted.At(cut + NodaTime.Duration.FromSeconds(Delta)) - posAfter) / Delta;

        Assert.Equal(posBefore, posAfter, precision: 4);
        Assert.InRange(double.Abs(velAfter - velBefore), 0d, 0.25d);
    }

    // --- [COUNTDOWN]

    [Fact]
    public void CountdownHeldPausesAndResumesAndTimersDueTracksFakeTimeProvider() {
        FakeTimeProvider clock = new(new DateTimeOffset(2026, 1, 1, 0, 0, 0, TimeSpan.Zero));
        NodaTime.Duration start = NodaTime.Duration.FromTicks(clock.GetUtcNow().Ticks);

        Countdown running = Countdown.Started(NodaTime.Duration.FromMilliseconds(200), start);
        Assert.Equal(Some(start + NodaTime.Duration.FromMilliseconds(200)), running.Deadline);

        clock.Advance(TimeSpan.FromMilliseconds(80));
        NodaTime.Duration t80 = NodaTime.Duration.FromTicks(clock.GetUtcNow().Ticks);
        Assert.False(running.Elapsed(t80));

        Countdown paused = running.Held(held: true, t80);
        Assert.True(paused.Deadline.IsNone);
        Assert.Equal(NodaTime.Duration.FromMilliseconds(120), paused.Left);

        clock.Advance(TimeSpan.FromMilliseconds(500));
        NodaTime.Duration t580 = NodaTime.Duration.FromTicks(clock.GetUtcNow().Ticks);
        Assert.False(paused.Elapsed(t580));

        Countdown resumed = paused.Held(held: false, t580);
        Assert.Equal(Some(t580 + NodaTime.Duration.FromMilliseconds(120)), resumed.Deadline);

        Timers timers = Timers.Idle with {
            Expiries = HashMap((Seq<Key>(new Key.Named("a")), resumed)),
            Hovers = HashMap((Seq<Key>(new Key.Named("b")), Countdown.Started(NodaTime.Duration.FromMilliseconds(50), t580))),
        };
        Assert.Equal(Some(t580 + NodaTime.Duration.FromMilliseconds(50)), timers.Due);

        clock.Advance(TimeSpan.FromMilliseconds(120));
        NodaTime.Duration t700 = NodaTime.Duration.FromTicks(clock.GetUtcNow().Ticks);
        Assert.True(resumed.Elapsed(t700));
    }
}
