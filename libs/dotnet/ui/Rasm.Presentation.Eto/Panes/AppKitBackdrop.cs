using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using Rasm.Presentation.Eto.Styling;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitBackdrop : IDisposable {
    private readonly NSView _content;
    private readonly bool _glass;

    private AppKitBackdrop(NSGlassEffectView glass, NSView content) {
        (_content, _glass, View) = (content, true, glass);
        glass.ContentView = content;
    }

    private AppKitBackdrop(NSVisualEffectView effect, NSView content) {
        (_content, _glass, View) = (content, false, effect);
        effect.WantsLayer = true;
        effect.AddSubview(content);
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
        if (AppKitAppearance.ReduceTransparency) {
            prior.Iter(static held => held.Dispose());
            return None;
        }

        return shapes switch {
            [{ Backdrop: Backdrop.Glass { Filters.IsEmpty: true, Refraction.IsNone: true } glass } shape]
                when MatchesSurface(shape, size, out float radius) => Some(ReuseGlass(prior, content)).Map(held => {
                    NSGlassEffectView glassView = (NSGlassEffectView)held.View;
                    glassView.Style = glass.Style.Map(regular: NSGlassEffectViewStyle.Regular, clear: NSGlassEffectViewStyle.Clear);
                    glassView.CornerRadius = radius;
                    glassView.TintColor = shape.Tint.Alpha.A is > 0d and < 1d ? AppKitAppearance.Tint(shape.Tint) : null;
                    held.Spacing = shape.Spacing;
                    return held;
                }),
            [{ Backdrop: Backdrop.Blur { Filters.IsEmpty: true } } shape]
                when !hasUnderlay && MatchesSurface(shape, size, out float radius) => Some(ReuseBlur(prior, content)).Map(held => {
                    NSVisualEffectView effect = (NSVisualEffectView)held.View;
                    effect.Material = NSVisualEffectMaterial.Popover;
                    effect.BlendingMode = floating ? NSVisualEffectBlendingMode.BehindWindow : NSVisualEffectBlendingMode.WithinWindow;
                    effect.State = NSVisualEffectState.Active;
                    if (effect.Layer is { } layer) {
                        layer.CornerRadius = radius;
                        layer.CornerCurve = CACornerCurve.Continuous;
                        layer.MasksToBounds = radius > 0f;
                    }

                    held.Spacing = shape.Spacing;
                    return held;
                }),
            _ => prior.Iter(static held => held.Dispose()).Return(Option<AppKitBackdrop>.None),
        };
    }

    private static bool MatchesSurface(BackdropShape shape, SKSize size, out float radius) {
        if (shape.Frame == SKRect.Create(size) && shape.Corners.Uniform.ToNullable() is float uniform && (uniform is 0f || shape.Curve == CornerCurve.Continuous)) {
            radius = uniform;
            return true;
        }

        radius = 0f;
        return false;
    }

    private static AppKitBackdrop ReuseGlass(Option<AppKitBackdrop> prior, NSView content)
        => prior.Filter(static held => held._glass).IfNone(() => {
            prior.Iter(static held => held.Dispose());
            return new AppKitBackdrop(new NSGlassEffectView(), content);
        });

    private static AppKitBackdrop ReuseBlur(Option<AppKitBackdrop> prior, NSView content)
        => prior.Filter(static held => !held._glass).IfNone(() => {
            prior.Iter(static held => held.Dispose());
            return new AppKitBackdrop(new NSVisualEffectView(), content);
        });

    public void Dispose() {
        if (View is NSGlassEffectView glass) glass.ContentView = null;
        else if (ReferenceEquals(_content.Superview, View)) _content.RemoveFromSuperview();
        View.RemoveFromSuperview();
        View.Dispose();
    }
}
