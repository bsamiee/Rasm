using System.Globalization;
using Rasm.UI.Editing;
using Rasm.UI.Styling;

namespace Rasm.UI.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ElementChange {
    public static readonly ElementChange Value = new(static (prior, next) =>
        prior.Spoken.Value != next.Spoken.Value || prior.Spoken.Expanded != next.Spoken.Expanded || prior.Phase != next.Phase);
    public static readonly ElementChange Selection = new(static (prior, next) => Selected(prior) != Selected(next));

    [UseDelegateFromConstructor]
    internal partial bool Differs(AccessibilityNode prior, AccessibilityNode next);

    private static HashSet<Key> Selected(AccessibilityNode node) => toHashSet(node.Children.Filter(static child => child.Phase.Has(StyleState.Chosen)).Map(static child => child.Key));
}

public closed record AccessibilityNotice {
    public sealed record Announced(Key Element, string Text, bool Interrupts) : AccessibilityNotice;

    public sealed record Changed(Key Element, ElementChange Change) : AccessibilityNotice;

    public sealed record FocusChanged(Key Element) : AccessibilityNotice;

    public sealed record LayoutChanged(Key Element) : AccessibilityNotice;

    public sealed record Detent(Key Element) : AccessibilityNotice;

    internal static Seq<AccessibilityNotice> Between(Key pane, AccessibilityTree was, AccessibilityTree now, CultureInfo culture) {
        HashMap<Key, AccessibilityNode> prior = toHashMap(was.Flattened.Map(static node => (node.Key, node)));
        Seq<(Option<AccessibilityNode> From, AccessibilityNode To)> shown = now.Flattened.Map(node => (From: prior.Find(node.Key), To: node)).Strict();
        return ReferenceEquals(was, now) switch {
            true => [],
            false => (from pair in shown
                      from before in pair.From.ToSeq()
                      from change in toSeq(ElementChange.Items)
                      where change.Differs(before, pair.To)
                      select (AccessibilityNotice)new Changed(pair.To.Key, change))
                + ((prior.Count != shown.Count || shown.Exists(static pair => pair.From.ForAll(from => from.Frame != pair.To.Frame))) switch {
                    true => Seq<AccessibilityNotice>(new LayoutChanged(pane)),
                    false => [],
                })
                + shown.Choose(pair =>
                    from interrupts in pair.To.Spoken.Interrupts
                    where pair.From.ForAll(before => before.Spoken.Label != pair.To.Spoken.Label || before.Spoken.Value != pair.To.Spoken.Value)
                    from text in pair.To.Spoken.Spoken(culture)
                    select (AccessibilityNotice)new Announced(pair.To.Key, text, interrupts)),
        };
    }
}
