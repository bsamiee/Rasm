using AppKit;
using CoreAnimation;
using Rasm.Skia.Hosting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.AppKit;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AppKitBackdrop {
    internal static Seq<(BackdropShape Shape, NSView View)> Reconciled(
        Seq<(BackdropShape Shape, NSView View)> prior, Seq<BackdropShape> shapes, bool floating, bool pictured) {
        Seq<(BackdropShape Shape, NSView View)> next = !DisplayChoice.Current.Contains(DisplayChoice.LessTransparency) && shapes.ForAll(shape => Supported(shape, pictured))
            ? shapes.Map((shape, index) => (shape, Configured(prior.At(index).Map(static held => held.View), shape, floating))).Strict() : [];
        prior.Filter(held => !next.Exists(kept => ReferenceEquals(kept.View, held.View))).Iter(static held => Removed(held.View));
        return next;
    }

    private static bool Supported(BackdropShape shape, bool pictured)
        => shape.Corners.Uniform.Exists(uniform => uniform is 0f || shape.Curve == CornerCurve.Continuous) && shape.Backdrop switch {
            Backdrop.Glass { Filters.IsEmpty: true, Sheet.IsNone: true } glass => glass.Style == GlassStyle.Regular || glass.Style == GlassStyle.Clear,
            Backdrop.Blur { Filters.IsEmpty: true } => !pictured,
            Backdrop.Solid or Backdrop.Blur or Backdrop.Glass => false,
        };

    private static NSView Configured(Option<NSView> prior, BackdropShape shape, bool floating) {
        float radius = shape.Corners.Uniform.IfNone(0f);
        if (shape.Backdrop is Backdrop.Glass glass) {
            NSGlassEffectView view = prior.Bind(static held => Optional(held as NSGlassEffectView)).IfNone(static () => new NSGlassEffectView());
            view.Style = glass.Style == GlassStyle.Clear ? NSGlassEffectViewStyle.Clear : NSGlassEffectViewStyle.Regular;
            view.CornerRadius = radius;
            view.TintColor = shape.Tint.Alpha.A is > 0d and < 1d ? AppKitAppearance.Tint(shape.Tint) : null;
            return view;
        }

        NSVisualEffectView blur = prior.Bind(static held => Optional(held as NSVisualEffectView))
            .IfNone(static () => new NSVisualEffectView { WantsLayer = true, Material = NSVisualEffectMaterial.Popover, State = NSVisualEffectState.Active });
        blur.BlendingMode = floating ? NSVisualEffectBlendingMode.BehindWindow : NSVisualEffectBlendingMode.WithinWindow;
        Optional(blur.Layer).Iter(layer => (layer.CornerRadius, layer.CornerCurve, layer.MasksToBounds) = (radius, CACornerCurve.Continuous, radius > 0f));
        return blur;
    }

    internal static void Removed(NSView view) {
        view.RemoveFromSuperview();
        view.Dispose();
    }
}
