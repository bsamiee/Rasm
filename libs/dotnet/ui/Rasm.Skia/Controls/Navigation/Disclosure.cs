using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Disclosure(string Title, Bound<bool> Open, Func<View> Content) : View.Component {
    public Disclosure(string title, Bound<bool> open, View content) : this(title, open, () => content) { }

    public Option<Icon> Icon { get; init; }
    public Option<string> Note { get; init; }
    public Seq<View> Actions { get; init; }
    public bool Borderless { get; init; }
    public Option<Key> ContentKey { get; init; }

    public override View Drawn(Context context) {
        bool open = Open.Value.IfNone(noneValue: false);
        Key toggleKey = new Key.Named(nameof(Toggle)).Under(Open.Key);
        Key bodyKey = ContentKey.IfNone(() => new Key.Named(nameof(Content)).Under(Open.Key));
        BoxSizing width = BoxSizing.Content with { Width = Sizing.Fill };
        HashSet<StyleState> marks = DisclosureState.Marks(open, Open.Settable);
        View trigger = new Flex(PhysicalAxis.Horizontal,
            Seq<View>(new Layers { Style = new(StyleRole.Chevron) { States = marks } })
            + Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + Seq<View>(new Text(Title) { Role = TypeRole.Heading, MaxLines = 1, BoxSizing = width })
            + Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()) {
            Key = toggleKey,
            Align = UnitPoint.Center,
            Style = new(StyleRole.Header) { States = marks.Union(Open.Marks).Union(Borderless ? [StyleState.Borderless] : []) },
            BoxSizing = width,
            Behavior = Behavior.None with {
                Part = Open.Settable ? Some<Part>(new Part.Press(_ => Open.Edited(new Edit<bool>(EditPhase.Commit, static current => !current) { Value = open }))) : None,
                Help = CommandAppearance.HelpTip(Open.Refused.Map(static error => error.Message)),
            },
            Spoken = Readout.Described(Open, Accessible.Derived with {
                Role = AccessRole.Disclosure,
                Label = Title,
                Help = Note,
                Expanded = open,
                Relations = new AccessRelations { Controls = bodyKey },
            }),
        };
        View header = Actions.IsEmpty ? trigger : new Flex(PhysicalAxis.Horizontal, trigger.Cons(Actions)) { Align = UnitPoint.Center, BoxSizing = width };
        return new Flex(PhysicalAxis.Vertical, open
            ? Seq(header, new Layers(Content()) {
                Key = bodyKey,
                BoxSizing = width,
                Spoken = Accessible.Derived with { Role = AccessRole.Group, LabelledBy = toggleKey },
            })
            : Seq(header)) {
            Key = Open.Key,
            Gap = Gap.Row,
            BoxSizing = width,
            Spoken = Spoken.Combine(Accessible.Derived with { Role = AccessRole.Group, Label = Title }),
        };
    }
}
