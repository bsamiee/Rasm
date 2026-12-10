using System.Globalization;
using System.Numerics;
using CsCheck;
using Microsoft.Extensions.Time.Testing;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Motion;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class HostingAndAutomationTests {

    // --- [HOST_AND_PLACED_CONTROLS]

    [Fact]
    public async Task PlacedControlsReconcilesAddMoveRemoveAndReleaseLifecycle() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(200f, 100f));
        Atom<Seq<string>> events = Atom(Seq<string>());
        PlacedControls<string> placed = new(
            Added: (slot, _) => IO.lift(() => {
                string id = slot.Path.Last.Map(static k => k.Identifier).IfNone("root");
                events.Swap(prior => prior.Add($"add:{id}"));
                return id;
            }),
            Moved: (control, slot) => IO.lift(() => {
                events.Swap(prior => prior.Add(string.Create(CultureInfo.InvariantCulture, $"move:{control}:{(int)slot.Frame.Left}")));
                return control;
            }),
            Removed: control => IO.lift(() => {
                events.Swap(prior => prior.Add($"remove:{control}"));
                return unit;
            }));

        View v1 = new View.Flex(PhysicalAxis.Horizontal, [
            new View.Box { Key = new Key.Named("pad"), Width = new Sizing.Fixed(10f), Height = new Sizing.Fixed(20f) },
            new View.Slot { Key = new Key.Named("slot1"), Width = new Sizing.Fixed(40f), Height = new Sizing.Fixed(20f) },
        ]);
        Mount m1 = Mount.Create(host, StyleSheet.Empty, v1, shaping).ThrowIfFail();
        placed = await placed.Reconciled(m1).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(["add:slot1"], events.Value);
        Assert.Single(placed.Controls);

        placed = await placed.Reconciled(m1).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(["add:slot1"], events.Value);

        View v2 = new View.Flex(PhysicalAxis.Horizontal, [
            new View.Box { Key = new Key.Named("pad"), Width = new Sizing.Fixed(30f), Height = new Sizing.Fixed(20f) },
            new View.Slot { Key = new Key.Named("slot1"), Width = new Sizing.Fixed(40f), Height = new Sizing.Fixed(20f) },
            new View.Slot { Key = new Key.Named("slot2"), Width = new Sizing.Fixed(40f), Height = new Sizing.Fixed(20f) },
        ]);
        Mount m2 = m1.Show(v2, Duration.FromMilliseconds(10)).ThrowIfFail();
        placed = await placed.Reconciled(m2).RunAsync(TestContext.Current.CancellationToken);
        Assert.Contains("move:slot1:30", events.Value, StringComparer.Ordinal);
        Assert.Contains("add:slot2", events.Value, StringComparer.Ordinal);
        Assert.Equal(2, placed.Controls.Count);

        Mount m3 = m2.Show(v1, Duration.FromMilliseconds(20)).ThrowIfFail();
        placed = await placed.Reconciled(m3).RunAsync(TestContext.Current.CancellationToken);
        Assert.Contains("remove:slot2", events.Value, StringComparer.Ordinal);
        Assert.Single(placed.Controls);

        await placed.Released.RunAsync(TestContext.Current.CancellationToken);
        Assert.Contains("remove:slot1", events.Value, StringComparer.Ordinal);
    }

    [Fact]
    public void VisibilityAndBlendingTablesMatchRules() {
        Assert.Equal(Visibility.Hidden, Visibility.Of(shown: false, hasKeyFocus: true));
        Assert.Equal(Visibility.Shown, Visibility.Of(shown: true, hasKeyFocus: false));
        Assert.Equal(Visibility.Active, Visibility.Of(shown: true, hasKeyFocus: true));

        Assert.True(Blending.WithinWindow.Native(overSlot: true));
        Assert.True(Blending.WithinWindow.Native(overSlot: false));
        Assert.False(Blending.BehindWindow.Native(overSlot: true));
        Assert.True(Blending.BehindWindow.Native(overSlot: false));
        Assert.False(Blending.Raster.Native(overSlot: false));
    }

    // --- [SCENE_HOST]

    [Fact]
    public async Task SceneHostRendersHeadlesslyWithFakeTimeProviderAndTicksTimers() {
        FakeTimeProvider clock = new(new DateTimeOffset(2026, 1, 1, 0, 0, 0, TimeSpan.Zero));
        Atom<int> invalidations = Atom(0);
        Atom<int> applied = Atom(0);
        Atom<int> expired = Atom(0);
        Atom<bool> displayLinkRunning = Atom(value: false);
        Atom<Option<Func<Duration, IO<Unit>>>> tickCallback = Atom(Option<Func<Duration, IO<Unit>>>.None);

        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        SceneBackend backend = new(
            Format: new SKImageInfo(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, srgb),
            Allocated: static info => Optional(SKSurface.Create(info)).ToFin(Fault.Of(UIReason.Refused, info)),
            Invalidated: _ => IO.lift(() => { invalidations.Swap(static n => n + 1); return unit; }),
            DisplayLinked: tick => IO.lift(() => {
                tickCallback.Swap(_ => Some(tick));
                return (Func<bool, IO<Unit>>)(on => IO.lift(() => { displayLinkRunning.Swap(_ => on); return unit; }));
            })) {
            Applied = _ => IO.lift(() => { applied.Swap(static n => n + 1); return unit; }),
        };

        using SceneHost sceneHost = new(backend, clock);
        Host host = CoreStateTests.DefaultHost(size: new SKSize(160f, 100f));
        View view = new View.Box {
            Key = new Key.Named("toast"),
            Role = StyleRole.Card,
            Width = new Sizing.Fixed(120f),
            Height = new Sizing.Fixed(40f),
            Expires = new Expiry(Duration.FromMilliseconds(200), IO.lift(() => { expired.Swap(static n => n + 1); return unit; })),
        };

        await sceneHost.Rehost(host, StyleSheet.Base).RunAsync(TestContext.Current.CancellationToken);
        await sceneHost.Show(new View.Box { Key = new Key.Named("initial"), Width = new Sizing.Fixed(120f), Height = new Sizing.Fixed(40f) }).RunAsync(TestContext.Current.CancellationToken);
        await sceneHost.Show(view).RunAsync(TestContext.Current.CancellationToken);

        Assert.True(sceneHost.Current.IsSome);
        Assert.True(invalidations.Value >= 1);
        Assert.True(applied.Value >= 1);

        Option<SKSurface> painted = await sceneHost.Paint(1f).RunAsync(TestContext.Current.CancellationToken);
        Assert.True(painted.IsSome);
        Assert.True(sceneHost.Preferred(new SKSize(300f, 300f)).IsSome);

        clock.Advance(TimeSpan.FromMilliseconds(250));
        Duration now = await sceneHost.Now.RunAsync(TestContext.Current.CancellationToken);
        Func<Duration, IO<Unit>> tick = tickCallback.Value.IfNone(static () => throw new InvalidOperationException());
        await tick(now).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(1, expired.Value);

        await sceneHost.Released.RunAsync(TestContext.Current.CancellationToken);
        Assert.False(displayLinkRunning.Value);
    }

    // --- [ACCESSIBLE_AND_ELEMENTS]

    [Fact]
    public void AccessibleObeysMonoidLaws() {
        Gen<Accessible> gen = Gen.OneOf("Save", "Open", "Close").Null()
            .Select(Gen.OneOf("Help A", "Help B").Null(), Gen.Bool, static (label, help, hasRole) =>
                new Accessible {
                    Role = hasRole ? Some(AccessRole.Button) : None,
                    Label = Optional(label),
                    Help = Optional(help),
                });

        gen.Select(gen, gen).Sample(static (a, b, c) => {
            Assert.Equal(a, Accessible.Empty.Combine(a));
            Assert.Equal(a, a.Combine(Accessible.Empty));
            Assert.Equal(a.Combine(b).Combine(c), a.Combine(b.Combine(c)));
        });
    }

    [Theory]
    [InlineData(5d, 5d, 5d)]
    [InlineData(7d, 5d, 5d)]
    [InlineData(double.NaN, 0d, 10d)]
    public void AccessValueRangedSpokenNeverEmitsNaNOrInfinityOnDegenerateRange(double value, double min, double max) {
        AccessValue.Ranged ranged = new(value, min, max);
        string spoken = ranged.Spoken(CultureInfo.InvariantCulture);

        Assert.DoesNotContain("NaN", spoken, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("Infinity", spoken, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("∞", spoken, StringComparison.Ordinal);
    }

    [Fact]
    public void AccessValueFormatsTextAxisAndPointAndCheckMapsBoolOptions() {
        Assert.Equal("Ready", new AccessValue.Text("Ready").Spoken(CultureInfo.InvariantCulture), StringComparer.Ordinal);
        Axis.Linear axis = new(AxisRange.Validated(0f, 100f).ThrowIfFail()) { Unit = "mm" };
        Assert.Contains("mm", new AccessValue.Ranged(axis, 25d).Spoken(CultureInfo.InvariantCulture), StringComparison.Ordinal);
        Assert.Contains("0.5", new AccessValue.Point(PlotPlane.Cartesian.Unit, new Vector2(0.5f, 0.25f)).Spoken(CultureInfo.InvariantCulture), StringComparison.Ordinal);

        Assert.Equal(Automation.Check.On, Automation.Check.Of(Some(value: true)));
        Assert.Equal(Automation.Check.Off, Automation.Check.Of(Some(value: false)));
        Assert.Equal(Automation.Check.Mixed, Automation.Check.Of(None));
    }

    [Fact]
    public void AutomationElementProjectedHandlesDeepTreesModalInertAndInlineSpanLinks() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(300f, 100f));

        View deep = new View.Text(["Deep Leaf"]) { Key = new Key.Named("leaf") };
        for (int depth = 0; depth < 300; depth++)
            deep = new View.Overlay(deep, []) { Key = new Key.Ordinal((uint)depth) };

        Mount deepMount = Mount.Create(host, StyleSheet.Empty, deep, shaping).ThrowIfFail();
        Seq<AutomationElement> flattened = AutomationElement.Flattened(deepMount.Tree);
        Assert.Contains(flattened, static element => element.Accessible.Label == Some("Deep Leaf"));

        View inlineLinks = new View.Text([
            new Span("Read "),
            new Span("docs") { Role = StyleRole.Link, Part = new Part.Press(static _ => IO.pure(unit)) },
            new Span(" now"),
        ]) { Key = new Key.Named("paragraph") };
        Mount linkMount = Mount.Create(host, StyleSheet.Base, inlineLinks, shaping).ThrowIfFail();
        Seq<AutomationElement> linkElements = AutomationElement.Flattened(linkMount.Tree);
        Assert.Contains(linkElements, static element => element.Role == AccessRole.Link && element.Accessible.Label == Some("docs"));

        View withModal = new View.Overlay(
            new View.Text(["Background"]) { Key = new Key.Named("bg") },
            [new View.Layer(new View.Text(["Dialog"]) { Key = new Key.Named("fg") }) { Key = new Key.Named("dlg"), Anchor = None, Modal = true }]);
        Mount modalMount = Mount.Create(host, StyleSheet.Empty, withModal, shaping).ThrowIfFail();
        Seq<AutomationElement> modalElements = AutomationElement.Flattened(modalMount.Tree);
        Assert.DoesNotContain(modalElements, static element => element.Accessible.Label == Some("Background"));
        Assert.Contains(modalElements, static element => element.Accessible.Label == Some("Dialog"));
    }
}
