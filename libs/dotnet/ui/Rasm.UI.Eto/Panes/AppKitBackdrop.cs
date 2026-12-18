using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Rasm.UI.Hosting;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitBackdrop : IDisposable {

    // --- [STATE]

    private readonly Seq<(NSView View, BackdropShape Shape)> _views;

    private AppKitBackdrop(Seq<(NSView View, BackdropShape Shape)> views) {
        _views = views;
        Spacing = views.Map(static held => held.Shape.Spacing).Max(0f);
    }

    internal Seq<NSView> Below => _views.Map(static held => held.View);

    internal float Spacing { get; }

    internal static Option<AppKitBackdrop> Made(Seq<BackdropShape> shapes)
        => shapes.Choose(static shape => (shape.Backdrop switch {
            Backdrop.Solid => Option<NSView>.None,
            Backdrop.Blur => Some<NSView>(Glassed(shape, GlassStyle.Regular)),
            Backdrop.Glass glass => Some<NSView>(Glassed(shape, glass.Style)),
        }).Map(view => (view, shape))).Strict() switch {
            { IsEmpty: true } => None,
            var views => new AppKitBackdrop(views),
        };

    internal Unit Laid(NSView pane, float opacity)
        => _views.Iter(held => Optional(held.View.Superview).Iter(seat => {
            SKRect frame = held.Shape.Frame;
            held.View.Frame = seat.ConvertRectFromView(new CGRect(frame.Left, frame.Top, frame.Width, frame.Height), pane);
            held.View.AlphaValue = opacity;
        }));

    // --- [GLASS]

    private static NSGlassEffectView Glassed(BackdropShape shape, GlassStyle style)
        => new() {
            Style = style.Map(regular: NSGlassEffectViewStyle.Regular, clear: NSGlassEffectViewStyle.Clear),
            CornerRadius = shape.Corners.Largest,
        };

    // --- [RELEASE]

    public void Dispose()
        => _views.Iter(static held => {
            held.View.RemoveFromSuperview();
            held.View.Dispose();
        });
}
