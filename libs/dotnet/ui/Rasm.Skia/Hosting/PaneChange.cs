using System.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum Touches { None = 0, Press = 1, Menu = 1 << 1, Scroll = 1 << 2, Magnify = 1 << 3 }

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PanePlane {
    public static readonly PanePlane Docked = new();
    public static readonly PanePlane Above = new();
    public static readonly PanePlane Window = new();
    public static readonly PanePlane Framed = new();
}

public readonly record struct TouchShape(SKRect Frame, Corners Corners, Touches Takes) {
    public bool Holds(SKPoint at) => Frame.Contains(at) && (Corners == Corners.Square || WithinCorners(at));

    public bool Accepts(SKPoint at, Touches needed) => Takes.HasFlag(needed) && Holds(at);

    private bool WithinCorners(SKPoint at) {
        Vector4 radii = Corners.Fitted(Frame.Size).Clockwise;
        Vector4 divisor = Vector4.ConditionalSelect(Vector4.GreaterThan(radii, Vector4.Zero), radii, Vector4.One);
        Vector4 dx = Vector4.Max(Vector4.Zero, radii - new Vector4(at.X - Frame.Left, Frame.Right - at.X, Frame.Right - at.X, at.X - Frame.Left)) / divisor;
        Vector4 dy = Vector4.Max(Vector4.Zero, radii - new Vector4(at.Y - Frame.Top, at.Y - Frame.Top, Frame.Bottom - at.Y, Frame.Bottom - at.Y)) / divisor;
        return Vector4.LessThanOrEqualAll(dx * dx + dy * dy, Vector4.One);
    }
}

public sealed record BackdropShape(Backdrop Backdrop, SKRect Frame, Corners Corners, CornerCurve Curve, Unicolour Tint) {
    public float Radius { get; init; }
    public float Spacing { get; init; }

    public Option<SKRect> Visible(SKRect clip)
        => Some(SKRect.Intersect(Frame, clip)).Filter(static visible => visible is { Width: > 0f, Height: > 0f } && SpatialIndex.Finite(visible));

    public Option<SKRect> Sampling(SKRect clip) {
        Option<float> margin = Backdrop switch {
            Backdrop.Solid => None,
            Backdrop.Blur => Some(Radius * FilterFunction.Blur.Reach),
            Backdrop.Glass glass => Some(glass.Refraction.Map(static scale => float.Abs(scale) / 2f).IfNone(0f)),
        };
        return from padding in margin
               from visible in Visible(clip)
               let padded = padding is > 0f and < float.PositiveInfinity
                   && SKRect.Inflate(visible, padding, padding) is var reach && SpatialIndex.Finite(reach) ? reach : visible
               let expanded = Filter.ExpandInput(Backdrop.Effects, padded)
               select SpatialIndex.Finite(expanded) ? expanded : padded;
    }
}

public closed record PaneChange {
    public sealed record Opened(Key Pane, PanePlane Plane) : PaneChange;

    public sealed record Moved(Key Pane, Option<Key> Region, SKRect Frame, SKRect Clip, float Opacity) : PaneChange;

    public sealed record Backed(Key Pane, Seq<BackdropShape> Shapes) : PaneChange;

    public sealed record Touchable(Key Pane, Seq<TouchShape> Shapes) : PaneChange;

    public sealed record Painted(Key Pane, Painting Painting, Seq<SKRect> Damage) : PaneChange;

    public sealed record Placed(Key Pane, HashMap<Key, (SKRect Frame, SKRect Clip)> Controls) : PaneChange;

    public sealed record Spoken(Key Pane, AccessibilityTree Tree, Seq<AccessibilityNotice> Notices) : PaneChange;

    public sealed record Pointing(CursorShape Cursor) : PaneChange;

    public sealed record Entering(Option<TextSession> Session) : PaneChange;

    public sealed record Focused(Option<Key> Pane) : PaneChange;

    public sealed record Lifted(Key Pane, Transfer Transfer, SKPoint At) : PaneChange {
        public Option<Painting> Preview { get; init; }
    }

    public sealed record Copied(Transfer Transfer) : PaneChange;

    public sealed record Pasting(Key Pane, uint Request) : PaneChange;

    public sealed record Browsing(Key Pane, Key Field, FileRules Rules, Option<string> Current, SKRect Beside) : PaneChange;

    public sealed record Closed(Key Pane) : PaneChange;
}
