using System.Globalization;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ShortcutField(Bound<Shortcut> Value) : View.Component {
    public override View Drawn(Context context) {
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        Option<string> label = Value.Value.Map(chord => chord.Spell(context.Theme.Host.Modifiers, culture, Reading.Words));
        return Reading.Marked(new Flex(PhysicalAxis.Horizontal,
            label.Map<View>(static text => new Text(text) { Role = TypeRole.Code, Style = new(StyleRole.Keycap) }).IfNone(Bound.Blank)) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Value.Settable ? [] : [StyleState.Disabled] },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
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
                Value = label.Map<AccessValue>(static text => new AccessValue.Text(text)),
            },
        }, Value);
    }
}
