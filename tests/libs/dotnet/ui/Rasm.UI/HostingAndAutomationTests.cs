using System.Globalization;
using System.Numerics;
using CsCheck;
using Microsoft.Extensions.Time.Testing;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Motion;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour.Datasets;
using Xunit.Sdk;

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
        PlacedControls<string> added = await placed.Reconciled(m1).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(["add:slot1"], events.Value);
        Assert.Single(added.Controls);

        PlacedControls<string> repeated = await added.Reconciled(m1).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(["add:slot1"], events.Value);

        View v2 = new View.Flex(PhysicalAxis.Horizontal, [
            new View.Box { Key = new Key.Named("pad"), Width = new Sizing.Fixed(30f), Height = new Sizing.Fixed(20f) },
            new View.Slot { Key = new Key.Named("slot1"), Width = new Sizing.Fixed(40f), Height = new Sizing.Fixed(20f) },
            new View.Slot { Key = new Key.Named("slot2"), Width = new Sizing.Fixed(40f), Height = new Sizing.Fixed(20f) },
        ]);
        Mount m2 = m1.Show(v2, NodaTime.Duration.FromMilliseconds(10)).ThrowIfFail();
        PlacedControls<string> moved = await repeated.Reconciled(m2).RunAsync(TestContext.Current.CancellationToken);
        Assert.Contains("move:slot1:30", events.Value, StringComparer.Ordinal);
        Assert.Contains("add:slot2", events.Value, StringComparer.Ordinal);
        Assert.Equal(2, moved.Controls.Count);

        Mount m3 = m2.Show(v1, NodaTime.Duration.FromMilliseconds(20)).ThrowIfFail();
        PlacedControls<string> removed = await moved.Reconciled(m3).RunAsync(TestContext.Current.CancellationToken);
        Assert.Contains("remove:slot2", events.Value, StringComparer.Ordinal);
        Assert.Single(removed.Controls);

        await removed.Released.RunAsync(TestContext.Current.CancellationToken);
        Assert.Contains("remove:slot1", events.Value, StringComparer.Ordinal);
    }

    // --- [SCENE_HOST]

    [Fact]
    public async Task SceneHostRendersHeadlesslyWithFakeTimeProviderAndTicksTimers() {
        FakeTimeProvider clock = new(new DateTimeOffset(2026, 1, 1, 0, 0, 0, TimeSpan.Zero));
        Atom<int> invalidations = Atom(0);
        Atom<int> applied = Atom(0);
        Atom<int> expired = Atom(0);
        Atom<bool> displayLinkRunning = Atom(value: false);
        Atom<Option<Func<NodaTime.Duration, IO<Unit>>>> tickCallback = Atom(Option<Func<NodaTime.Duration, IO<Unit>>>.None);

        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        SceneBackend backend = new(
            Format: new SKImageInfo(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, srgb),
            Allocated: static info => Optional(SKSurface.Create(info)).ToFin(Fault.Of(UIReason.Refused, info)),
            Invalidated: _ => IO.lift(() => {
                invalidations.Swap(static n => n + 1);
                return unit;
            }),
            DisplayLinked: tick => IO.lift(() => {
                tickCallback.Swap(_ => Some(tick));
                return (Func<bool, IO<Unit>>)(on => IO.lift(() => {
                    displayLinkRunning.Swap(_ => on);
                    return unit;
                }));
            })) {
            Applied = _ => IO.lift(() => {
                applied.Swap(static n => n + 1);
                return unit;
            }),
        };

        using SceneHost sceneHost = new(backend, clock);
        Host host = CoreStateTests.DefaultHost(size: new SKSize(160f, 100f));
        View view = new View.Box {
            Key = new Key.Named("toast"),
            Role = StyleRole.Card,
            Width = new Sizing.Fixed(120f),
            Height = new Sizing.Fixed(40f),
            Expires = new Expiry(NodaTime.Duration.FromMilliseconds(200), IO.lift(() => {
                expired.Swap(static n => n + 1);
                return unit;
            })),
        };

        StyleSheet sheet = new(HashMap((StyleRole.Card, new ViewStyle { Fills = Seq<Material>(new Material.Solid(new ColorValue.Fixed(Css.Red))) })));
        await sceneHost.Rehost(host, sheet).RunAsync(TestContext.Current.CancellationToken);
        await sceneHost.Show(new View.Box { Key = new Key.Named("initial"), Width = new Sizing.Fixed(120f), Height = new Sizing.Fixed(40f) }).RunAsync(TestContext.Current.CancellationToken);
        await sceneHost.Show(view).RunAsync(TestContext.Current.CancellationToken);

        Assert.True(sceneHost.Current.IsSome);
        Assert.True(invalidations.Value >= 1);
        Assert.True(applied.Value >= 1);

        SKSurface surface = (await sceneHost.Paint(1f).RunAsync(TestContext.Current.CancellationToken)).IfNone(static () => throw FailException.ForFailure("expected painted surface"));
        Assert.Equal(160, surface.Canvas.DeviceClipBounds.Width);
        Assert.Equal(100, surface.Canvas.DeviceClipBounds.Height);
        using (SKImage image = surface.Snapshot()) {
            using SKPixmap pixels = image.PeekPixels();
            Assert.Equal(SKColors.Red, pixels.GetPixelColor(60, 20));
        }

        SKSize preferred = sceneHost.Preferred(new SKSize(300f, 300f)).IfNone(static () => throw FailException.ForFailure("expected preferred size"));
        Assert.Equal(new SKSize(120f, 40f), preferred);

        clock.Advance(TimeSpan.FromMilliseconds(250));
        NodaTime.Duration now = await sceneHost.Now.RunAsync(TestContext.Current.CancellationToken);
        Func<NodaTime.Duration, IO<Unit>> tick = tickCallback.Value.IfNone(static () => throw new InvalidOperationException());
        await tick(now).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(1, expired.Value);

        await sceneHost.Released.RunAsync(TestContext.Current.CancellationToken);
        Assert.False(displayLinkRunning.Value);
    }

    // --- [ACCESSIBLE_AND_ELEMENTS]

    [Fact]
    public void AccessibleObeysMonoidLaws() {
        Gen<Accessible> gen = Gen.OneOf("Save", "Open", "Close").Null()
            .Select(Gen.OneOf("Help A", "Help B").Null(), Gen.Bool, Gen.Bool, Gen.Bool, static (label, help, hasRole, expanded, interrupts) =>
                new Accessible {
                    Role = hasRole ? Some(AccessRole.Button) : None,
                    Label = Optional(label),
                    Help = Optional(help),
                    Expanded = hasRole ? Some(expanded) : None,
                    Orientation = expanded ? Some(PhysicalAxis.Horizontal) : None,
                    Interrupts = interrupts ? Some(value: true) : None,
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
    public void AccessValueRangedSpokenFallsBackToZeroPercentForInvalidRange(double value, double min, double max) {
        AccessValue.Ranged ranged = new(value, min, max);
        string spoken = ranged.Spoken(CultureInfo.InvariantCulture);

        Assert.Equal(0d.ToString("P0", CultureInfo.InvariantCulture), spoken, StringComparer.Ordinal);
    }

    [Fact]
    public void AccessValueRangedAndPointFormatUnitsAndCoordinates() {
        Axis.Linear axis = new(AxisRange.Validated(0f, 100f).ThrowIfFail()) { Unit = "mm" };
        Assert.Equal("25 mm", new AccessValue.Ranged(axis, 25d).Spoken(CultureInfo.InvariantCulture), StringComparer.Ordinal);
        Assert.Equal("0.5, 0.25", new AccessValue.Point(PlotPlane.Cartesian.Unit, new Vector2(0.5f, 0.25f)).Spoken(CultureInfo.InvariantCulture), StringComparer.Ordinal);
    }

    [Fact]
    public void AutomationElementProjectedHandlesDeepTreesModalInertAndInlineSpanLinks() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(300f, 100f));

        View deep = Range(0, 300).Fold(
            (View)new View.Text(["Deep Leaf"]) { Key = new Key.Named("leaf") },
            static (inner, depth) => new View.Overlay(inner, []) { Key = new Key.Ordinal((uint)depth) });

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
