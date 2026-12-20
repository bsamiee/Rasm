using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Media;
using System.Windows.Shell;
using Eto.Forms;
using Rasm.Skia.Hosting;
using Rasm.Skia.Styling;

namespace Rasm.Eto.Styling;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal static partial class WpfBackdrop {
    private const int CornerPreference = 33;
    private const int SystemBackdropType = 38;
    private const int NoBackdrop = 1;
    private const int TransientWindow = 3;

    private static readonly Seq<(float Radius, int Preference)> s_corners = [(0f, 1), (4f, 3), (8f, 2)];

    [LibraryImport("dwmapi")]
    private static partial int DwmSetWindowAttribute(nint window, int attribute, in int value, uint size);

    internal static bool Apply(FloatingForm form, Seq<BackdropShape> shapes) {
        float radius = shapes.Map(static shape => shape.Corners.Largest).Max(0f);
        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000))
            _ = Set(form.NativeHandle, CornerPreference, s_corners.MinBy(row => float.Abs(row.Radius - radius)).Preference);

        bool glass = shapes.Exists(static shape => shape.Backdrop is Backdrop.Blur or Backdrop.Glass);
        return OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22621)
            && Optional(form.ControlObject as System.Windows.Window).Exists(window => {
                WindowChrome chrome = Optional(WindowChrome.GetWindowChrome(window))
                    .IfNone(static () => new WindowChrome { CaptionHeight = 0d, ResizeBorderThickness = new Thickness(0d) });
                chrome.GlassFrameThickness = glass ? WindowChrome.GlassFrameCompleteThickness : new Thickness(0d);
                WindowChrome.SetWindowChrome(window, chrome);
                if (glass) window.SetCurrentValue(System.Windows.Controls.Control.BackgroundProperty, Brushes.Transparent);
                else window.InvalidateProperty(System.Windows.Controls.Control.BackgroundProperty);
                return Set(form.NativeHandle, SystemBackdropType, glass ? TransientWindow : NoBackdrop) && glass;
            });
    }

    private static bool Set(nint handle, int attribute, int value) => DwmSetWindowAttribute(handle, attribute, in value, sizeof(int)) >= 0;
}
