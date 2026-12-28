using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Interactions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class DisclosureState {
    public static readonly DisclosureState Leaf = new(None);
    public static readonly DisclosureState Closed = new(expanded: false);
    public static readonly DisclosureState Open = new(expanded: true);

    internal Option<bool> Expanded { get; }

    public static View Spacer { get; } = new View.Layers { Style = new(StyleRole.Chevron) { Opacity = Fraction.MinValue } };

    public static DisclosureState Of(bool open) => open ? Open : Closed;

    internal static HashSet<StyleState> Marks(bool expanded, bool enabled)
        => HashSet<StyleState>().Union(expanded ? [StyleState.Chosen] : []).Union(enabled ? [] : [StyleState.Disabled]);

    public View Drawn(Option<IO<Unit>> toggle, Option<Key> owner = default, Option<string> label = default)
        => Expanded.Map(shown => (View)new View.Layers {
            Key = owner.Map(static key => new Key.Named(nameof(Disclosure)).Under(key)),
            Style = new(StyleRole.Chevron) { States = Marks(shown, toggle.IsSome) },
            Spoken = Accessible.Derived with { Role = AccessRole.Disclosure, Label = label, Expanded = shown },
            Behavior = Behavior.None with { Interaction = toggle.Map(static run => (Interaction)new Interaction.Press(_ => run)) },
        }).IfNone(Spacer);
}
