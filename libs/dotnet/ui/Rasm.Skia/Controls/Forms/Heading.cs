using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Typography;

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

internal sealed record Sentence<TState>(Group<TState> Group, Arrangement.Sentence Arrangement, Snapshot<TState> State, Seq<(int Index, View Face)> Words) : View.Component
    where TState : notnull {
    private const char Slot = '\uFFFC';

    public override View Build(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        HashMap<string, View> faces = toHashMap(Words.Map(static word => (Token(word.Index), word.Face.WithState(StyleState.Borderless) with { BoxSizing = BoxSizing.Content })));
        ElementStyle style = ElementStyle.Styled(StyleRole.Sentence, new ViewStyle { Type = Arrangement.Role, Lengths = [(LengthProperty.Gap, new StyleLength(0f))] });
        return new Flex(PhysicalAxis.Horizontal, Phrase(culture, faces).Map(text => Broken(text, culture)).IfNone([]).Map(slice => {
            Seq<View> pieces = toSeq(slice.Split(Slot)).Map((piece, index) => (int.IsOddInteger(index), piece) switch {
                (true, _) => faces.Find($"{Slot}{piece}{Slot}"),
                (false, { Length: > 0 }) => Some<View>(new Text(piece) { Role = Arrangement.Role || Some(TypeRole.Prose) }),
                (false, _) => None,
            }).Somes().Strict();
            return pieces is [var word] ? word : new Flex(PhysicalAxis.Horizontal, pieces) { Style = style, Baseline = Baseline.First };
        })) { Wraps = true, Baseline = Baseline.First, Style = style };
    }

    private static string Token(int index) => string.Create(CultureInfo.InvariantCulture, $"{Slot}{index}{Slot}");

    private Option<string> Phrase(CultureInfo culture, HashMap<string, View> faces) {
        string separator = Arrangement.Separator.IfNone(" ");
        Option<string> end = Arrangement.End.Filter(static text => text.Length > 0);
        Seq<string> clauses = Group.Template.Match(
            Some: template => {
                Seq<(string Name, string Token)> slots = Group.Rows.Map(static (row, index) => (
                    row.TemplateKey.Map(static key => key.Identifier).IfNone(() => index.ToString(CultureInfo.InvariantCulture)), Token(index))).Strict();
                string phrase = (Group.Messages | Readout.Words).Write(culture, template,
                    State.Targets.Head.Map(Group.Args).IfNone([]) + slots.Map(static slot => (slot.Name, Value: (MessageValue)slot.Token)));
                string body = end.Filter(suffix => phrase.EndsWith(suffix, StringComparison.Ordinal)).Map(suffix => phrase[..^suffix.Length]).IfNone(phrase);
                Seq<string> hidden = slots.Map(static slot => slot.Token).Filter(token => !faces.ContainsKey(token)).Strict();
                return (separator.Length > 0 ? toSeq(body.Split(separator, StringSplitOptions.None)) : Seq(body))
                    .Filter(clause => !hidden.Exists(token => clause.Contains(token, StringComparison.Ordinal)));
            },
            None: () => Words.Map(static word => Token(word.Index))).Strict();
        return clauses.IsEmpty ? None : Some(end.Fold(string.Join(separator, clauses), static (text, suffix) => text + suffix));
    }

    private static Seq<string> Broken(string text, CultureInfo culture) {
        Seq<int> boundaries = TextBoundaries.Lines(text, culture).Filter(at => at is 0 || at == text.Length
            || (text[at - 1] is not Slot && text[at] is not Slot && !char.IsPunctuation(text, at))
            || char.IsWhiteSpace(text, at - 1)).Strict();
        return boundaries.Zip(boundaries.Tail, (start, finish) => text[start..finish]);
    }
}
