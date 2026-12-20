using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;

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
public sealed partial class ElementChange {
    public static readonly ElementChange Value = new();
    public static readonly ElementChange Selection = new();
}

[SmartEnum]
public sealed partial class DetentKind {
    public static readonly DetentKind Alignment = new();
    public static readonly DetentKind Limit = new();
}

public closed record AccessibilityNotice {
    public sealed record Announced(Key Element, string Text, AccessLive Live) : AccessibilityNotice;

    public sealed record Changed(Key Element, ElementChange Change) : AccessibilityNotice {
        public AccessChangeKind Details { get; init; }
    }

    public sealed record FocusChanged(Key Element) : AccessibilityNotice;

    public sealed record LayoutChanged(Key Element) : AccessibilityNotice {
        public AccessChangeKind Details { get; init; }
    }

    public sealed record Detent(Key Element, DetentKind Kind) : AccessibilityNotice;

    internal static Seq<AccessibilityNotice> Between(Key pane, AccessibilityTree was, AccessibilityTree now, QuantityFormat format) {
        const AccessChangeKind LayoutChanges = AccessChangeKind.Structure | AccessChangeKind.Role | AccessChangeKind.Geometry;
        bool same = ReferenceEquals(was, now);
        Seq<(AccessibilityNode Node, Option<AccessChangeKind> Diff)> shown = same ? [] : now.Flattened.Map(node =>
            (Node: node, Diff: was.FindByPath(node.FullPath).Map(before => Changes(before, node)))).Strict();
        Seq<(AccessibilityNode Node, AccessChangeKind Diff)> changed = shown.Choose(static row => row.Diff
            .Filter(static diff => diff is not AccessChangeKind.None).Map(diff => (row.Node, Diff: diff))).Strict();
        Seq<AccessibilityNotice> edits = changed.Bind(static row => {
            AccessChangeKind value = row.Diff & ~(LayoutChanges | AccessChangeKind.Selection);
            Seq<AccessibilityNotice> values = value is AccessChangeKind.None ? [] : [new Changed(row.Node.FullPath, ElementChange.Value) { Details = value }];
            return row.Diff.HasFlag(AccessChangeKind.Selection)
                ? values.Add(new Changed(row.Node.FullPath, ElementChange.Selection) { Details = AccessChangeKind.Selection })
                : values;
        });
        Seq<AccessibilityNotice> layouts = changed.Filter(static row => (row.Diff & LayoutChanges) is not AccessChangeKind.None).Strict() switch {
            _ when same => [],
            _ when was.Flattened.Count != shown.Count || shown.Exists(static row => row.Diff.IsNone)
                || was.Roots.Map(static node => node.FullPath) != now.Roots.Map(static node => node.FullPath)
                => [new LayoutChanged(pane) { Details = AccessChangeKind.Structure }],
            { Count: > 4 } rows => [new LayoutChanged(pane) { Details = rows.Fold(AccessChangeKind.Structure, static (mask, row) => mask | (row.Diff & LayoutChanges)) }],
            var rows => rows.Map<AccessibilityNotice>(static row => new LayoutChanged(row.Node.FullPath) { Details = row.Diff & LayoutChanges }),
        };
        Seq<AccessibilityNotice> announcements = shown
            .Filter(static row => row.Node.Spoken.Live.Announces && row.Diff.ForAll(static diff =>
                (diff & (AccessChangeKind.Label | AccessChangeKind.Value | AccessChangeKind.Live | AccessChangeKind.Validation)) is not AccessChangeKind.None))
            .Choose(row => row.Node.Spoken.Spoken(format).Map<AccessibilityNotice>(text => new Announced(row.Node.FullPath, text, row.Node.Spoken.Live)));
        return edits + layouts + announcements;
    }

    private static AccessChangeKind Changes(AccessibilityNode prior, AccessibilityNode next) {
        Accessible before = prior.Spoken;
        Accessible after = next.Spoken;
        bool value = before.Value != after.Value;
        return Seq<(bool Changed, AccessChangeKind Kind)>(
            (prior.Role != next.Role, AccessChangeKind.Role),
            (before.Label != after.Label, AccessChangeKind.Label),
            (before.Help != after.Help, AccessChangeKind.Help),
            (before.Validation != after.Validation || StateChanged(StyleState.Refused), AccessChangeKind.Validation),
            (value || StateChanged(StyleState.Chosen) || StateChanged(StyleState.Mixed), AccessChangeKind.Value),
            ((value && (before.Text.IsSome || after.Text.IsSome)) || before.Text.Map(Attributes) != after.Text.Map(Attributes), AccessChangeKind.Text),
            (before.Range != after.Range || before.Orientation != after.Orientation, AccessChangeKind.Range),
            (before.Expanded != after.Expanded, AccessChangeKind.Expanded),
            (StateChanged(StyleState.Disabled), AccessChangeKind.Enabled),
            (prior.Actions != next.Actions || before.Shortcut != after.Shortcut, AccessChangeKind.Actions),
            (before.Relations != after.Relations || before.LabelledBy != after.LabelledBy, AccessChangeKind.Relations),
            (before.Live != after.Live || before.StatusText != after.StatusText, AccessChangeKind.Live),
            (before.Collection != after.Collection, AccessChangeKind.Collection),
            (before.Grid != after.Grid, AccessChangeKind.Grid),
            (prior.Frame != next.Frame || prior.VisibleFrame != next.VisibleFrame, AccessChangeKind.Geometry),
            (prior.Children.Map(static child => child.FullPath) != next.Children.Map(static child => child.FullPath)
                || prior.IsNative != next.IsNative || prior.NativeControl != next.NativeControl, AccessChangeKind.Structure),
            (Selected(prior) != Selected(next) || before.Relations.Bind(static rel => rel.ActiveDescendant) != after.Relations.Bind(static rel => rel.ActiveDescendant)
                || Cursor(before) != Cursor(after), AccessChangeKind.Selection))
            .Fold(AccessChangeKind.None, static (mask, entry) => entry.Changed ? mask | entry.Kind : mask);

        bool StateChanged(StyleState state) => prior.Phase.Has(state) != next.Phase.Has(state);

        static HashSet<Key> Selected(AccessibilityNode node) => toHashSet(node.Children.Filter(static child => child.Selected).Map(static child => child.FullPath));

        static (bool Editable, bool ReadOnly, bool MultiLine, bool Secret, Option<string> Placeholder, Option<int> MaxLength, int LineCount, bool Invalid) Attributes(AccessText text)
            => (text.Editable, text.ReadOnly, text.MultiLine, text.Secret, text.Placeholder, text.MaxLength, text.LineCount, text.Invalid);

        static (Option<(int Start, int End)> Selection, Option<(int Start, int End)> Marked, CaretAffinity Affinity, Seq<ImeClause> Clauses) Cursor(Accessible spoken)
            => spoken.Text.Map(static text => (text.Selection, text.Marked, text.Affinity, text.Clauses)).IfNone((None, None, CaretAffinity.Leading, []));
    }
}
