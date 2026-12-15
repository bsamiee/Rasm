using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Hosting;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitBackdrop : IDisposable {

    // --- [STATE]

    private readonly Seq<(NSView View, BackdropShape Shape)> _views;

    private AppKitBackdrop(Seq<(NSView View, BackdropShape Shape)> views) => _views = views;

    internal Option<NSGlassEffectView> Holder => Embedded.Map(static held => held.Glass);

    internal Option<SKRect> Held => Embedded.Map(static held => held.Frame);

    internal Seq<NSView> Below => Embedded.IsSome ? [] : _views.Map(static held => held.View);

    internal float Spacing => _views.Fold(0f, static (most, held) => float.Max(most, held.Shape.Spacing));

    private Option<(NSGlassEffectView Glass, SKRect Frame)> Embedded
        => _views.Head.Filter(_ => _views.Count is 1).Bind(static held => Optional(held.View as NSGlassEffectView).Map(glass => (glass, held.Shape.Frame)));

    internal static AppKitBackdrop Made(Seq<BackdropShape> shapes)
        => new(shapes.Choose(static shape => (shape.Backdrop switch {
            Backdrop.Solid => Option<NSView>.None,
            Backdrop.Blur blur => Some(Blurred(shape, blur).IfNone(() => Glassed(shape, GlassStyle.Regular))),
            Backdrop.Glass glass => Some<NSView>(Glassed(shape, glass.Style)),
        }).Map(view => (view, shape))).Strict());

    internal Unit Laid(NSView pane)
        => Below.Zip(_views.Map(static held => held.Shape.Frame)).Iter(held => Optional(held.First.Superview).Iter(seat =>
            held.First.Frame = seat.ConvertRectFromView(new CGRect(held.Second.Left, held.Second.Top, held.Second.Width, held.Second.Height), pane)));

    // --- [BLUR]

    private static Option<NSView> Blurred(BackdropShape shape, Backdrop.Blur blur)
        => from kind in Optional(Runtime.GetNSObject(Class.GetHandle("CABackdropLayer")))
           from filters in Optional(Runtime.GetNSObject(Class.GetHandle("CAFilter")))
           from layer in Optional(Instance(kind) as CALayer)
           select Hosted(layer, shape, Seq(Filtered(filters, "gaussianBlur", "inputRadius", shape.Radius), Filtered(filters, "colorSaturate", "inputAmount", blur.Saturation)));

    private static NSObject Instance(NSObject kind) {
        NSObject made = NSObject.Alloc(new Class(kind.Handle));
        made.Init();
        return made;
    }

    private static NSObject Filtered(NSObject filters, string type, string input, double amount) {
        NSObject filter = filters.PerformSelector(new Selector("filterWithType:"), new NSString(type));
        filter.SetValueForKey(NSNumber.FromDouble(amount), new NSString(input));
        return filter;
    }

    private static NSView Hosted(CALayer layer, BackdropShape shape, Seq<NSObject> filters) {
        layer.SetValueForKey(NSArray.FromNSObjects([.. filters]), new NSString("filters"));
        (layer.CornerRadius, layer.CornerCurve, layer.MasksToBounds) = (Radius(shape.Corners), shape.Curve.Map(circular: CACornerCurve.Circular, continuous: CACornerCurve.Continuous), true);
        layer.MaskedCorners = Seq(
                (Radius: shape.Corners.TopLeft, Corner: CACornerMask.MinXMaxYCorner),
                (Radius: shape.Corners.TopRight, Corner: CACornerMask.MaxXMaxYCorner),
                (Radius: shape.Corners.BottomRight, Corner: CACornerMask.MaxXMinYCorner),
                (Radius: shape.Corners.BottomLeft, Corner: CACornerMask.MinXMinYCorner))
            .Filter(static row => row.Radius > 0f)
            .Fold(default(CACornerMask), static (held, row) => held | row.Corner);
        return new NSView { Layer = layer, WantsLayer = true };
    }

    // --- [GLASS]

    private static NSGlassEffectView Glassed(BackdropShape shape, GlassStyle style)
        => new() {
            Style = style.Map(regular: NSGlassEffectViewStyle.Regular, clear: NSGlassEffectViewStyle.Clear),
            CornerRadius = Radius(shape.Corners),
            TintColor = AppKitAppearance.Tint(shape.Tint),
        };

    private static float Radius(Corners corners) => float.Max(float.Max(corners.TopLeft, corners.TopRight), float.Max(corners.BottomRight, corners.BottomLeft));

    // --- [RELEASE]

    public void Dispose() {
        Holder.Iter(static glass => glass.ContentView = null);
        _views.Iter(static held => {
            held.View.RemoveFromSuperview();
            held.View.Dispose();
        });
    }
}
