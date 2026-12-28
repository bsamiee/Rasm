using System.Globalization;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ShortcutField(Bound<Shortcut> Value) : View.Component {
    public Option<string> Placeholder { get; init; }

    public override View Build(BuildContext context) {
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        Option<string> label = Value.Value.Map(chord => chord.Spell(context.Theme.Host.Modifiers, culture, Readout.Words));
        return new FieldFrame(Value, label.Map<View>(static text => new Text(text) { Role = TypeRole.Code, Style = StyleRole.Keycap })
            .IfNone(() => Value.Mixed ? Bound.Blank : new Text { Role = TypeRole.Body, MaxLines = 1, Placeholder = Placeholder })) {
            Behavior = Behavior.None with {
                Interaction = Value.Settable
                    ? Some<Interaction>(new Interaction.Chord(Value with {
                        Edited = edit => Value.Edited(edit with {
                            Change = held => edit.Change(held).Map(chord => (held, chord) switch {
                                (Shortcut.Held, Shortcut.Pressed { Key: var key, Modifiers: var modifiers }) => new Shortcut.Held(key) { Modifiers = modifiers },
                                (Shortcut.Held or Shortcut.Pressed, Shortcut.Held or Shortcut.Pressed) => chord,
                            }),
                        }),
                    }))
                    : None,
            },
            Spoken = Accessible.Derived with { Role = AccessRole.TextBox, Value = label.Map<AccessValue>(static text => new AccessValue.Text(text)) },
        }.Drawn(culture);
    }
}
