using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Toggle(Bound<bool> Value) : View.Component {
    private static readonly View s_spacer = new Layers { Style = new(StyleRole.Handle) { Opacity = Fraction.MinValue } };

    public ControlKind Kind { get; init; } = ControlKind.ToggleSwitch;
    public Option<Icon> Icon { get; init; }
    public Seq<View> Content { get; init; }

    public override View Build(BuildContext context) {
        bool momentary = Kind == ControlKind.Momentary;
        HashSet<StyleState> states = Marked(Value.Value).Union(Value.States).Union(Value.Settable ? [] : [StyleState.Disabled]);
        (Seq<View> Face, StyleRole Role, AccessibilityRole Spoken) shown = (momentary ? ControlKind.Button : Kind).SwitchPartially(
            (Toggle: this, States: states),
            @default: static (held, _) => (held.Toggle.Content.Add(new Layers(
                new Flex(PhysicalAxis.Horizontal, s_spacer, s_spacer),
                new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Handle) { States = held.States } }) {
                    Align = new UnitPoint(held.Toggle.Value.Value.Map(static on => on ? Fraction.MaxValue : Fraction.MinValue).IfNone(Fraction.Half), Fraction.Half),
                    BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
                }) {
                Style = new(StyleRole.Switch) { States = held.States },
            }), StyleRole.Label, AccessibilityRole.Switch),
            check: static held => (Seq<View>(new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Checkmark) { States = held.States } }) {
                Align = UnitPoint.Center,
                Style = new(StyleRole.Toggle) { States = held.States },
            }) + held.Toggle.Content, StyleRole.Label, AccessibilityRole.CheckBox),
            button: static held => (held.Toggle.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq() + held.Toggle.Content, StyleRole.Button, AccessibilityRole.CheckBox));
        return new Flex(PhysicalAxis.Horizontal, shown.Face) {
            Align = UnitPoint.Center,
            Style = new(shown.Role) { States = states },
            Behavior = Behavior.None with { Interaction = Flipped(Value, Kind) },
            Accessibility = new() { Role = momentary ? AccessibilityRole.Button : shown.Spoken },
        }.Showing(Value);
    }

    internal static HashSet<StyleState> Marked(Option<bool> value)
        => value.Match<HashSet<StyleState>>(Some: static on => on ? [StyleState.Chosen] : [], None: static () => [StyleState.Mixed]);

    internal static Option<Interaction> Flipped(Bound<bool> value, ControlKind kind)
        => (value.Settable, kind == ControlKind.Momentary) switch {
            (false, _) => None,
            (true, true) => Some<Interaction>(new Interaction.Press(static _ => unitIO) {
                Held = Some<Func<bool, IO<Unit>>>(down => value.Write(EditPhase.Commit, down)),
                Reset = value.Reset,
            }),
            (true, false) => Some<Interaction>(new Interaction.Press(_ => value.Write(EditPhase.Commit, !value.Value.IfNone(noneValue: false))) { Reset = value.Reset }),
        };
}
