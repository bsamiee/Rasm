using System.Numerics;
using Rasm.Traversals;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Input;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Rendering;
using Rasm.Presentation.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Presentation.Hosting;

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
    public bool Holds(SKPoint at) {
        Vector4 radii = Corners.Fitted(Frame.Size).Clockwise;
        Vector4 dx = Vector4.Max(Vector4.Zero, radii - new Vector4(at.X - Frame.Left, Frame.Right - at.X, Frame.Right - at.X, at.X - Frame.Left));
        Vector4 dy = Vector4.Max(Vector4.Zero, radii - new Vector4(at.Y - Frame.Top, at.Y - Frame.Top, Frame.Bottom - at.Y, Frame.Bottom - at.Y));
        return Frame.Contains(at) && Vector4.LessThanOrEqualAll(dx * dx + dy * dy, radii * radii);
    }
}

public sealed record BackdropShape(Backdrop Backdrop, SKRect Frame, Corners Corners, CornerCurve Curve, Unicolour Tint) {
    public float Radius { get; init; }
    public float Spacing { get; init; }

    public Option<SKRect> Sampling(SKRect clip)
        => Some(SKRect.Intersect(Frame, clip)).Filter(static visible => visible is { Width: > 0f, Height: > 0f }).Bind(visible => Backdrop switch {
            Backdrop.Solid => None,
            Backdrop.Blur => Some(Expanded(visible, Radius * FilterFunction.Blur.Reach)),
            Backdrop.Glass glass => Some(Expanded(visible, glass.Refraction.Map(static scale => float.Abs(scale) / 2f).IfNone(0f))),
        });

    private SKRect Expanded(SKRect visible, float margin) {
        float reach = margin + Filter.Outset(Backdrop.Effects);
        return float.IsFinite(reach) && reach > 0f ? SKRect.Inflate(visible, reach, reach) : visible;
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

    public sealed record Pasting(Key Pane) : PaneChange;

    public sealed record Browsing(Key Pane, Key Field, FileRules Rules, Option<string> Current, SKRect Beside) : PaneChange;

    public sealed record Closed(Key Pane) : PaneChange;
}

public sealed record PlacedControls<TControl>(
    Func<Key, (SKRect Frame, SKRect Clip), Option<AccessibilityNode>, IO<TControl>> Added,
    Func<TControl, (SKRect Frame, SKRect Clip), IO<TControl>> Moved,
    Func<TControl, IO<Unit>> Removed) where TControl : notnull {
    public HashMap<Key, ((SKRect Frame, SKRect Clip) At, TControl Control)> Controls { get; private init; }

    public IO<Unit> Released => toSeq(Controls.Values).FoldM(unit, (_, held) => Removed(held.Control));

    public IO<PlacedControls<TControl>> Reconciled(PaneChange.Placed placed, Option<AccessibilityTree> spoken)
        => from next in toSeq(placed.Controls.AsIterable()).FoldM(this with { Controls = [] }, (held, wanted) => Placing(held, wanted.Key, wanted.Value, spoken))
           from _ in toSeq(Controls.AsIterable()).Filter(held => !placed.Controls.ContainsKey(held.Key)).FoldM(unit, (_, held) => Removed(held.Value.Control))
           select next;

    private IO<PlacedControls<TControl>> Placing(PlacedControls<TControl> held, Key key, (SKRect Frame, SKRect Clip) at, Option<AccessibilityTree> spoken)
        => Controls.Find(key)
            .Map(prior => prior.At == at ? IO.pure(prior.Control) : Moved(prior.Control, at))
            .IfNone(() => Added(key, at, spoken.Bind(tree => tree.Find(key))))
            .Map(control => held with { Controls = held.Controls.Add(key, (at, control)) })
            .IfFail(error => (held with { Controls = held.Controls.Filter((owned, _) => !Controls.ContainsKey(owned)) }).Released.Bind(_ => IO.fail<PlacedControls<TControl>>(error)));
}
