using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Motion;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CoreStateTests {

    // --- [FIXTURES]

    internal static Theme DefaultTheme(HashSet<StyleState> states = default, float fontSize = 13f) =>
        Theme.Validated(
            new Seeds(new Unicolour("#FFFFFF"), new Unicolour("#111111"), new Unicolour("#005FCC")),
            new TextFace { Family = "Helvetica" },
            fontSize,
            states: states).ThrowIfFail();

    internal static Host DefaultHost(SKSize? size = null, Theme? theme = null, Visibility? visibility = null, StyleRole? root = null, CultureInfo? culture = null) =>
        new(size ?? new SKSize(320f, 240f), theme ?? DefaultTheme(), visibility ?? Visibility.Active, root ?? StyleRole.Window, culture ?? CultureInfo.InvariantCulture);

    private static Gen<Key> KeyGen =>
        Gen.OneOf(
            Gen.OneOf("", "a", "#0", "##0", "#handle", "##handle", "#42", "row-1").Select(static name => (Key)new Key.Named(name)),
            Gen.UInt[0, 20].Select(static index => (Key)new Key.Ordinal(index)),
            Gen.Const((Key)new Key.Handle()));

    // --- [VALUES]

    [Fact]
    public void PhysicalAxisCrossIsInvolutiveAndProjectsCoordinates() {
        Vector2 point = new(17f, 43f);
        SKRect frame = SKRect.Create(10f, 20f, 100f, 50f);

        Assert.Equal(PhysicalAxis.Horizontal, PhysicalAxis.Horizontal.Cross.Cross);
        Assert.Equal(PhysicalAxis.Vertical, PhysicalAxis.Vertical.Cross.Cross);
        Assert.Equal(17f, PhysicalAxis.Horizontal.Of(point));
        Assert.Equal(43f, PhysicalAxis.Vertical.Of(point));
        Assert.Equal(new Vector2(99f, 43f), PhysicalAxis.Horizontal.With(point, 99f));
        Assert.Equal(new Vector2(17f, 88f), PhysicalAxis.Vertical.With(point, 88f));
        Assert.Equal(SKRect.Create(30f, 20f, 40f, 50f), PhysicalAxis.Horizontal.Spanned(frame, 30f, 40f));
        Assert.Equal(SKRect.Create(10f, 35f, 100f, 25f), PhysicalAxis.Vertical.Spanned(frame, 35f, 25f));
    }

    [Theory]
    [InlineData(0f)]
    [InlineData(0.25f)]
    [InlineData(1f)]
    public void FractionValidatedAcceptsUnitInterval(float value) =>
        Assert.Equal(value, (float)Fraction.Validated(value).ThrowIfFail());

    [Theory]
    [InlineData(-0.0001f)]
    [InlineData(1.0001f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    public void FractionValidatedRejectsOutsideUnitInterval(float value) =>
        Expect.FailedReason(Fraction.Validated(value), UIReason.Range);

    [Fact]
    public void FractionComplementMidpointAndTowardObeyUnitIntervalArithmetic() {
        Fraction quarter = Fraction.Validated(0.25f).ThrowIfFail();
        Fraction threeQuarters = Fraction.Validated(0.75f).ThrowIfFail();

        Assert.Equal(0.75f, (float)quarter.Complement, precision: 6);
        Assert.Equal(0.5f, (float)quarter.Midpoint(threeQuarters), precision: 6);
        Assert.Equal(0.5f, (float)quarter.Toward(threeQuarters, 0.5f).IfNone(Fraction.MinValue), precision: 6);
        Assert.Equal(1f, (float)quarter.Toward(threeQuarters, 5f).IfNone(Fraction.MinValue), precision: 6);
        Assert.Equal(0f, (float)quarter.Toward(threeQuarters, -5f).IfNone(Fraction.MaxValue), precision: 6);
    }

    [Theory]
    [InlineData(-5, new float[0])]
    [InlineData(-1, new float[0])]
    [InlineData(0, new float[0])]
    [InlineData(1, new[] { 0f })]
    [InlineData(2, new[] { 0f, 1f })]
    [InlineData(5, new[] { 0f, 0.25f, 0.5f, 0.75f, 1f })]
    public void FractionPartitionDividesUnitIntervalAndHandlesNonPositiveCounts(int count, float[] expected) {
        Seq<float> actual = Fraction.Partition(count).Map(static f => (float)f);
        Assert.Equal(toSeq(expected), actual);
    }

    [Theory]
    [InlineData(0f)]
    [InlineData(-1f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    public void FactorValidatedRejectsNonPositiveOrNonFinite(float value) =>
        Expect.FailedReason(Factor.Validated(value), UIReason.Range);

    [Fact]
    public void LimitsValidatedAndClampedEnforceOrdering() {
        Expect.FailedReason(Limits.Validated(-1f, 5f), UIReason.Order);
        Expect.FailedReason(Limits.Validated(10f, 5f), UIReason.Order);
        Expect.FailedReason(Limits.Validated(float.NaN, 5f), UIReason.Order);
        Expect.FailedReason(Limits.Validated(0f, float.NaN), UIReason.Order);
        Expect.FailedReason(Limits.Validated(float.PositiveInfinity, float.PositiveInfinity), UIReason.Order);

        Limits unbounded = Limits.Validated(4f, float.PositiveInfinity).ThrowIfFail();
        Assert.Equal(4f, unbounded.Clamped(1f));
        Assert.Equal(100f, unbounded.Clamped(100f));

        Gen.Float[0f, 50f].Select(Gen.Float[0f, 50f], Gen.Float[-100f, 200f]).Sample(static (a, span, x) => {
            Limits limits = Limits.Validated(a, a + span).ThrowIfFail();
            float clamped = limits.Clamped(x);
            Assert.InRange(clamped, limits.Min, limits.Max);
        });
    }

    // --- [EDITS]

    [Fact]
    public void EditPhaseAppliesOnlyForStepAndCommit() {
        Assert.False(EditPhase.Begin.Applies);
        Assert.False(EditPhase.Preview.Applies);
        Assert.True(EditPhase.Step.Applies);
        Assert.True(EditPhase.Commit.Applies);
        Assert.False(EditPhase.Cancel.Applies);
    }

    [Fact]
    public void EditObeysFunctorAndTraversableLaws() =>
        Gen.OneOf(EditPhase.Begin, EditPhase.Preview, EditPhase.Step, EditPhase.Commit, EditPhase.Cancel).Select(Gen.Bool, Gen.Int[-100, 100]).Sample(static (phase, present, n) => {
            Option<int> value = present ? Some(n) : None;
            Edit<int> edit = new(phase, value);

            Assert.Equal(edit, Edit.Map(static x => x, edit).As());
            Func<int, int> f = static x => x + 3;
            Func<int, string> g = static x => x.ToString(CultureInfo.InvariantCulture);
            Assert.Equal(Edit.Map(g, Edit.Map(f, edit)).As(), Edit.Map(x => g(f(x)), edit).As());

            Assert.Equal(value.Filter(_ => phase.Applies), edit.Applied);

            Fin<Edit<int>> traversed = Edit.Traverse(static x => (Fin<int>)(x >= 0 ? x * 2 : Error.New("neg")), edit).As().Map(static k => k.As());
            if (present && n < 0)
                Assert.True(traversed.IsFail);
            else
                Assert.Equal(new Edit<int>(phase, value.Map(static x => x * 2)), traversed.ThrowIfFail());

            int folded = edit.Fold(10, static (acc, x) => acc + x);
            Assert.Equal(present ? 10 + n : 10, folded);
        });

    [Fact]
    public async Task EditTypedCommitsErrorsOnlyOnCommitPhase() {
        Atom<Seq<Edit<int>>> seen = Atom(Seq<Edit<int>>());
        Func<string, Fin<int>> parse = static text => int.TryParse(text, CultureInfo.InvariantCulture, out int n) ? n : Fault.Of(UIReason.Unreadable, text);
        Func<Edit<int>, IO<Unit>> record = edit => IO.lift(() => { seen.Swap(prior => prior.Add(edit)); return unit; });

        await Edit.Typed(Edit.Of(EditPhase.Preview, "not-a-number"), parse, record).RunAsync(TestContext.Current.CancellationToken);
        await Edit.Typed(Edit.Of(EditPhase.Step, "not-a-number"), parse, record).RunAsync(TestContext.Current.CancellationToken);
        Assert.Empty(seen.Value);

        await Expect.FailReasonAsync(Edit.Typed(Edit.Of(EditPhase.Commit, "not-a-number"), parse, record), UIReason.Unreadable);

        await Edit.Typed(Edit.Of(EditPhase.Commit, "42"), parse, record).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([Edit.Of(EditPhase.Commit, 42)], seen.Value);
    }

    // --- [SELECTION]

    [Fact]
    public void SelectionSupportsSingleToggleShiftSpanAndRename() {
        Seq<Key> ordered = [new Key.Named("a"), new Key.Named("b"), new Key.Named("c"), new Key.Named("d")];
        KeyModifiers plain = KeyModifiers.Empty;
        KeyModifiers primary = plain with { Primary = true };
        KeyModifiers shift = plain with { Shift = true };

        Selection start = Selection.Empty.Pressed(ordered, ordered[1], plain, clicked: true);
        Assert.True(start.Holds(ordered[1]));
        Assert.Equal(Some(ordered[1]), start.Lead);

        Selection toggled = start.Pressed(ordered, ordered[3], primary, clicked: true);
        Assert.True(toggled.Holds(ordered[1]));
        Assert.True(toggled.Holds(ordered[3]));

        Selection untoggled = toggled.Pressed(ordered, ordered[1], primary, clicked: true);
        Assert.False(untoggled.Holds(ordered[1]));
        Assert.True(untoggled.Holds(ordered[3]));

        Selection spanned = start.Pressed(ordered, ordered[3], shift, clicked: true);
        Assert.True(spanned.Holds(ordered[1]));
        Assert.True(spanned.Holds(ordered[2]));
        Assert.True(spanned.Holds(ordered[3]));
        Assert.False(spanned.Holds(ordered[0]));

        Selection keptOnDrag = spanned.Pressed(ordered, ordered[2], plain, clicked: false);
        Assert.True(keptOnDrag.Holds(ordered[1]));
        Assert.True(keptOnDrag.Holds(ordered[3]));
        Assert.Equal(Some(ordered[2]), keptOnDrag.Lead);

        Selection renamed = spanned.Renamed(HashMap<Key, Option<Key>>((ordered[1], Some<Key>(new Key.Named("a1"))), (ordered[2], None)));
        Assert.True(renamed.Holds(new Key.Named("a1")));
        Assert.False(renamed.Holds(ordered[2]));
        Assert.True(renamed.Holds(ordered[3]));

        Selection one = new Selection.One(None).Pressed(ordered, ordered[0], primary, clicked: true);
        Assert.Equal(new Selection.One(Some(ordered[0])), one);
        Assert.Equal(one, one.All(ordered));
    }

    [Fact]
    public void SelectionEnclosedIgnoresStrayKeysAbsentFromOrderedItems() {
        Seq<Key> ordered = [new Key.Named("a"), new Key.Named("b"), new Key.Named("c")];
        Key stray = new Key.Named("ghost");
        HashSet<Key> covered = [ordered[1], stray];

        Selection.Many plain = Assert.IsType<Selection.Many>(Selection.Empty.Enclosed(ordered, covered, KeyModifiers.Empty));
        Assert.Equal(HashSet(ordered[1]), plain.Selected);
        Assert.False(plain.Holds(stray));

        Selection.Many added = Assert.IsType<Selection.Many>(new Selection.Many([ordered[0]]).Enclosed(ordered, covered, KeyModifiers.Empty with { Shift = true }));
        Assert.Equal(HashSet(ordered[0], ordered[1]), added.Selected);
        Assert.False(added.Holds(stray));

        Selection.Many toggled = Assert.IsType<Selection.Many>(new Selection.Many([ordered[1]]).Enclosed(ordered, covered, KeyModifiers.Empty with { Primary = true }));
        Assert.True(toggled.Selected.IsEmpty);
        Assert.False(toggled.Holds(stray));
    }

    // --- [VIEW_AND_OUTPUT]

    [Fact]
    public void KeyIdentifierIsInjectiveAcrossNamedOrdinalAndHandle() =>
        KeyGen.Select(KeyGen).Sample(static (left, right) => {
            if (left != right)
                Assert.NotEqual(left.Identifier, right.Identifier, StringComparer.Ordinal);
            else
                Assert.Equal(left.Identifier, right.Identifier, StringComparer.Ordinal);
        });

    [Fact]
    public void OutputObeysMonoidLaws() {
        Gen<SKRect> rectGen = Gen.Float[0f, 100f].Select(Gen.Float[0f, 100f], Gen.Float[1f, 50f], Gen.Float[1f, 50f], static (x, y, w, h) => SKRect.Create(x, y, w, h));
        Gen<Output> outputGen = rectGen.Array[0, 3].Select(Gen.Bool, Gen.Bool, static (rects, hasNotice, hasEffect) =>
            new Output(
                toSeq(rects),
                hasNotice ? [new AccessibilityNotice.LayoutChanged()] : [],
                hasEffect ? Some(Seq<IO<Unit>>()) : None));

        outputGen.Select(outputGen, outputGen).Sample(static (a, b, c) => {
            AssertEqual(a, Output.Empty.Combine(a));
            AssertEqual(a, a.Combine(Output.Empty));
            AssertEqual(a.Combine(b).Combine(c), a.Combine(b.Combine(c)));
        });

        static void AssertEqual(Output expected, Output actual) {
            Assert.Equal(expected.Damage, actual.Damage);
            Assert.Equal(expected.Notices, actual.Notices);
            Assert.Equal(expected.Effects.IsSome, actual.Effects.IsSome);
            Assert.Equal(expected.Effects.IfNone([]).Count, actual.Effects.IfNone([]).Count);
        }
    }

    // --- [MOUNT]

    [Fact]
    public void MountShowEmitsAccessibilityNoticesAndLiveAnnouncement() {
        using Shaping shaping = new();
        Host host = DefaultHost();
        View initial = new View.Box {
            Key = new Key.Named("status"),
            Width = new Sizing.Fixed(100f),
            Height = new Sizing.Fixed(24f),
            Accessible = new Accessible { Role = AccessRole.Text, Label = "Idle", Value = new AccessValue.Text("0%"), Interrupts = false },
        };
        Mount mounted = Mount.Create(host, StyleSheet.Base, initial, shaping).ThrowIfFail();
        Assert.Equal([SKRect.Create(host.Size)], mounted.Output.Damage);

        View updated = initial with { Accessible = new Accessible { Role = AccessRole.Text, Label = "Saved", Value = new AccessValue.Text("100%"), Interrupts = false } };
        Mount after = mounted.Show(updated, Duration.FromMilliseconds(100)).ThrowIfFail();
        Assert.Contains(after.Output.Notices, static notice => notice is AccessibilityNotice.Announced { Text: var text, Interrupts: false } && text.Contains("Saved", StringComparison.Ordinal));
        Assert.Contains(after.Output.Notices, static notice => notice is AccessibilityNotice.Changed { Change: var change } && change.Equals(ElementChange.Value));
    }

    [Fact]
    public void MountRehostResizesAndCancelsOnKeyFocusLoss() {
        using Shaping shaping = new();
        Host active = DefaultHost(size: new SKSize(300f, 200f), visibility: Visibility.Active);
        View button = new View.Box {
            Key = new Key.Named("btn"),
            Role = StyleRole.Button,
            Width = new Sizing.Fixed(80f),
            Height = new Sizing.Fixed(30f),
            Part = new Part.Press(static _ => IO.pure(unit)),
        };
        Mount mounted = Mount.Create(active, StyleSheet.Base, button, shaping).ThrowIfFail();
        Mount pressed = mounted.Receive(new InputEvent.Pointer(Edit.Of(EditPhase.Begin, new PointerSample(new SKPoint(20f, 15f))), 1), Duration.FromMilliseconds(10));
        Assert.True(pressed.Captured.IsSome);

        Host lostFocus = active with { Size = new SKSize(400f, 250f), Visibility = Visibility.Shown };
        Mount rehosted = pressed.Rehost(lostFocus, StyleSheet.Base, Duration.FromMilliseconds(20));
        Assert.True(rehosted.Captured.IsNone);
        Assert.Equal(new SKSize(400f, 250f), rehosted.Host.Size);
    }

    [Fact]
    public async Task MountHoverTriggerOpensAfterDelayAndExpiryPausesWhileHovered() {
        using Shaping shaping = new();
        Atom<int> expiredCount = Atom(0);
        Host host = DefaultHost(size: new SKSize(300f, 200f));
        View anchor = new View.Box {
            Key = new Key.Named("anchor"),
            Width = new Sizing.Fixed(80f),
            Height = new Sizing.Fixed(30f),
            Expires = new Expiry(Duration.FromMilliseconds(200), IO.lift(() => { expiredCount.Swap(static n => n + 1); return unit; })),
        };
        View tip = new View.Layer(new View.Box {
            Key = new Key.Named("tip"),
            Width = new Sizing.Fixed(60f),
            Height = new Sizing.Fixed(20f),
        }) {
            Key = new Key.Named("tip-layer"),
            Anchor = Some(Seq<Key>(new Key.Named("anchor"))),
            Trigger = new Trigger.Hover(Duration.FromMilliseconds(150)),
        };
        View root = new View.Overlay(anchor, [tip]) { Key = new Key.Named("root") };
        Mount mounted = Mount.Create(host, StyleSheet.Base, root, shaping).ThrowIfFail();

        Mount hovered = mounted.Receive(new InputEvent.Hover(Some(new SKPoint(20f, 10f))), Duration.FromMilliseconds(50));
        Assert.Empty(hovered.Layers);

        Mount at150 = hovered.Tick(Duration.FromMilliseconds(150), []);
        Assert.Empty(at150.Layers);

        Mount at210 = at150.Tick(Duration.FromMilliseconds(210), []);
        Assert.NotEmpty(at210.Layers);
        Assert.Equal(0, expiredCount.Value);

        Mount left = at210.Receive(new InputEvent.Hover(None), Duration.FromMilliseconds(220));
        Mount expired = left.Tick(Duration.FromMilliseconds(500), []);
        foreach (IO<Unit> effect in expired.Output.Effects.IfNone([]))
            await effect.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(1, expiredCount.Value);
    }

    [Fact]
    public void MountModalLayerMovesFocusInsideAndReturnsFocusOnClose() {
        using Shaping shaping = new();
        Host host = DefaultHost(size: new SKSize(400f, 300f));
        View outerButton = new Part.Press(static _ => IO.pure(unit)).Drawn(new View.Box {
            Key = new Key.Named("outer"),
            Role = StyleRole.Button,
            Width = new Sizing.Fixed(80f),
            Height = new Sizing.Fixed(30f),
        });
        View modalButton = new Part.Press(static _ => IO.pure(unit)).Drawn(new View.Box {
            Key = new Key.Named("inside"),
            Role = StyleRole.Button,
            Width = new Sizing.Fixed(80f),
            Height = new Sizing.Fixed(30f),
        });
        View closedView = new View.Overlay(outerButton, []) { Key = new Key.Named("root") };
        View openedView = new View.Overlay(outerButton, [
            new View.Layer(modalButton) { Key = new Key.Named("modal"), Anchor = None, Modal = true },
        ]) { Key = new Key.Named("root") };

        Mount mounted = Mount.Create(host, StyleSheet.Base, closedView, shaping).ThrowIfFail();
        Mount focusedOuter = mounted.Receive(new InputEvent.Perform(Act.Next, new Input.Target.Focused()), Duration.FromMilliseconds(10));
        Option<Seq<Key>> outerFocus = focusedOuter.Focused;
        Assert.True(outerFocus.Exists(static path => path.Last == Some<Key>(new Key.Named("outer"))));

        Mount withModal = focusedOuter.Show(openedView, Duration.FromMilliseconds(20)).ThrowIfFail();
        Assert.True(withModal.Focused.Exists(static path => path.Last == Some<Key>(new Key.Named("inside"))));

        Mount afterClose = withModal.Show(closedView, Duration.FromMilliseconds(30)).ThrowIfFail();
        Assert.Equal(outerFocus, afterClose.Focused);
    }
}
