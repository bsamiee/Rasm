using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Toggle(Bound<bool> Value) : View.Component {
    private static readonly View s_spacer = new Layers { Style = new(StyleRole.Handle) { Opacity = Fraction.MinValue } };

    public ControlForm Form { get; init; } = ControlForm.Lever;
    public Option<Icon> Icon { get; init; }
    public Seq<View> Content { get; init; }

    public override View Drawn(Context context) {
        bool momentary = Form == ControlForm.Momentary;
        Check check = Check.Of(Value.Value);
        HashSet<StyleState> states = toHashSet(check.State.ToSeq()).Union(Value.Marks).Union(Value.Settable ? [] : [StyleState.Disabled]);
        (Seq<View> Face, StyleRole Role, AccessRole Spoken) shown = (momentary ? ControlForm.Button : Form).SwitchPartially(
            (Toggle: this, Check: check, States: states),
            @default: static (held, _) => (held.Toggle.Content.Add(new Layers(
                new Flex(PhysicalAxis.Horizontal, s_spacer, s_spacer),
                new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Handle) { States = held.States } }) {
                    Align = new UnitPoint(held.Check.Map(off: Fraction.MinValue, on: Fraction.MaxValue, mixed: Fraction.Half), Fraction.Half),
                    BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
                }) {
                Style = new(StyleRole.Switch) { States = held.States },
            }), StyleRole.Label, AccessRole.Switch),
            check: static held => (Seq<View>(new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Checkmark) { States = held.States } }) {
                Align = UnitPoint.Center,
                Style = new(StyleRole.Toggle) { States = held.States },
            }) + held.Toggle.Content, StyleRole.Label, AccessRole.CheckBox),
            button: static held => (held.Toggle.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq() + held.Toggle.Content, StyleRole.Button, AccessRole.CheckBox));
        return new Flex(PhysicalAxis.Horizontal, shown.Face) {
            Align = UnitPoint.Center,
            Style = new(shown.Role) { States = states },
            Behavior = Behavior.None with {
                Part = Flipped(Value, Form),
                Help = CommandAppearance.HelpTip(Value.Refused.Map(static error => error.Message)),
            },
            Spoken = Reading.Described(Value, Accessible.Derived with { Role = momentary ? AccessRole.Button : shown.Spoken }),
        };
    }

    internal static Option<Part> Flipped(Bound<bool> value, ControlForm form)
        => (value.Settable, form == ControlForm.Momentary) switch {
            (false, _) => None,
            (true, true) => Some<Part>(new Part.Press(static _ => unitIO) {
                Held = Some<Func<bool, IO<Unit>>>(down => value.Write(EditPhase.Commit, down)),
                Reset = value.Reset,
            }),
            (true, false) => Some<Part>(new Part.Press(_ => value.Write(EditPhase.Commit, !value.Value.IfNone(noneValue: false))) { Reset = value.Reset }),
        };
}
