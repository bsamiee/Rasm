using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Media;
using System.Windows.Shell;
using Eto.Forms;
using Rasm.Skia.Hosting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Eto;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal static partial class WpfBackdrop {
    private const int CornerPreference = 33;
    private const int SystemBackdropType = 38;
    private const int NoBackdrop = 1;
    private const int TransientWindow = 3;

    private static readonly Seq<(float Radius, int Preference)> s_corners = [(0f, 1), (4f, 3), (8f, 2)];

    [LibraryImport("dwmapi")]
    private static partial int DwmSetWindowAttribute(nint window, int attribute, in int value, uint size);

    internal static bool Apply(FloatingForm form, SKSize size, Seq<BackdropShape> shapes) {
        Option<BackdropShape> full = shapes.Head.Filter(shape => shapes.Count is 1 && shape.Frame == SKRect.Create(size)
            && shape.Corners.Uniform.Exists(radius => radius is 0f || shape.Curve == CornerCurve.Continuous));
        float radius = full.Bind(static shape => shape.Corners.Uniform).IfNone(0f);
        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000))
            _ = Set(form.NativeHandle, CornerPreference, s_corners.MinBy(row => float.Abs(row.Radius - radius)).Preference);

        bool glass = full.Exists(static shape => shape.Backdrop is Backdrop.Blur { Filters.IsEmpty: true, Saturation: 1d }
            or Backdrop.Glass { Filters.IsEmpty: true, Sheet.IsNone: true })
            && !DisplayChoice.Current.Exists(static choice => choice == DisplayChoice.LessTransparency || choice == DisplayChoice.MoreContrast);
        return OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22621)
            && Optional(form.ControlObject as System.Windows.Window).Exists(window => {
                bool installed = glass && Set(form.NativeHandle, SystemBackdropType, TransientWindow);
                WindowChrome? chrome = WindowChrome.GetWindowChrome(window);
                if (installed) {
                    WindowChrome backing = chrome ?? new WindowChrome { CaptionHeight = 0d, ResizeBorderThickness = new Thickness(0d) };
                    backing.GlassFrameThickness = WindowChrome.GlassFrameCompleteThickness;
                    WindowChrome.SetWindowChrome(window, backing);
                    window.SetCurrentValue(System.Windows.Controls.Control.BackgroundProperty, Brushes.Transparent);
                } else {
                    _ = Set(form.NativeHandle, SystemBackdropType, NoBackdrop);
                    if (chrome is not null && chrome.GlassFrameThickness == WindowChrome.GlassFrameCompleteThickness) {
                        chrome.GlassFrameThickness = new Thickness(0d);
                        window.InvalidateProperty(System.Windows.Controls.Control.BackgroundProperty);
                    }
                }

                return installed;
            });
    }

    private static bool Set(nint handle, int attribute, int value) => DwmSetWindowAttribute(handle, attribute, in value, sizeof(int)) >= 0;
}
