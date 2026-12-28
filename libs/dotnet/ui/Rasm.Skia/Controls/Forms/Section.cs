using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Heading(Option<string> Title) : View.Component {
    public Option<string> Summary { get; init; }
    public Option<string> Help { get; init; }
    public TypeRole Role { get; init; } = TypeRole.Title;
    public Option<int> MaxLines { get; init; } = 1;
    public Search Highlight { get; init; } = Search.Everything;
    public Seq<View> Actions { get; init; }
    internal Func<View, View> Titled { get; init; } = identity;

    public override View Drawn(Context context) {
        Seq<View> text = Title.Map<View>(title => new Text(Highlight.Marked(title, context.Format.Culture)) {
            Role = Role,
            MaxLines = MaxLines,
            Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(Help) },
            Spoken = Accessible.Derived with { Role = AccessRole.Heading, Label = title, Help = Help },
        }).ToSeq() + Summary.Map<View>(static summary => new Text(summary) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq();
        Seq<View> head = text switch {
            [] => [],
            [var only] => [Titled(only).Stretched(PhysicalAxis.Horizontal)],
            _ => [Titled(new Flex(PhysicalAxis.Vertical, text) { Gap = Gap.Inner }).Stretched(PhysicalAxis.Horizontal)],
        };
        return new Flex(PhysicalAxis.Horizontal, head + Actions) {
            Align = UnitPoint.Center,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }
}

public sealed record Section(Heading Header, Func<View> Body) : View.Component {
    public bool Divided { get; init; }
    public Option<Bound<bool>> Open { get; init; }
    public bool Changed { get; init; }
    public StyleLength Gap { get; init; } = Styling.Gap.Row;

    public override View Drawn(Context context) {
        bool open = Open.ForAll(static bound => bound.Value.IfNone(noneValue: false));
        Key key = (Key || Open.Map(static bound => bound.Key) || Header.Key || Header.Title.Map(static Key (name) => new Key.Named(name))).IfNone(Slots.Handle);
        Key bodyKey = new Key.Named(nameof(Body)).Under(key);
        Option<Func<Seq<View>, View>> trigger = Open.Map<Func<Seq<View>, View>>(bound => face => {
            Accessible spoken = Readout.Described(bound, Accessible.Derived with {
                Role = AccessRole.Disclosure,
                Label = Header.Title,
                Help = Header.Help,
                Expanded = open,
                Relations = open ? Some(new AccessRelations { Controls = bodyKey }) : None,
            });
            View chevron = new Layers { Style = new(StyleRole.Chevron) { States = DisclosureState.Marks(open, bound.Settable).Union(Changed ? [StyleState.Changed] : []) } };
            return new Flex(PhysicalAxis.Horizontal, face.Add(chevron)) {
                Align = UnitPoint.Center,
                Key = new Key.Named(nameof(Open)).Under(key),
                Behavior = Behavior.None with {
                    Part = bound.Settable ? Some<Part>(new Part.Press(_ => bound.Write(EditPhase.Commit, !open))) : None,
                    Help = CommandAppearance.HelpTip(spoken.Help),
                },
                Spoken = spoken,
            };
        });
        bool headed = Header.Title.IsSome || Header.Summary.IsSome;
        Heading heading = trigger.Fold(Header, (held, draw) => headed
            ? held with { Titled = face => draw([face.Stretched(PhysicalAxis.Horizontal)]) }
            : held with { Actions = held.Actions.Add(draw([])) });
        return new Flex(PhysicalAxis.Vertical, [
            .. Divided ? Seq(Divider(PhysicalAxis.Vertical)) : [],
            .. headed || !heading.Actions.IsEmpty ? Seq<View>(heading) : [],
            .. open ? Seq(Open.IsSome ? new Layers(Body()) { Key = bodyKey }.Stretched(PhysicalAxis.Horizontal) : Body()) : [],
        ]) {
            Key = Key.IsNone ? Some(key) : None,
            Gap = Gap,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = Header.Title, Help = Header.Help, Expanded = Open.Map(_ => open) },
        };
    }
}
