using LanguageExt.ClassInstances;
using Rasm.Editing;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum AccessibilityChangeKind {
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

public closed record AccessibilityNotice {
    public sealed record Announced(Key Element, string Text, LiveRegion Live) : AccessibilityNotice;

    public sealed record Changed(Option<Key> Element, AccessibilityChangeKind Details) : AccessibilityNotice;

    public sealed record FocusChanged(Key Element) : AccessibilityNotice;

    internal static Seq<AccessibilityNotice> Between(AccessibilityTree was, AccessibilityTree now) {
        Seq<(Key Element, AccessibilityChangeKind Details, Option<Announced> Said)> changes = now.Flattened.Map(node => {
            Option<AccessibilityNode> prior = was.FindByPath(node.FullPath);
            Option<string> before = prior.Bind(held => held.LiveText(was.Format));
            Option<string> after = node.LiveText(now.Format);
            return (node.FullPath,
                prior.Map(held => Changes(held, node, spoken: before != after, reformatted: was.Format != now.Format)).IfNone(AccessibilityChangeKind.None),
                after.Filter(_ => after != before).Map(words => new Announced(node.FullPath, words, node.Properties.Live.IfNone(LiveRegion.Polite)))
                    || prior.Bind(held => node.Properties.Refusal.Filter(reason => held.Properties.Refusal != Some(reason)))
                        .Map(reason => new Announced(node.FullPath, reason, LiveRegion.Assertive)));
        }).Strict();
        AccessibilityChangeKind pane = changes.Fold(
            AccessibilityNode.SameElements(was.Roots, now.Roots) ? AccessibilityChangeKind.None : AccessibilityChangeKind.Structure,
            static (held, change) => held | (change.Details & AccessibilityChangeKind.Geometry));
        return changes.Map(static change => (Element: Some(change.Element), Details: change.Details & ~AccessibilityChangeKind.Geometry)).Add((None, pane))
                .Filter(static change => change.Details is not AccessibilityChangeKind.None).Map<AccessibilityNotice>(static change => new Changed(change.Element, change.Details))
            + toSeq(changes.Choose(static change => change.Said).DistinctBy(static said => said.Text, StringComparer.Ordinal)).Map<AccessibilityNotice>(static said => said);
    }

    private static AccessibilityChangeKind Changes(AccessibilityNode prior, AccessibilityNode next, bool spoken, bool reformatted) {
        return Differing(static node => node.Role, AccessibilityChangeKind.Role)
            | Differing(static node => node.Properties.Label, AccessibilityChangeKind.Label)
            | Differing(static node => (node.Properties.Help, node.Properties.Shortcut), AccessibilityChangeKind.Help)
            | Differing(static node => (node.Properties.Refused.Map(static error => error.Message), node.Properties.Required, node.Phase.Has(StyleState.Refused)), AccessibilityChangeKind.Validation)
            | Differing(static node => (node.Properties.Value, node.Properties.Chart, node.Checked), AccessibilityChangeKind.Value,
                always: reformatted && next.Properties is { Value.IsNone: true, Range.IsSome: true })
            | Differing(static node => (node.HasText, node.Properties.Secret, node.Properties.ReadOnly, node.Properties.MultiLine, node.Properties.Placeholder,
                node.Properties.Value.Filter(_ => node.HasText)), AccessibilityChangeKind.Text)
            | Differing(static node => (node.Properties.Range, node.Properties.Orientation), AccessibilityChangeKind.Range)
            | Differing(static node => node.Properties.Expanded, AccessibilityChangeKind.Expanded)
            | Differing(static node => node.Enabled, AccessibilityChangeKind.Enabled)
            | Differing(static node => (node.Actions, node.NamedActions), AccessibilityChangeKind.Actions)
            | Differing(static node => (node.Properties.LabelledBy, node.Properties.DescribedBy, node.Properties.ErrorMessage,
                node.Properties.Controls, node.Properties.Owns), AccessibilityChangeKind.Relations)
            | Differing(static node => (node.Properties.Live, node.Properties.StatusText), AccessibilityChangeKind.Live, always: spoken)
            | Differing(static node => (node.Properties.PositionInSet, node.Properties.SetSize, node.Properties.Level, node.Properties.MultiSelectable, node.CanSelect),
                AccessibilityChangeKind.Collection)
            | Differing(static node => node.Properties.Grid, AccessibilityChangeKind.Grid)
            | Differing(static node => (node.Frame, node.VisibleFrame), AccessibilityChangeKind.Geometry)
            | Differing(static node => (node.NativeControl, node.Children.Map(static child => child.Identity)), AccessibilityChangeKind.Structure)
            | Differing(static node => (
                node.Selected && (node.Role.Selectable || node.Properties.PositionInSet.IsSome),
                node.Properties.SelectedCount,
                node.Items.Filter(static item => item.Selected).Map(static item => item.FullPath),
                node.Properties.ActiveDescendant,
                (node.Properties.Selection.IsSome ? node.Text().Selection : None)
                    .Map(static selection => (selection.Anchor, selection.Focus, selection.Affinity, selection.Marked, selection.Clauses))), AccessibilityChangeKind.Selection);

        AccessibilityChangeKind Differing<T>(Func<AccessibilityNode, T> read, AccessibilityChangeKind kind, bool always = false)
            => always || !EqDefault<T>.Equals(read(prior), read(next)) ? kind : AccessibilityChangeKind.None;
    }
}
