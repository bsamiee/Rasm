using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Presentation(Seq<PresentedPane> Panes) {
    public static Presentation Empty { get; } = new(Seq<PresentedPane>());

    public CursorShape Cursor { get; init; } = CursorShape.Default;
    public Option<Key> Focused { get; init; }
    public Option<Key> FocusedElement { get; init; }
    public Option<TextSession> Entering { get; init; }
    public bool Animates { get; init; }

    public Option<Key> KeyboardOwner => Entering.Map(static session => session.Pane) || Focused;

    public Option<PresentedPane> Find(Key pane) => Panes.Find(held => held.Key == pane);

    public Option<PresentedPane> Hit(SKPoint stage, Touches needed) => Panes.Rev().Find(pane => pane.Accepts(stage, needed));

    // --- [ACCESSIBILITY]

    public Seq<AccessibilityNotice> Notices(Presentation prior, Key pane)
        => Find(pane).ToSeq().Bind(held => {
            AccessibilityTree now = held.Accessibility;
            AccessibilityTree was = prior.Find(pane).Map(static shown => shown.Accessibility).IfNone(AccessibilityTree.Empty);
            return Drafted(ReferenceEquals(was, now) ? [] : AccessibilityNotice.Between(was, now), (was, prior.Entering), (now, Entering))
                + FocusedElement.Filter(element => prior.FocusedElement != Some(element) && now.Find(element).IsSome)
                    .Map<AccessibilityNotice>(static element => new AccessibilityNotice.FocusChanged(element)).ToSeq();
        });

    internal static Seq<AccessibilityNotice> Drafted(
        Seq<AccessibilityNotice> projected, (AccessibilityTree Tree, Option<TextSession> Entering) was, (AccessibilityTree Tree, Option<TextSession> Entering) now) {
        return Seq(was.Entering, now.Entering).Somes().Map(static session => session.Field).Distinct().Fold(projected, (notices, field) =>
            (from prior in was.Tree.FindByPath(field)
             from node in now.Tree.FindByPath(field)
             where !prior.Properties.Secret && !node.Properties.Secret
             let details = (prior.Text(was.Entering).Content == node.Text(now.Entering).Content ? AccessibilityChangeKind.None : AccessibilityChangeKind.Text)
                 | (Cursor(prior, was.Entering) == Cursor(node, now.Entering) ? AccessibilityChangeKind.None : AccessibilityChangeKind.Selection)
             where details is not AccessibilityChangeKind.None
             select notices.Exists(notice => notice is AccessibilityNotice.Changed held && held.Element == Some(field))
                 ? notices.Map(notice => notice is AccessibilityNotice.Changed held && held.Element == Some(field) ? held with { Details = held.Details | details } : notice)
                 : notices.Add(new AccessibilityNotice.Changed(field, details))).IfNone(notices));

        static Option<TextSelection> Cursor(AccessibilityNode node, Option<TextSession> entering)
            => node.Text(entering).Selection.Map(static selection => selection with { Text = "" });
    }
}

public sealed record PresentedPane(Key Key, PanePlane Plane, SKRect Frame, Painting Painting) {
    private readonly Option<SKRect> _clip;

    public Option<Key> Region { get; init; }
    public SKRect Clip { get => _clip.IfNone(Frame); init => _clip = value; }
    public float Opacity { get; init; } = 1f;
    public bool Captured { get; init; }
    public Option<(Painting Since, Seq<SKRect> Area)> Damage { get; init; }
    public Seq<BackdropShape> Backdrops { get; init; }
    [Description("Where the pane takes the pointer, in its own points, for a host that states such a region ahead")]
    public Seq<(SKRect Frame, Corners Corners, Touches Takes)> Touches { get; init; }
    public HashMap<Key, (SKRect Frame, SKRect Clip)> Controls { get; init; }
    public AccessibilityTree Accessibility { get; init; } = AccessibilityTree.Empty;

    public bool Visible => Opacity > 0f && Clip is { Width: > 0f, Height: > 0f };

    public SKPoint Local(SKPoint stage) => stage - Frame.Location;

    public SKPoint Staged(SKPoint local) => local + Frame.Location;

    [Description("The part that shows, in the points of the pane")]
    public SKRect LocalClip => SKRect.Create(Local(Clip.Location), Clip.Size);

    [Description("Whether glass or blur in the pane samples what lies behind it")]
    public bool Samples => Backdrops.Exists(static shape => shape.Backdrop is Backdrop.Blur or Backdrop.Glass);

    public bool Accepts(SKPoint stage, Touches needed) {
        SKPoint at = Local(stage);
        return Visible && Clip.Contains(stage)
            && Touches.Exists(shape => shape.Takes.HasFlag(needed) && shape.Frame.Contains(at) && (shape.Corners == Corners.Square || Rounded(shape.Frame, shape.Corners)));

        bool Rounded(SKRect frame, Corners corners) {
            Vector4 radii = corners.Fitted(frame.Size).Clockwise;
            Vector4 divisor = Vector4.ConditionalSelect(Vector4.GreaterThan(radii, Vector4.Zero), radii, Vector4.One);
            Vector4 dx = Vector4.Max(Vector4.Zero, radii - new Vector4(at.X - frame.Left, frame.Right - at.X, frame.Right - at.X, at.X - frame.Left)) / divisor;
            Vector4 dy = Vector4.Max(Vector4.Zero, radii - new Vector4(at.Y - frame.Top, at.Y - frame.Top, frame.Bottom - at.Y, frame.Bottom - at.Y)) / divisor;
            return Vector4.LessThanOrEqualAll(dx * dx + dy * dy, Vector4.One);
        }
    }
}

[Flags]
public enum Touches { None = 0, Press = 1, Menu = 1 << 1, Scroll = 1 << 2, Magnify = 1 << 3 }

[Description("Where a pane stands: in the panel, over the stage, in a window of its own beyond the panel, or in the model at one of the points in Stage.Targets")]
[SmartEnum]
public sealed partial class PanePlane {
    public static readonly PanePlane Docked = new();
    public static readonly PanePlane Above = new();
    public static readonly PanePlane Window = new();
    public static readonly PanePlane Framed = new();
}

public sealed record BackdropShape(Backdrop Backdrop, SKRect Frame, Corners Corners, CornerCurve Curve, Unicolour Tint) {
    public float Radius { get; init; }
    public float Spacing { get; init; }
    public float Opacity { get; init; } = 1f;
    public Option<Unicolour> Transmission { get; init; }

    public Option<SKRect> Visible(SKRect clip)
        => Some(SKRect.Intersect(Frame, clip)).Filter(static visible => visible is { Width: > 0f, Height: > 0f } && Figure.Placeable(visible));

    public Option<SKRect> Sampling(SKRect clip) {
        Option<float> margin = Backdrop switch {
            Backdrop.Solid => None,
            Backdrop.Blur => Some(Radius * FilterFunction.Blur.Reach),
            Backdrop.Glass glass => Some(glass.Sheet.Map(sheet => sheet.Bend(Corners.Largest)).IfNone(0f)),
        };
        return from padding in margin
               from visible in Visible(clip)
               let padded = padding is > 0f and < float.PositiveInfinity
                   && SKRect.Inflate(visible, padding, padding) is var reach && Figure.Placeable(reach) ? reach : visible
               let expanded = FilterEffect.ExpandInput(Backdrop.Effects, padded)
               select Figure.Placeable(expanded) ? expanded : padded;
    }
}
