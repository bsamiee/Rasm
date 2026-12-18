using System.Runtime.Versioning;
using AppKit;
using Rasm.UI.Hosting;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitBackdrop : IDisposable {
    private AppKitBackdrop(BackdropShape shape, Backdrop.Glass glass, NSView content) {
        (Frame, Spacing) = (shape.Frame, shape.Spacing);
        View = new NSGlassEffectView {
            ContentView = content,
            Style = glass.Style.Map(regular: NSGlassEffectViewStyle.Regular, clear: NSGlassEffectViewStyle.Clear),
            CornerRadius = shape.Corners.Largest,
        };
    }

    internal NSGlassEffectView View { get; }
    internal SKRect Frame { get; }
    internal float Spacing { get; }

    internal static Option<AppKitBackdrop> Made(Seq<BackdropShape> shapes, SKSize size, NSView content)
        => shapes switch {
            [{ Backdrop: Backdrop.Glass { Filters.IsEmpty: true, Refraction.IsNone: true } glass } shape]
                when shape.Frame == SKRect.Create(size) => new AppKitBackdrop(shape, glass, content),
            _ => None,
        };

    public void Dispose() {
        View.ContentView = null;
        View.RemoveFromSuperview();
        View.Dispose();
    }
}
