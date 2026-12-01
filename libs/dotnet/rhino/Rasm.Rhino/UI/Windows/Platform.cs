using System.Runtime.Versioning;
using System.Windows.Media;
using Eto;
using Eto.Forms;
using Microsoft.Win32;
using Rasm.Rhino.UI.Windows;

[assembly: ExportInitializer(typeof(WpfInitializer), PlatformID = "Wpf")]

namespace Rasm.Rhino.UI.Windows;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal sealed class WpfPlatform : IHostPlatform {

    // --- [CHANGES]

    public HostEvent<Unit> Changed { get; } =
        Subscriptions.Merged(
            Subscriptions.On<UserPreferenceChangedEventHandler, UserPreferenceChangedEventArgs>(
                    static handler => SystemEvents.UserPreferenceChanged += handler, static handler => SystemEvents.UserPreferenceChanged -= handler, static handler => handler.Invoke)
                .Choose(static _ => Some(unit)),
            Subscriptions.On<EventHandler, EventArgs>(
                    static handler => SystemEvents.DisplaySettingsChanged += handler, static handler => SystemEvents.DisplaySettingsChanged -= handler, static handler => handler.Invoke)
                .Choose(static _ => Some(unit)));

    // --- [ACCESSIBILITY]

    public IO<AccessibilityDisplay> Accessibility =>
        IO.lift(static () => new AccessibilityDisplay(
            IncreaseContrast: System.Windows.SystemParameters.HighContrast,
            DifferentiateWithoutColor: System.Windows.SystemParameters.HighContrast,
            ReduceTransparency: Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "EnableTransparency", 1) is 0,
            ReduceMotion: !System.Windows.SystemParameters.ClientAreaAnimation));

    // --- [FONTS]

    public IO<Unit> Digits(Control control) =>
        IO.lift(() => Optional(control.ControlObject as System.Windows.DependencyObject)
            .Iter(static native => System.Windows.Documents.Typography.SetNumeralAlignment(native, System.Windows.FontNumeralAlignment.Tabular)));

    // --- [FRAMES]

    public IO<Func<bool, IO<Unit>>> FrameLink(Control view, Func<Duration, bool> tick) =>
        from scope in IO.env
        from frames in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
        let rendered = Subscriptions.Inline<EventHandler, EventArgs>(static handler => CompositionTarget.Rendering += handler, static handler => CompositionTarget.Rendering -= handler, static handler => handler.Invoke)
            .Attach(args => unless(tick(Duration.FromTimeSpan(((RenderingEventArgs)args).RenderingTime)), Products.Clear(frames)).As())
        let link = fun((bool running) => ViewOps.Toggled(frames, running, rendered).Scoped(scope))
        from started in link(true)
        select link;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[SupportedOSPlatform("windows")]
public sealed class WpfInitializer : IPlatformInitializer {
    public void Initialize(Platform platform) => platform.Add<IHostPlatform>(static () => new WpfPlatform());
}
