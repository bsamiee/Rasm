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

    public bool PicksPreview => true;

    public HostEvent<Unit> Picked(ColorPicker picker) => Subscriptions.On<MouseEventArgs>(h => picker.MouseUp += h, h => picker.MouseUp -= h).Signal;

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
           let rendered = Subscriptions.On<EventHandler, EventArgs>(static handler => CompositionTarget.Rendering += handler, static handler => CompositionTarget.Rendering -= handler, static handler => handler.Invoke)
               .Within(args => unless(tick(NodaTime.Duration.FromTimeSpan(((RenderingEventArgs)args).RenderingTime)), Products.Clear(frames)).As())
           let link = fun((bool running) => ViewOps.Toggled(frames, running, rendered).Scoped(scope))
           from started in link(true)
           select link;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[SupportedOSPlatform("windows")]
public sealed class WpfInitializer : IPlatformInitializer {
    public void Initialize(Platform platform) => platform.Add<IHostPlatform>(static () => new WpfPlatform());
}
