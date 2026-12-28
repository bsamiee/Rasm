using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Heading(Option<string> Title) : View.Component {
    public Option<Icon> Icon { get; init; }
    public Option<string> Summary { get; init; }
    public PhysicalAxis Along { get; init; } = PhysicalAxis.Vertical;
    public Option<string> Help { get; init; }
    public TypeRole Role { get; init; } = TypeRole.Title;
    public Option<int> MaxLines { get; init; } = 1;
    public Search Highlight { get; init; } = Search.Everything;
    public Seq<View> Actions { get; init; }
    internal Func<View, View> Titled { get; init; } = identity;

    public override View Build(BuildContext context) {
        Seq<View> text = Title.Map<View>(title => new Text(Highlight.Marked(title, context.Format.Culture)) {
            Role = Role,
            MaxLines = MaxLines,
            Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(Help) },
            Spoken = Accessible.Derived with { Role = AccessRole.Heading, Label = title, Help = Help },
        }).ToSeq() + Summary.Map<View>(static summary => new Text(summary) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq();
        Seq<View> caption = text switch {
            [] or [_] => text,
            [var title, .. var rest] => [Along == PhysicalAxis.Vertical
                ? new Flex(PhysicalAxis.Vertical, text) { Gap = Gap.Inner }
                : new Flex(PhysicalAxis.Horizontal, title.Stretched(PhysicalAxis.Horizontal).Cons(rest)) { Align = UnitPoint.Center }],
        };
        Seq<View> face = (Icon.Map<View>(static icon => new Glyph(icon)).ToSeq(), caption) switch {
            ([var glyph], [var titled]) => [new Flex(PhysicalAxis.Horizontal, glyph, titled.Stretched(PhysicalAxis.Horizontal)) { Align = UnitPoint.Center }],
            var (glyph, titled) => glyph + titled,
        };
        return new Flex(PhysicalAxis.Horizontal, face.Map(held => Titled(held).Stretched(PhysicalAxis.Horizontal)) + Actions) {
            Align = UnitPoint.Center,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }
}
