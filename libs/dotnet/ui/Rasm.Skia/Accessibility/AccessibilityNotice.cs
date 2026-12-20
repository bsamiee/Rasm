using LanguageExt.ClassInstances;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum AccessChangeKind {
    None = 0,
    Role = 1 << 0,
    Label = 1 << 1,
    Help = 1 << 2,
    Validation = 1 << 3,
    Value = 1 << 4,
    Text = 1 << 5,
    Selection = 1 << 6,
    Range = 1 << 7,
    Expanded = 1 << 8,
    Enabled = 1 << 9,
    Actions = 1 << 10,
    Structure = 1 << 11,
    Geometry = 1 << 12,
    Relations = 1 << 13,
    Live = 1 << 14,
    Collection = 1 << 15,
    Grid = 1 << 16,
}

[SmartEnum]
public sealed partial class DetentKind {
    public static readonly DetentKind Alignment = new();
    public static readonly DetentKind Limit = new();
}

public closed record AccessibilityNotice {
    public sealed record Announced(Key Element, string Text, AccessLive Live) : AccessibilityNotice;

    public sealed record Changed(Key Element, AccessChangeKind Details) : AccessibilityNotice;

    public sealed record FocusChanged(Key Element) : AccessibilityNotice;

    public sealed record LayoutChanged(Key Element, AccessChangeKind Details) : AccessibilityNotice;

    public sealed record Detent(Key Element, DetentKind Kind) : AccessibilityNotice;

    internal static Seq<AccessibilityNotice> Between(Key pane, AccessibilityTree was, AccessibilityTree now, QuantityFormat format) {
        const AccessChangeKind Shape = AccessChangeKind.Role | AccessChangeKind.Structure;
        Seq<(Key Element, AccessChangeKind Details, Option<AccessibilityNotice> Announcement)> changes = now.Flattened.Map(node => {
            Option<AccessibilityNode> prior = was.FindByPath(node.FullPath);
            Option<string> before = prior.Bind(held => held.LiveText(was.Format));
            Option<string> after = node.LiveText(format);
            return (node.FullPath,
                prior.Map(held => Changes(held, node, spoken: before != after, reformatted: was.Format != format)).IfNone(AccessChangeKind.None),
                after.Filter(_ => after != before).Map<AccessibilityNotice>(words => new Announced(node.FullPath, words, node.Spoken.Live)));
        }).Strict();
        AccessChangeKind paneChange = changes.Fold(
            was.Roots.Map(static node => node.Identity) == now.Roots.Map(static node => node.Identity) ? AccessChangeKind.None : AccessChangeKind.Structure,
            static (held, change) => held | (change.Details & AccessChangeKind.Geometry));
        return changes.Bind(static change => Seq<AccessibilityNotice>(
                new Changed(change.Element, change.Details & ~(Shape | AccessChangeKind.Geometry)),
                new LayoutChanged(change.Element, change.Details & Shape)))
            .Add(new LayoutChanged(pane, paneChange))
            .Filter(static notice => notice is not (Changed { Details: AccessChangeKind.None } or LayoutChanged { Details: AccessChangeKind.None }))
            + changes.Choose(static change => change.Announcement);
    }

    private static AccessChangeKind Changes(AccessibilityNode prior, AccessibilityNode next, bool spoken, bool reformatted) {
        bool rewritten = reformatted && next.Value(None).Exists(static held => held is not AccessValue.Text);
        return Differing(static node => node.Role, AccessChangeKind.Role)
            | Differing(static node => node.Spoken.Label, AccessChangeKind.Label)
            | Differing(static node => node.Spoken.Help, AccessChangeKind.Help)
            | Differing(static node => (node.Spoken.Validation, node.Phase.Has(StyleState.Refused)), AccessChangeKind.Validation)
            | Differing(static node => (node.Value(None), node.Spoken.Chart, node.Selected, node.Phase.Has(StyleState.Mixed)), AccessChangeKind.Value, always: rewritten)
            | Differing(static node => (node.Secret(), node.TextPattern(None).Map(text => (text with { Selection = None }, node.Value(None)))), AccessChangeKind.Text,
                always: rewritten && next.TextPattern(None).IsSome)
            | Differing(static node => (node.RangePattern, node.Spoken.Orientation), AccessChangeKind.Range)
            | Differing(static node => node.Spoken.Expanded, AccessChangeKind.Expanded)
            | Differing(static node => node.Enabled, AccessChangeKind.Enabled)
            | Differing(static node => (node.Actions, node.Spoken.Shortcut), AccessChangeKind.Actions)
            | Differing(static node => (node.Spoken.Relations, node.Spoken.LabelledBy), AccessChangeKind.Relations)
            | Differing(static node => (node.Spoken.Live, node.Spoken.StatusText), AccessChangeKind.Live, always: spoken)
            | Differing(static node => (node.Spoken.Collection, node.CanSelect), AccessChangeKind.Collection)
            | Differing(static node => node.Spoken.Grid, AccessChangeKind.Grid)
            | Differing(static node => (node.Frame, node.VisibleFrame), AccessChangeKind.Geometry)
            | Differing(static node => (node.NativeControl, node.Children.Map(static child => child.Identity)), AccessChangeKind.Structure)
            | Differing(static node => (
                node.Selected && (node.Role.Selectable || node.Spoken.Collection.Exists(static set => set.PositionInSet.IsSome)),
                node.Spoken.Collection.Bind(static set => set.SelectedCount),
                node.Items.Filter(static item => item.Selected).Map(static item => item.FullPath),
                node.Spoken.Relations.Bind(static relations => relations.ActiveDescendant),
                node.TextPattern(None).Bind(static text => text.Selection)
                    .Map(static selection => (selection.Anchor, selection.Focus, selection.Affinity, selection.Marked, selection.Clauses))), AccessChangeKind.Selection);

        AccessChangeKind Differing<T>(Func<AccessibilityNode, T> read, AccessChangeKind kind, bool always = false)
            => always || !EqDefault<T>.Equals(read(prior), read(next)) ? kind : AccessChangeKind.None;
    }
}
