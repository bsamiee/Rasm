using System.Globalization;
using System.Text;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextField(Bound<string> Value) : View.Component {
    private static readonly StyleSheet s_masked = new(HashMap((StyleRole.Field, new ViewStyle { Face = new() { Replacement = '•' } })));

    public ControlForm Form { get; init; } = ControlForm.Entry;
    public Option<Icon> Icon { get; init; }
    public bool Clears { get; init; }
    public Option<Bound<TextSelection>> Selection { get; init; }
    public Option<Func<string, IO<Unit>>> Submitted { get; init; }
    public Option<Func<string, Option<string>, Fin<string>>> Confirm { get; init; }
    public bool PreserveOnBlur { get; init; }

    public override View Drawn(Context context) {
        QuantityFormat format = Value.Formatted(context.Format);
        TextRules stated = Value.Domain switch {
            Domain<string>.Text { Rules: var held } => held,
            Domain<string>.Any or Domain<string>.Measured or Domain<string>.Offered or Domain<string>.File => new TextRules(),
        };
        ControlForm form = Form != ControlForm.Entry ? Form : stated switch {
            { Secret: true } => ControlForm.Secret,
            { Language.IsSome: true } => ControlForm.Code,
            { Lines: > 1 } => ControlForm.Paragraph,
            _ => ControlForm.Entry,
        };
        bool secret = Masked(Value.Domain, Some(form));
        bool search = form == ControlForm.Search;
        bool multiLine = form == ControlForm.Paragraph || form == ControlForm.Code;
        TextRules rules = stated with { Secret = secret, Lines = multiLine ? int.Max(2, stated.Lines) : 1 };
        Part.Enter editor = new(Value, rules) {
            Selection = Selection,
            Submitted = Submitted,
            Confirm = Confirm,
            PreserveOnBlur = PreserveOnBlur || search,
        };

        IO<Unit> Apply(string committed) => Value.Write(EditPhase.Commit, committed) >> Submitted.Map(submit => submit(committed)).IfNone(unitIO);

        IO<Unit> Commit(string raw) => editor.Validate(raw).Match(Succ: Apply, Fail: error => Value.Edited(new Edit<string>(EditPhase.Preview, _ => error)));

        Seq<string> matchingSuggestions = !secret && Value.Settable
            ? rules.Suggestions.Filter(suggestion => Value.Value.ForAll(text => !string.Equals(suggestion, text, StringComparison.Ordinal)
                    && format.Culture.CompareInfo.IndexOf(suggestion, text, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0))
                .Distinct().Strict()
            : [];
        Option<Part> part = Value.Settable
            ? Some<Part>(editor)
            : secret ? None : Some<Part>(new Part.Select(Selection.IfNone(() => new Bound<TextSelection>(
                new Key.Named(nameof(Selection)).Under(Value.Key), Value.Name, None, static _ => unitIO))));
        Key suggestKey = new Key.Named(nameof(TextRules.Suggestions)).Under(Value.Key);
        View textNode = new Text(Value.Value.Map(static text => new Span(text)).ToSeq()) {
            Key = Value.Key,
            Role = form == ControlForm.Code ? TypeRole.Code : TypeRole.Body,
            MaxLines = rules.Lines,
            Placeholder = Value.Mixed ? rules.Placeholder | Some("—") : rules.Placeholder,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with { Part = part },
            Spoken = Reading.Described(Value, Accessible.Derived with {
                Role = AccessRole.TextBox,
                Help = Value.Help || rules.Placeholder,
                Value = secret ? None : Value.Value.Map(static held => (AccessValue)new AccessValue.Text(held)),
                Text = Value.Settable ? None : new AccessText {
                    ReadOnly = true,
                    MultiLine = multiLine,
                    Secret = secret,
                    Placeholder = rules.Placeholder,
                    MaxLength = rules.Length,
                },
            }),
        };
        View Suggested(string suggestion, int index) => Forms.Form.Pressable([new Text(suggestion) { Role = TypeRole.Body, MaxLines = 1 }],
            Some<Part>(new Part.Press(_ => Commit(suggestion))), Accessible.Derived with { Role = AccessRole.MenuItem, Label = suggestion }, role: StyleRole.ListRow) with {
            Key = new Key.Ordinal((uint)index).Under(suggestKey),
        };

        Option<View> suggestionPicker = !matchingSuggestions.IsEmpty
            ? Some<View>(new Opening(
                new Layers {
                    Key = suggestKey,
                    Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] },
                    Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = Value.Name },
                },
                new Lazy<View>(() => new Flex(PhysicalAxis.Vertical,
                    new Scroll(PhysicalAxis.Vertical, new Flex(PhysicalAxis.Vertical, matchingSuggestions.Map(Suggested))).Grown()) {
                    Style = new(StyleRole.Menu),
                    Spoken = Accessible.Derived with { Role = AccessRole.Menu, Label = Value.Name },
                })))
            : None;
        return new Flex(PhysicalAxis.Horizontal,
            (Icon.Map(static icon => (View)new Glyph(icon)) || (search ? Some<View>(new Layers { Style = new(StyleRole.Magnifier) }) : None)).ToSeq()
            + Seq(textNode)
            + suggestionPicker.ToSeq()
            + ((Clears || search) && Value.Value.Exists(static held => held.Length > 0) && Value.Settable
                ? Seq(Reading.Dismissed(Value, format, Commit("")))
                : [])) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) {
                States = Value.Marks.Union(Value.Settable ? [] : [StyleState.Disabled]),
                Rules = secret ? s_masked : StyleSheet.Empty,
            },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Help = CommandAppearance.HelpTip(Value.Refused.Map(static error => error.Message) || Value.Help),
                Lift = secret ? None : Some(Lift.Text(_ => Value.Value)),
                Drop = Value.Settable ? Some(Drop.Of<Transfer.Text>((dropped, _, _) => editor.Validate(dropped.Value).Map(Apply))) : None,
            },
        };
    }

    internal static View Inline(View caption, Bound<string> text)
        => caption with {
            Behavior = caption.Behavior with { Part = new Part.Enter(text, new TextRules()) },
            Spoken = Accessible.Derived with { Role = AccessRole.TextBox, Label = text.Name, Value = text.Value.Map<AccessValue>(static held => new AccessValue.Text(held)) },
        };

    internal static bool Masked<T>(Domain<T> domain, Option<ControlForm> form) where T : notnull
        => domain is Domain<T>.Text { Rules.Secret: true } || form.Exists(static held => held == ControlForm.Secret);

    internal static string DecimalDigits(string text)
        => Ascii.IsValid(text) ? text : string.Concat(text.EnumerateRunes().Select(static rune =>
            Rune.GetUnicodeCategory(rune) is UnicodeCategory.DecimalDigitNumber ? ((char)('0' + (int)Rune.GetNumericValue(rune))).ToString() : rune.ToString()));

    internal static TextField Projected<T>(Bound<T> bound, Func<T, string> displayed, Func<Option<T>, string, Fin<T>> parsed) where T : notnull {
        return new(bound.Focused(value => Some(displayed(value)), (value, text) => Edited(Some(value), text), restored: bound.Restored)) {
            Confirm = Some<Func<string, Option<string>, Fin<string>>>((text, _) => Edited(bound.Value || bound.Reference || bound.Default, text).Map(_ => text)),
        };

        Fin<T> Edited(Option<T> value, string text) {
            string input = text.Trim();
            return value.Filter(held => displayed(held) is var shown
                && (string.Equals(shown, text, StringComparison.Ordinal) || string.Equals(shown, input, StringComparison.Ordinal))).Match(
                Some: static held => held,
                None: () => parsed(value, input));
        }
    }
}
