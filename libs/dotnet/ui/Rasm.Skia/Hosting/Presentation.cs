using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Input;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Presentation(Seq<PresentedPane> Panes) {
    public static Presentation Empty { get; } = new(Seq<PresentedPane>());

    public CursorShape Cursor { get; init; } = CursorShape.Default;
    public Option<Key> Focused { get; init; }
    public Option<TextSession> Entering { get; init; }
    public bool Animates { get; init; }

    public Option<Key> KeyboardOwner => Entering.Map(static session => session.Pane) || Focused;

    public Option<PresentedPane> Find(Key pane) => Panes.Find(held => held.Key == pane);

    public Option<PresentedPane> Hit(SKPoint stage, Touches needed) => Panes.Rev().Find(pane => pane.Accepts(stage, needed));
}

public sealed record PresentedPane(Key Key, PanePlane Plane, SKRect Frame, Painting Painting) {
    public Option<Key> Region { get; init; }
    public SKRect Clip { get; init; } = Frame;
    public float Opacity { get; init; } = 1f;
    public bool Captured { get; init; }
    public Option<(Painting Since, Seq<SKRect> Area)> Damage { get; init; }
    public Seq<BackdropShape> Backdrops { get; init; }
    public Seq<TouchShape> Touches { get; init; }
    public HashMap<Key, (SKRect Frame, SKRect Clip)> Controls { get; init; }
    public AccessibilityTree Spoken { get; init; } = AccessibilityTree.Empty;

    public bool Visible => Opacity > 0f && Clip is { Width: > 0f, Height: > 0f };

    public SKPoint Local(SKPoint stage) => stage - Frame.Location;

    public SKPoint Staged(SKPoint local) => local + Frame.Location;

    public bool Accepts(SKPoint stage, Touches needed) => Visible && Clip.Contains(stage) && Touches.Exists(shape => shape.Accepts(Local(stage), needed));
}
