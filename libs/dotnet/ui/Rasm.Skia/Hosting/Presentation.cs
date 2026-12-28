using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Input;
using Rasm.Skia.Rendering;
using Rasm.Typography;
using SkiaSharp;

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
            AccessibilityTree now = held.Spoken;
            AccessibilityTree was = prior.Find(pane).Map(static shown => shown.Spoken).IfNone(AccessibilityTree.Empty);
            return Drafted(ReferenceEquals(was, now) ? [] : AccessibilityNotice.Between(pane, was, now, now.Format), (was, prior.Entering), (now, Entering))
                + FocusedElement.Filter(element => prior.FocusedElement != Some(element) && now.Find(element).IsSome)
                    .Map<AccessibilityNotice>(static element => new AccessibilityNotice.FocusChanged(element)).ToSeq();
        });

    internal static Seq<AccessibilityNotice> Drafted(
        Seq<AccessibilityNotice> projected, (AccessibilityTree Tree, Option<TextSession> Entering) was, (AccessibilityTree Tree, Option<TextSession> Entering) now) {
        return Seq(was.Entering, now.Entering).Somes().Map(static session => session.Field).Distinct().Fold(projected, (notices, field) =>
            (from prior in was.Tree.FindByPath(field)
             from node in now.Tree.FindByPath(field)
             where !prior.Secret(was.Entering) && !node.Secret(now.Entering)
             let details = (prior.Text(was.Entering).Content == node.Text(now.Entering).Content ? AccessChangeKind.None : AccessChangeKind.Text)
                 | (Cursor(prior, was.Entering) == Cursor(node, now.Entering) ? AccessChangeKind.None : AccessChangeKind.Selection)
             where details is not AccessChangeKind.None
             select notices.Exists(notice => notice is AccessibilityNotice.Changed held && held.Element == field)
                 ? notices.Map(notice => notice is AccessibilityNotice.Changed held && held.Element == field ? held with { Details = held.Details | details } : notice)
                 : notices.Add(new AccessibilityNotice.Changed(field, details))).IfNone(notices));

        static Option<TextSelection> Cursor(AccessibilityNode node, Option<TextSession> entering)
            => node.Text(entering).Selection.Map(static selection => selection with { Text = "" });
    }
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
