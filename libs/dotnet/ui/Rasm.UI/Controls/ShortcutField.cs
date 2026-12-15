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
        => new View.Stack(PhysicalAxis.Horizontal,
            Seq(Value.Value.Map(static chord => (View)new View.Text(chord.Spelled) { Role = TypeRole.Code, Style = new(StyleRole.Keycap) }).IfNone(Reading.Dash))
            + (Value.Settable && Value.Changed
                ? Seq<View>(new View.Layers {
                    Style = new(StyleRole.Revert),
                    Behavior = Behavior.None with { Part = new Part.Press(_ => Value.Reset) { Reset = Some(Value.Reset) } },
                    Spoken = Accessible.Derived with { Role = AccessRole.Button },
                })
                : [])) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Reading.Marks(Value).Union(Value.Settable ? [] : [StyleState.Disabled]) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with { Part = Value.Settable ? Some<Part>(new Part.Chord(Value)) : None },
            Spoken = Accessible.Derived with {
                Role = AccessRole.TextBox,
                Label = Value.Name,
                Help = Value.Help,
                Value = Value.Value.Map(static chord => (AccessValue)new AccessValue.Text(chord.Spelled)),
            },
        };
}
