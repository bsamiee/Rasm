using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using Rasm.Eto.Styling;
using Rasm.Skia.Hosting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitBackdrop : IDisposable {
    private readonly NSView _content;

    private AppKitBackdrop(NSView view, NSView content) {
        (_content, View) = (content, view);
        if (view is NSGlassEffectView glass) glass.ContentView = content;
        else {
            view.WantsLayer = true;
            view.AddSubview(content);
        }
    }

    internal NSView View { get; }

    internal float Spacing { get; private set; }

    internal static Option<AppKitPaneView> ContentOf(NSView view)
        => view switch {
            AppKitPaneView pane => Some(pane),
            NSGlassEffectView { ContentView: AppKitPaneView pane } => Some(pane),
            NSVisualEffectView effect => toSeq(effect.Subviews).Choose(static child => Optional(child as AppKitPaneView)).Head,
            _ => None,
        };

    internal static Option<AppKitBackdrop> Reconciled(
        Option<AppKitBackdrop> prior, Seq<BackdropShape> shapes, SKSize size, NSView content, bool floating, bool hasUnderlay) {
        Option<AppKitBackdrop> next =
            from shape in shapes.Head.Filter(held => shapes.Count is 1 && !AppKitAppearance.ReduceTransparency && held.Frame == SKRect.Create(size))
            from radius in shape.Corners.Uniform.Filter(uniform => uniform is 0f || shape.Curve == CornerCurve.Continuous)
            from backdrop in shape.Backdrop switch {
                Backdrop.Glass { Filters.IsEmpty: true, Refraction.IsNone: true } glass when glass.Style == GlassStyle.Regular || glass.Style == GlassStyle.Clear => Configured(
                    static () => new NSGlassEffectView(), view => {
                        view.Style = glass.Style == GlassStyle.Regular ? NSGlassEffectViewStyle.Regular : NSGlassEffectViewStyle.Clear;
                        view.CornerRadius = radius;
                        view.TintColor = shape.Tint.Alpha.A is > 0d and < 1d ? AppKitAppearance.Tint(shape.Tint) : null;
                    }),
                Backdrop.Blur { Filters.IsEmpty: true } when !hasUnderlay => Configured(static () => new NSVisualEffectView(), view => {
                    view.Material = NSVisualEffectMaterial.Popover;
                    view.BlendingMode = floating ? NSVisualEffectBlendingMode.BehindWindow : NSVisualEffectBlendingMode.WithinWindow;
                    view.State = NSVisualEffectState.Active;
                    Optional(view.Layer).Iter(layer => {
                        layer.CornerRadius = radius;
                        layer.CornerCurve = CACornerCurve.Continuous;
                        layer.MasksToBounds = radius > 0f;
                    });
                }),
                Backdrop.Solid or Backdrop.Blur or Backdrop.Glass => None,
            }
            select SetSpacing(backdrop, shape.Spacing);
        if (next.IsNone) prior.Iter(static held => held.Dispose());
        return next;

        Option<AppKitBackdrop> Configured<TView>(Func<TView> create, Action<TView> configure) where TView : NSView {
            AppKitBackdrop backdrop = prior.Filter(held => held.View is TView).IfNone(() => {
                prior.Iter(static held => held.Dispose());
                return new AppKitBackdrop(create(), content);
            });
            configure((TView)backdrop.View);
            return Some(backdrop);
        }
    }

    private static AppKitBackdrop SetSpacing(AppKitBackdrop backdrop, float spacing) {
        backdrop.Spacing = spacing;
        return backdrop;
    }

    public void Dispose() {
        if (View is NSGlassEffectView glass) glass.ContentView = null;
        else if (ReferenceEquals(_content.Superview, View)) _content.RemoveFromSuperview();
        View.RemoveFromSuperview();
        View.Dispose();
    }
}
