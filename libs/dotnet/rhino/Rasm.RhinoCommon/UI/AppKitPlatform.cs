using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Foundation;
using Rasm.RhinoCommon.UI;

[assembly: ExportInitializer(typeof(AppKitInitializer), PlatformID = "macOS")]

namespace Rasm.RhinoCommon.UI;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitPlatform : IHostPlatform {

    // --- [CHANGES]

    public HostEvent<Unit> Changed { get; } =
        Subscriptions.Merged(
            Observed(NSNotificationCenter.DefaultCenter, NSColor.SystemColorsChanged),
            Observed(NSNotificationCenter.DefaultCenter, NSApplication.DidChangeScreenParametersNotification),
            Observed(NSWorkspace.SharedWorkspace.NotificationCenter, NSWorkspace.DisplayOptionsDidChangeNotification)).Signal;

    public bool PicksPreview => Mouse.IsAnyButtonPressed(MouseButtons.Primary);

    public HostEvent<Unit> Picked(ColorPicker picker)
        => Subscriptions.Merged(Subscriptions.On<MouseEventArgs>(h => picker.MouseUp += h, h => picker.MouseUp -= h).Signal, s_panelLeft);

    private static readonly HostEvent<Unit> s_panelLeft =
        Subscriptions.Merged(
            Observed(NSNotificationCenter.DefaultCenter, NSWindow.WillCloseNotification),
            Observed(NSNotificationCenter.DefaultCenter, NSWindow.DidResignKeyNotification)).Choose(static raised => Conversions.Present(raised.Object is NSColorPanel, unit));

    private static HostEvent<NSNotification> Observed(NSNotificationCenter center, NSString name)
        => new(name, (_, deliver) => use(() => center.AddObserver(name, Subscriptions.Guarded(deliver, name))).Map(unit));

    // --- [ACCESSIBILITY]

    public IO<AccessibilityDisplay> Accessibility
        => IO.lift(static () => NSWorkspace.SharedWorkspace).Map(static workspace => new AccessibilityDisplay(
            workspace.AccessibilityDisplayShouldIncreaseContrast,
            workspace.AccessibilityDisplayShouldDifferentiateWithoutColor,
            workspace.AccessibilityDisplayShouldReduceTransparency,
            workspace.AccessibilityDisplayShouldReduceMotion));

    // --- [FONTS]

    public IO<Unit> Digits(Control control)
        => IO.lift(() => Optional(control as CommonControl).Iter(static common => common.Font = Tabular(common.Font.Size, common.Font.Bold)));

    private static Font Tabular(float size, bool bold) {
        Font.IHandler handler = Platform.Instance.Create<Font.IHandler>();
        ((WidgetHandler<NSFont, Font>)handler).Control = Conversions.Required(NSFont.MonospacedDigitSystemFontOfSize(size, bold ? NSFontWeight.Bold : NSFontWeight.Regular)).ThrowIfFail();
        return new(handler);
    }

    // --- [FRAMES]

    public IO<Func<bool, IO<Unit>>> FrameLink(Control view, Func<NodaTime.Duration, bool> tick)
        => from host in IO.lift(() => Conversions.Required(view.ControlObject switch {
            NSView content => content,
            NSWindow window => window.ContentView,
            _ => null,
        }))
           from relay in use(() => new NSMenuItem("", (sender, _) => Session.Run(
               () => Conversions.Required(sender as CADisplayLink).Map(ticked => ticked.Paused = !tick(NodaTime.Duration.FromSeconds(ticked.TargetTimestamp))), failed: true)))
           from link in use(
               IO.lift(() => (Conversions.Required(relay.Target), Conversions.Required(relay.Action)).Apply((target, action) => host.GetDisplayLink(target, action)).As()),
               static held => IO.lift(() => {
                   held.Invalidate();
                   held.Dispose();
               }))
           from scheduled in IO.lift(() => link.AddToRunLoop(NSRunLoop.Main, NSRunLoopMode.Common))
           select fun((bool running) => IO.lift(() => { link.Paused = !running; }));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class AppKitInitializer : IPlatformInitializer {
    public void Initialize(Platform platform) => platform.Add<IHostPlatform>(static () => new AppKitPlatform());
}
