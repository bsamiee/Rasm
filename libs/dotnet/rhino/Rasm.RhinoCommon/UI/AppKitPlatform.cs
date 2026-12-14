using System.Runtime.CompilerServices;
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
            Observed(static (deliver, label) => NSColor.Notifications.ObserveSystemColorsChanged((_, _) => Session.Start(deliver(unit), label))),
            Observed(static (deliver, label) => NSApplication.Notifications.ObserveDidChangeScreenParameters((_, _) => Session.Start(deliver(unit), label))),
            Observed(static (deliver, label) => NSWorkspace.SharedWorkspace.NotificationCenter.AddObserver(NSWorkspace.DisplayOptionsDidChangeNotification, _ => Session.Start(deliver(unit), label))));

    public HostEvent<Unit> ColorsPicked { get; } =
        Subscriptions.Merged(
            Observed(static (deliver, label) => NSWindow.Notifications.ObserveWillClose((_, args) => Panelled(args, deliver, label))),
            Observed(static (deliver, label) => NSWindow.Notifications.ObserveDidResignKey((_, args) => Panelled(args, deliver, label))));

    private static void Panelled(NSNotificationEventArgs args, Func<Unit, IO<Unit>> deliver, string label)
        => Conversions.Present(args.Notification.Object is NSColorPanel, label).Iter(held => Session.Start(deliver(unit), held));

    private static HostEvent<Unit> Observed(Func<Func<Unit, IO<Unit>>, string, NSObject> observe, [CallerArgumentExpression(nameof(observe))] string label = "")
        => new(label, deliver => use(() => observe(deliver, label)).Map(unit));

    // --- [ACCESSIBILITY]

    public IO<AccessibilityDisplay> Accessibility
        => IO.lift(static () => NSWorkspace.SharedWorkspace switch {
            var workspace => new AccessibilityDisplay(
                workspace.AccessibilityDisplayShouldIncreaseContrast,
                workspace.AccessibilityDisplayShouldDifferentiateWithoutColor,
                workspace.AccessibilityDisplayShouldReduceTransparency,
                workspace.AccessibilityDisplayShouldReduceMotion),
        });

    // --- [FONTS]

    private readonly AtomHashMap<(float Size, bool Bold), Font> _faces = AtomHashMap<(float Size, bool Bold), Font>();

    public IO<Unit> Digits(Control control)
        => IO.lift(() => Optional(control as CommonControl).Iter(common =>
            common.Font = _faces.FindOrAdd((common.Font.Size, common.Font.Bold), () => Tabular(common.Font.Size, common.Font.Bold))));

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
