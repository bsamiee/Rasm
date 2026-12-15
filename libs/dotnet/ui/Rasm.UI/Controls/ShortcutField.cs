using Rasm.UI.Accessibility;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ShortcutField(Bound<Shortcut> Value) : View.Component {
    public override View Drawn(Context context)
        => new View.Stack(PhysicalAxis.Horizontal, Value.Value.Map(static chord => (View)new View.Text(chord.Spelled) { Role = TypeRole.Code, Style = new(StyleRole.Keycap) }).IfNone(Reading.Dash)) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Reading.Marks(Value).Union(Value.Settable ? [] : [StyleState.Disabled]) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Part = Value.Settable
                    ? Some<Part>(new Part.Chord(Value with {
                        Edited = edit => Value.Edited(edit with {
                            Change = held => edit.Change(held).Map(chord => (held, chord) switch {
                                (Shortcut.Held, Shortcut.Pressed { Key: var key, Modifiers: var modifiers }) => new Shortcut.Held(key) { Modifiers = modifiers },
                                (Shortcut.Held or Shortcut.Pressed, Shortcut.Held or Shortcut.Pressed) => chord,
                            }),
                        }),
                    }))
                    : None,
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.TextBox,
                Label = Value.Name,
                Help = Value.Help,
                Value = Value.Value.Map(static chord => (AccessValue)new AccessValue.Text(chord.Spelled)),
            },
        };
}
