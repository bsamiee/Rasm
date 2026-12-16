using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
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
        Embedded = views.Count == 1
            ? views.Head.Bind(static held => Optional(held.View as NSGlassEffectView).Map(glass => (glass, held.Shape.Frame)))
            : None;
        Below = Embedded.IsSome ? [] : views.Map(static held => held.View);
        Spacing = views.Map(static held => held.Shape.Spacing).Max(0f);
    }

    internal Option<(NSGlassEffectView Glass, SKRect Frame)> Embedded { get; }

    internal Seq<NSView> Below { get; }

    internal float Spacing { get; }

    internal static Option<AppKitBackdrop> Made(Seq<BackdropShape> shapes, Seq<NSView> sources) {
        bool metal = shapes.Exists(static shape => shape.Backdrop is Backdrop.Blur) && sources.Exists(ContainsMetal);
        return shapes.Choose(shape => (shape.Backdrop switch {
            Backdrop.Solid => Option<NSView>.None,
            Backdrop.Blur blur when !metal => Some(Try.lift(() => Blurred(shape, blur)).Run().ToOption().Bind(static view => view)
                .IfNone(() => Glassed(shape, GlassStyle.Regular))),
            Backdrop.Blur => Some<NSView>(Glassed(shape, GlassStyle.Regular)),
            Backdrop.Glass glass => Some<NSView>(Glassed(shape, glass.Style)),
        }).Map(view => (view, shape))).Strict() switch {
            { IsEmpty: true } => None,
            var views => new AppKitBackdrop(views),
        };

        static bool ContainsMetal(NSView view)
            => view is not AppKitHostView && (view.Layer is CAMetalLayer || view.Subviews.Any(ContainsMetal));
    }

    internal Unit Laid(NSView pane, float opacity)
        => Embedded.IsSome ? unit : _views.Iter(held => Optional(held.View.Superview).Iter(seat => {
            SKRect frame = held.Shape.Frame;
            held.View.Frame = seat.ConvertRectFromView(new CGRect(frame.Left, frame.Top, frame.Width, frame.Height), pane);
            held.View.AlphaValue = opacity;
        }));

    // --- [BLUR]

    private static Option<NSView> Blurred(BackdropShape shape, Backdrop.Blur blur)
        => from kind in Optional(Runtime.GetNSObject(Class.GetHandle("CABackdropLayer")))
           from filters in Optional(Runtime.GetNSObject(Class.GetHandle("CAFilter")))
           where filters.RespondsToSelector(s_filter)
           from gaussian in Filtered(filters, "gaussianBlur", "inputRadius", shape.Radius)
           from saturation in Filtered(filters, "colorSaturate", "inputAmount", blur.Saturation)
           from layer in Optional(NSObject.Alloc(new Class(kind.Handle)) as CALayer)
           select Hosted(layer, shape, [gaussian, saturation]);

    private static readonly Selector s_filter = new("filterWithType:");

    private static Option<NSObject> Filtered(NSObject filters, string type, string input, double amount) {
        using NSString kind = new(type);
        using NSString key = new(input);
        using NSNumber value = NSNumber.FromDouble(amount);
        return Optional(filters.PerformSelector(s_filter, kind)).Map(filter => {
            filter.SetValueForKey(value, key);
            return filter;
        });
    }

    private static NSView Hosted(CALayer layer, BackdropShape shape, Seq<NSObject> filters) {
        using NSString key = new("filters");
        using NSArray values = NSArray.FromNSObjects([.. filters]);
        layer.Init();
        layer.SetValueForKey(values, key);
        (layer.CornerRadius, layer.CornerCurve, layer.MasksToBounds) = (shape.Corners.Largest, shape.Curve.Map(circular: CACornerCurve.Circular, continuous: CACornerCurve.Continuous), true);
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
            CornerRadius = shape.Corners.Largest,
        };

    // --- [RELEASE]

    public void Dispose() {
        Embedded.Iter(static held => held.Glass.ContentView = null);
        _views.Iter(static held => {
            held.View.RemoveFromSuperview();
            held.View.Dispose();
        });
    }
}
