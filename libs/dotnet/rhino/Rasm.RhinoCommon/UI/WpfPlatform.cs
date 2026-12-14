using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Documents;
using System.Windows.Media;
using Eto;
using Eto.Forms;
using Microsoft.Win32;
using Rasm.RhinoCommon.UI;

[assembly: ExportInitializer(typeof(WpfInitializer), PlatformID = "Wpf")]

namespace Rasm.RhinoCommon.UI;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal sealed class WpfPlatform : IHostPlatform {

    // --- [CHANGES]

    public HostEvent<Unit> Changed { get; } =
        Subscriptions.Merged(
            Subscriptions.On<UserPreferenceChangedEventHandler, UserPreferenceChangedEventArgs>(
                    static handler => SystemEvents.UserPreferenceChanged += handler, static handler => SystemEvents.UserPreferenceChanged -= handler, static handler => handler.Invoke)
                .Signal,
            Subscriptions.On<EventHandler, EventArgs>(
                    static handler => SystemEvents.DisplaySettingsChanged += handler, static handler => SystemEvents.DisplaySettingsChanged -= handler, static handler => handler.Invoke)
                .Signal);

    public HostEvent<Unit> ColorsPicked { get; } = new(nameof(ColorsPicked), static _ => IO.pure(unit));

    // --- [ACCESSIBILITY]

    public IO<AccessibilityDisplay> Accessibility
        => IO.lift(static () => new AccessibilityDisplay(
            IncreaseContrast: SystemParameters.HighContrast,
            DifferentiateWithoutColor: SystemParameters.HighContrast,
            ReduceTransparency: Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "EnableTransparency", 1) is 0,
            ReduceMotion: !SystemParameters.ClientAreaAnimation));

    // --- [FONTS]

    public IO<Unit> Digits(Control control)
        => IO.lift(() => Optional(control.ControlObject as DependencyObject)
            .Iter(static native => Typography.SetNumeralAlignment(native, FontNumeralAlignment.Tabular)));

    // --- [FRAMES]

    public IO<Func<bool, IO<Unit>>> FrameLink(Control view, Func<NodaTime.Duration, bool> tick)
        => from scope in IO.env
           from frames in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           let rendered = ViewOps.Handled<EventHandler, EventArgs>(
               static handler => CompositionTarget.Rendering += handler, static handler => CompositionTarget.Rendering -= handler, static handler => handler.Invoke,
               args => tick(NodaTime.Duration.FromTimeSpan(((RenderingEventArgs)args).RenderingTime)) ? unit : Products.Clear(frames).RunSafe())
           let link = fun((bool running) => ViewOps.Toggled(frames, running, rendered).Scoped(scope))
           from started in link(true)
           select link;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[SupportedOSPlatform("windows")]
public sealed class WpfInitializer : IPlatformInitializer {
    public void Initialize(Platform platform) => platform.Add<IHostPlatform>(static () => new WpfPlatform());
}
