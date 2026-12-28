using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FieldFrame(Bound Value, params Seq<View> Content) {
    internal Option<Key> Key { get; init; }
    internal bool Wraps { get; init; }
    internal Option<IO<Unit>> Cleared { get; init; }
    internal Seq<View> Actions { get; init; }
    internal Option<FieldList> Opens { get; init; }
    internal StyleRole Role { get; init; } = StyleRole.Field;
    internal HashSet<StyleState> States { get; init; }
    internal StyleSheet Rules { get; init; } = StyleSheet.Empty;
    internal Behavior Behavior { get; init; } = Behavior.None;
    internal Accessible Spoken { get; init; } = Accessible.Derived;

    internal View Drawn(CultureInfo culture) {
        Option<FieldList> opens = Opens.Filter(_ => Value.Settable);
        View face = new View.Flex(PhysicalAxis.Horizontal,
            Content
            + Cleared.Filter(_ => Value.Settable).Map<View>(clear => Buttons.Dismiss(new Key.Named(nameof(Cleared)).Under(Value.Key),
                Readout.Words.Write(culture, "Value.Clear", ("field", Value.Name)), clear)).ToSeq()
            + Actions
            + opens.Map<View>(static _ => new View.Layers { Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] } }).ToSeq()) {
            Wraps = Wraps,
            Gap = Wraps ? Gap.Row : Gap.Cell,
            Align = UnitPoint.Center,
            Style = new(Role) { States = States.Union(Value.States).Union(Value.Settable ? [] : [StyleState.Borderless]), Rules = Rules },
        };
        View field = opens.Map<View>(list => new View.Opening(face with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } }, list.All) { Matching = list.Matching }).IfNone(face);
        return (field with {
            Key = Key,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior with { Help = Behavior.Help || CommandAppearance.HelpTip(Value.Help) },
            Spoken = Spoken,
        }).Showing(Value);
    }
}

internal sealed record FieldList(Func<View> All) {
    internal Option<Func<string, Option<View>>> Matching { get; init; }
}
