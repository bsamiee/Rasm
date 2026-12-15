using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Toggle(Bound<bool> Value) : View.Component {
    public ControlForm Form { get; init; } = ControlForm.Switch;
    public Option<Icon> Icon { get; init; }
    public Seq<View> Content { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Check check = Check.Of(Value.Value);
        HashSet<StyleState> states = toHashSet(check.State.ToSeq()).Union(Reading.Marks(Value)).Union(Value.Settable ? [] : [StyleState.Disabled]);
        (Seq<View> Face, StyleRole Role, AccessRole Spoken) shown = Form switch {
            var form when form == ControlForm.Check
                => (Seq<View>(new View.Layers { Style = new(StyleRole.Checkmark) { States = states } }) + Content, StyleRole.Toggle, AccessRole.CheckBox),
            var form when form == ControlForm.Button
                => (Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq() + Content, StyleRole.Button, AccessRole.CheckBox),
            _ => (Content.Add(new View.Stack(PhysicalAxis.Horizontal, new View.Layers { Style = new(StyleRole.Handle) { States = states } }) {
                Align = new UnitPoint(check.Map(off: Fraction.MinValue, on: Fraction.MaxValue, mixed: Fraction.Half), Fraction.Half),
                Style = new(StyleRole.Switch) { States = states },
            }), StyleRole.Toggle, AccessRole.Switch),
        };
        return new View.Stack(PhysicalAxis.Horizontal, shown.Face) {
            Align = UnitPoint.Center,
            Style = new(shown.Role) { States = states },
            Behavior = Behavior.None with {
                Part = Value.Settable
                    ? Some<Part>(new Part.Press(_ => Value.Write(EditPhase.Commit, Value.Value.Map(static on => !on).IfNone(true))) { Reset = Some(Value.Reset) })
                    : None,
            },
            Spoken = Accessible.Derived with { Role = shown.Spoken, Label = Value.Name, Help = Value.Help },
        };
    }
}
