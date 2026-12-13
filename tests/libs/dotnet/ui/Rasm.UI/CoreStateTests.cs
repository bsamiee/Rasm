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

    internal static Theme DefaultTheme(HashSet<StyleState> states = default, float fontSize = 13f)
        => Theme.Validated(
            new Seeds(new Unicolour("#FFFFFF"), new Unicolour("#111111"), new Unicolour("#005FCC")),
            new TextFace { Family = "Helvetica" },
            fontSize,
            states: states).ThrowIfFail();

    internal static Host DefaultHost(SKSize? size = null, Theme? theme = null, Visibility? visibility = null, StyleRole? root = null, CultureInfo? culture = null)
        => new(size ?? new SKSize(320f, 240f), theme ?? DefaultTheme(), visibility ?? Visibility.Active, root ?? StyleRole.Window, culture ?? CultureInfo.InvariantCulture);

    private static Gen<Key> KeyGen
        => Gen.OneOf(
            Gen.OneOf("", "a", "#0", "##0", "#handle", "##handle", "#42", "row-1").Select(static name => (Key)new Key.Named(name)),
            Gen.UInt[0, 20].Select(static index => (Key)new Key.Ordinal(index)),
            Gen.Const((Key)new Key.Handle()));

    // --- [VALUES]

    [Theory]
    [InlineData(0f)]
    [InlineData(0.25f)]
    [InlineData(1f)]
    public void FractionValidatedAcceptsUnitInterval(float value)
        => Assert.Equal(value, (float)Fraction.Validated(value).ThrowIfFail());

    [Theory]
    [InlineData(-0.0001f)]
    [InlineData(1.0001f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    [InlineData(float.NegativeInfinity)]
    public void FractionValidatedRejectsOutsideUnitInterval(float value)
        => Expect.FailedReason(Fraction.Validated(value), UIReason.Range);

    [Fact]
    public void FractionComplementMidpointAndTowardObeyUnitIntervalArithmetic() {
        Fraction quarter = Fraction.Validated(0.25f).ThrowIfFail();
        Fraction threeQuarters = Fraction.Validated(0.75f).ThrowIfFail();

        Assert.Equal(0.75f, (float)quarter.Complement, precision: 6);
        Assert.Equal(0.5f, (float)quarter.Midpoint(threeQuarters), precision: 6);
        Assert.Equal(0.5f, (float)quarter.Toward(threeQuarters, 0.5f).IfNone(Fraction.MinValue), precision: 6);
        Assert.Equal(1f, (float)quarter.Toward(threeQuarters, 5f).IfNone(Fraction.MinValue), precision: 6);
        Assert.Equal(0f, (float)quarter.Toward(threeQuarters, -5f).IfNone(Fraction.MaxValue), precision: 6);
        Assert.True(quarter.Toward(threeQuarters, float.NaN).IsNone);
    }

    [Theory]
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
    public void FactorValidatedRejectsNonPositiveOrNonFinite(float value)
        => Expect.FailedReason(Factor.Validated(value), UIReason.Range);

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
    public void EditObeysFunctorAndTraversableLaws()
        => Gen.OneOf(EditPhase.Begin, EditPhase.Preview, EditPhase.Step, EditPhase.Commit, EditPhase.Cancel).Select(Gen.Bool, Gen.Int[-100, 100]).Sample(static (phase, present, n) => {
            Option<int> value = present ? Some(n) : None;
            Edit<int> edit = new(phase, value);

            Assert.Equal(edit, Edit.Map(static x => x, edit).As());
            Func<int, int> f = static x => x + 3;
            Func<int, string> g = static x => x.ToString(CultureInfo.InvariantCulture);
            Assert.Equal(Edit.Map(g, Edit.Map(f, edit)).As(), Edit.Map(x => g(f(x)), edit).As());

            Assert.Equal(value.Filter(_ => phase.Applies), edit.Applied);

            Fin<Edit<int>> traversed = Edit.Traverse(static x => (Fin<int>)(x >= 0 ? x * 2 : Error.New("neg")), edit).As().Map(static k => k.As());
            Assert.Equal(!(present && n < 0), traversed.IsSucc);
            traversed.IfSucc(actual => Assert.Equal(new Edit<int>(phase, value.Map(static x => x * 2)), actual));

            int folded = edit.Fold(10, static (acc, x) => acc + x);
            Assert.Equal(present ? 10 + n : 10, folded);
        });

    [Fact]
    public async Task EditTypedCommitsErrorsOnlyOnCommitPhase() {
        Atom<Seq<Edit<int>>> seen = Atom(Seq<Edit<int>>());
        Func<string, Fin<int>> parse = static text => int.TryParse(text, CultureInfo.InvariantCulture, out int n) ? n : Fault.Of(UIReason.Unreadable, text);
        Func<Edit<int>, IO<Unit>> record = edit => IO.lift(() => {
            seen.Swap(prior => prior.Add(edit));
            return unit;
        });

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
        KeyModifiers plain = KeyModifiers.Unmodified;
        KeyModifiers primary = plain with { Primary = true };
        KeyModifiers shift = plain with { Shift = true };

        Selection start = Selection.Unselected.Pressed(ordered, ordered[1], plain, clicked: true);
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

        Selection renamed = spanned.Renamed(HashMap((ordered[1], Some<Key>(new Key.Named("a1"))), (ordered[2], None)));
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

        Selection.Many plain = Assert.IsType<Selection.Many>(Selection.Unselected.Enclosed(ordered, covered, KeyModifiers.Unmodified));
        Assert.Equal(HashSet(ordered[1]), plain.Selected);
        Assert.False(plain.Holds(stray));

        Selection.Many added = Assert.IsType<Selection.Many>(new Selection.Many([ordered[0]]).Enclosed(ordered, covered, KeyModifiers.Unmodified with { Shift = true }));
        Assert.Equal(HashSet(ordered[0], ordered[1]), added.Selected);
        Assert.False(added.Holds(stray));

        Selection.Many toggled = Assert.IsType<Selection.Many>(new Selection.Many([ordered[1]]).Enclosed(ordered, covered, KeyModifiers.Unmodified with { Primary = true }));
        Assert.True(toggled.Selected.IsEmpty);
        Assert.False(toggled.Holds(stray));
    }

    // --- [VIEW_AND_OUTPUT]

    [Fact]
    public void KeyIdentifierIsInjectiveAcrossNamedOrdinalAndHandle()
        => KeyGen.Select(KeyGen).Sample(static (left, right) =>
            Assert.Equal(left == right, string.Equals(left.Identifier, right.Identifier, StringComparison.Ordinal)));

    [Fact]
    public void OutputObeysMonoidLaws() {
        Gen<SKRect> rectGen = Gen.Float[0f, 100f].Select(Gen.Float[0f, 100f], Gen.Float[1f, 50f], Gen.Float[1f, 50f], static (x, y, w, h) => SKRect.Create(x, y, w, h));
        Gen<Output> outputGen = rectGen.Array[0, 3].Select(Gen.Bool, Gen.Int[0, 3], static (rects, hasNotice, effectCount) =>
            new Output(
                toSeq(rects),
                hasNotice ? [new AccessibilityNotice.LayoutChanged()] : [],
                effectCount > 0 ? Some(toSeq(Enumerable.Repeat(IO.pure(unit), effectCount)).Strict()) : None));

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
        Mount after = mounted.Show(updated, NodaTime.Duration.FromMilliseconds(100)).ThrowIfFail();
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
        Mount pressed = mounted.Receive(new InputEvent.Pointer(Edit.Of(EditPhase.Begin, new PointerSample(new SKPoint(20f, 15f))), 1), NodaTime.Duration.FromMilliseconds(10));
        Assert.True(pressed.Captured.IsSome);

        Host lostFocus = active with { Size = new SKSize(400f, 250f), Visibility = Visibility.Shown };
        Mount rehosted = pressed.Rehost(lostFocus, StyleSheet.Base, NodaTime.Duration.FromMilliseconds(20));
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
            Expires = new Expiry(NodaTime.Duration.FromMilliseconds(200), IO.lift(() => {
                expiredCount.Swap(static n => n + 1);
                return unit;
            })),
        };
        View tip = new View.Layer(new View.Box {
            Key = new Key.Named("tip"),
            Width = new Sizing.Fixed(60f),
            Height = new Sizing.Fixed(20f),
        }) {
            Key = new Key.Named("tip-layer"),
            Anchor = Some(Seq<Key>(new Key.Named("anchor"))),
            Trigger = new Trigger.Hover(NodaTime.Duration.FromMilliseconds(150)),
        };
        View root = new View.Overlay(anchor, [tip]) { Key = new Key.Named("root") };
        Mount mounted = Mount.Create(host, StyleSheet.Base, root, shaping).ThrowIfFail();

        Mount hovered = mounted.Receive(new InputEvent.Hover(Some(new SKPoint(20f, 10f))), NodaTime.Duration.FromMilliseconds(50));
        Assert.Empty(hovered.Layers);

        Mount at150 = hovered.Tick(NodaTime.Duration.FromMilliseconds(150), []);
        Assert.Empty(at150.Layers);

        Mount at210 = at150.Tick(NodaTime.Duration.FromMilliseconds(210), []);
        Assert.NotEmpty(at210.Layers);
        Assert.Equal(0, expiredCount.Value);

        Mount left = at210.Receive(new InputEvent.Hover(None), NodaTime.Duration.FromMilliseconds(220));
        Mount expired = left.Tick(NodaTime.Duration.FromMilliseconds(500), []);
        _ = await expired.Output.Effects.IfNone([]).TraverseM(identity).As().RunAsync(TestContext.Current.CancellationToken);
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
        Mount focusedOuter = mounted.Receive(new InputEvent.Perform(Act.Next, new Input.Target.Focused()), NodaTime.Duration.FromMilliseconds(10));
        Option<Seq<Key>> outerFocus = focusedOuter.Focused;
        Assert.True(outerFocus.Exists(static path => path.Last == Some<Key>(new Key.Named("outer"))));

        Mount withModal = focusedOuter.Show(openedView, NodaTime.Duration.FromMilliseconds(20)).ThrowIfFail();
        Assert.True(withModal.Focused.Exists(static path => path.Last == Some<Key>(new Key.Named("inside"))));

        Mount afterClose = withModal.Show(closedView, NodaTime.Duration.FromMilliseconds(30)).ThrowIfFail();
        Assert.Equal(outerFocus, afterClose.Focused);
    }
}
