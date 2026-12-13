using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Foundation;
using Rasm.RhinoCommon.UI.Mac;

[assembly: ExportInitializer(typeof(AppKitInitializer), PlatformID = "macOS")]

namespace Rasm.RhinoCommon.UI.Mac;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitPlatform : IHostPlatform {

    // --- [CHANGES]

    public HostEvent<Unit> Changed { get; } =
        Subscriptions.Merged(
            Observed(static (deliver, label) => NSColor.Notifications.ObserveSystemColorsChanged((_, _) => Session.Start(deliver(unit), label))),
            Observed(static (deliver, label) => NSApplication.Notifications.ObserveDidChangeScreenParameters((_, _) => Session.Start(deliver(unit), label))),
            Observed(static (deliver, label) => NSWorkspace.SharedWorkspace.NotificationCenter.AddObserver(NSWorkspace.DisplayOptionsDidChangeNotification, _ => Session.Start(deliver(unit), label))));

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

    private readonly Dictionary<(float Size, bool Bold), Font?> _faces = [];

    public IO<Unit> Digits(Control control)
        => IO.lift(() => Optional(control as CommonControl).Iter(common => {
            (float size, bool bold) = (common.Font.Size, common.Font.Bold);
            ref Font? cached = ref CollectionsMarshal.GetValueRefOrAddDefault(_faces, (size, bold), out _);
            if (cached is { } available) {
                common.Font = available;
                return;
            }

            Font.IHandler handler = Platform.Instance.Create<Font.IHandler>();
            ((WidgetHandler<NSFont, Font>)handler).Control = Conversions.Required(
                NSFont.MonospacedDigitSystemFontOfSize(size, bold ? NSFontWeight.Bold : NSFontWeight.Regular)).ThrowIfFail();
            Font created = new(handler);
            cached = created;
            common.Font = created;
        })).OnUiThread();

    // --- [FRAMES]

    public IO<Func<bool, IO<Unit>>> FrameLink(Control view, Func<NodaTime.Duration, bool> tick)
        => from host in IO.lift(() => Conversions.Required(view.ControlObject switch {
            NSView content => content,
            NSWindow window => window.ContentView,
            _ => null,
        }))
           from relay in use(() => new NSMenuItem("", (sender, _) => Session.Run(IO.lift(() => Conversions.Required(sender as CADisplayLink).Map(ticked => ticked.Paused = !tick(NodaTime.Duration.FromSeconds(ticked.TargetTimestamp)))))))
           from link in use(IO.lift(() => (Conversions.Required(relay.Target), Conversions.Required(relay.Action)).Apply((target, action) => host.GetDisplayLink(target, action)).As()), static held => Products.Each(Seq(IO.lift(held.Invalidate), IO.lift(held.Dispose))).Map(unit))
           from scheduled in IO.lift(() => link.AddToRunLoop(NSRunLoop.Main, NSRunLoopMode.Common))
           select fun((bool running) => IO.lift(() => { link.Paused = !running; }));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class AppKitInitializer : IPlatformInitializer {
    public void Initialize(Platform platform) => platform.Add<IHostPlatform>(static () => new AppKitPlatform());
}
