using System.Runtime.Versioning;
using AppKit;
using Rasm.UI.Hosting;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitBackdrop : IDisposable {
    private AppKitBackdrop(NSView content) => View.ContentView = content;

    internal NSGlassEffectView View { get; } = new();
    internal float Spacing { get; private set; }

    internal static Option<AppKitBackdrop> Reconciled(Option<AppKitBackdrop> prior, Seq<BackdropShape> shapes, SKSize size, NSView content)
        => shapes switch {
            [{ Backdrop: Backdrop.Glass { Filters.IsEmpty: true, Refraction.IsNone: true } glass } shape]
                when shape.Frame == SKRect.Create(size) && shape.Corners.Uniform.ToNullable() is float radius
                    && (radius == 0f || shape.Curve == CornerCurve.Continuous) => Some(prior.IfNone(() => new AppKitBackdrop(content))).Map(held => {
                        held.View.Style = glass.Style.Map(regular: NSGlassEffectViewStyle.Regular, clear: NSGlassEffectViewStyle.Clear);
                        held.View.CornerRadius = radius;
                        held.Spacing = shape.Spacing;
                        return held;
                    }),
            _ => prior.Iter(static held => held.Dispose()).Return(Option<AppKitBackdrop>.None),
        };

    public void Dispose() {
        View.ContentView = null;
        View.RemoveFromSuperview();
        View.Dispose();
    }
}
