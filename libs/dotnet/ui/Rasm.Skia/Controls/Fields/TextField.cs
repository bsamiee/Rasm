using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Typography;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextField(Bound<string> Value) : View.Component {
    private static readonly StyleSheet s_masked = new(HashMap((StyleRole.Field, new ViewStyle { Face = new() { Replacement = '•' } })));

    public ControlKind Kind { get; init; } = ControlKind.Text;
    public Option<Icon> Icon { get; init; }
    public Option<string> Placeholder { get; init; }
    public bool Clears { get; init; }
    public bool Collapses { get; init; }
    public Option<IO<Unit>> Closed { get; init; }
    public Seq<View> Actions { get; init; }
    public Option<Bound<TextSelection>> Selection { get; init; }
    public Option<Func<string, IO<Unit>>> Submitted { get; init; }
    public Option<Func<string, Option<string>, Fin<string>>> Confirm { get; init; }
    public bool PreserveOnBlur { get; init; }
    internal Option<FieldList> Opens { get; init; }

    public static TextField Projected<T>(Bound<T> bound, Func<T, string> displayed, Func<Option<T>, string, Fin<T>> parsed, bool previews = true) where T : notnull {
        Option<T> basis = bound.Value || bound.Reference || bound.Default;
        Bound<string> entry = bound.Focused(value => Some(displayed(value)), (value, text) => Read(Some(value), text), restored: bound.Restored);
        return new(entry with {
            Edited = edit => edit.Phase == EditPhase.Preview && edit.Value.Exists(text => !previews || Read(basis, text).IsFail) ? unitIO : entry.Edited(edit),
        }) {
            Confirm = Some<Func<string, Option<string>, Fin<string>>>((text, _) => Read(basis, text).Map(_ => text)),
        };

        Fin<T> Read(Option<T> value, string text) {
            string typed = text.Trim();
            return value.Filter(held => displayed(held) is var shown && (string.Equals(shown, text, StringComparison.Ordinal) || string.Equals(shown, typed, StringComparison.Ordinal)))
                .Match(Some: static held => held, None: () => parsed(value, typed));
        }
    }

    public override View Build(BuildContext context)
        => Collapses
            ? new Adaptive(held => {
                bool open = Value.Value.Exists(static text => text.Length > 0) || held.Phase.Has(StyleState.FocusWithin);
                return Framed(held).Resized(PhysicalAxis.Horizontal, open
                    ? StyleLength.Validated(held.Width).ToOption().Filter(static width => width.Points > 0f).Map<Sizing>(static width => new Sizing.Fixed(width)).IfNone(Sizing.Fill)
                    : new Sizing.Fixed(new StyleLength { Controls = 1f }));
            }) { Style = StyleRole.Flex }
            : Framed(context);

    private View Framed(BuildContext context) {
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        TextRules stated = Value.Domain is Domain<string>.Text { Rules: var held } ? held : new TextRules();
        ControlKind kind = Kind != ControlKind.Text ? Kind : stated switch {
            { Secret: true } => ControlKind.Secret,
            { Language.IsSome: true } => ControlKind.Code,
            { Lines: > 1 } => ControlKind.Paragraph,
            _ => ControlKind.Text,
        };
        bool secret = Masked(Value.Domain, Some(kind));
        bool search = kind == ControlKind.Search;
        bool multiLine = kind == ControlKind.Paragraph || kind == ControlKind.Code;
        TextRules rules = stated with { Secret = secret, Lines = multiLine ? int.Max(2, stated.Lines) : 1, Placeholder = Placeholder || stated.Placeholder };
        Interaction.Enter editor = new(Value, rules) { Selection = Selection, Submitted = Submitted, Confirm = Confirm, PreserveOnBlur = PreserveOnBlur || search, Closed = Closed };
        Option<Interaction> part = Value.Settable || !secret ? Some<Interaction>(editor) : None;
        View text = new Text(Value.Value.Map(static shown => new Span(shown)).ToSeq()) {
            Key = Value.Key,
            Role = kind == ControlKind.Code ? TypeRole.Code : TypeRole.Body,
            MaxLines = rules.Lines,
            Placeholder = Value.Mixed ? rules.Placeholder | Some("—") : rules.Placeholder,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with { Interaction = part },
            Spoken = (Accessible.Derived with {
                Role = AccessRole.TextBox,
                Help = Value.Help || rules.Placeholder,
                Value = secret ? None : Value.Value.Map<AccessValue>(static shown => new AccessValue.Text(shown)),
                Text = part.IsSome ? None : new AccessText { ReadOnly = true, Secret = true, Placeholder = rules.Placeholder },
            }).Describing(Value),
        };
        bool filled = Value.Value.Exists(static shown => shown.Length > 0);
        return new FieldFrame(Value, (Icon.Map<View>(static icon => new Glyph(icon)) || (search ? Some<View>(new Layers { Style = StyleRole.Magnifier }) : None)).ToSeq().Add(text)) {
            Key = new Key.Named(nameof(FieldFrame)).Under(Value.Key),
            Cleared = (Clears || search) && filled ? Some(Commit("") >> Closed.Filter(_ => Collapses).IfNone(unitIO)) : None,
            Actions = Closed.Filter(_ => !filled && !Collapses).Map<View>(close => Buttons.Dismiss(new Key.Named(nameof(Closed)).Under(Value.Key),
                Readout.Words.Write(culture, "Item.Close", ("item", Value.Name)), close)).ToSeq() + Actions,
            Opens = Opens || (secret || multiLine || rules.Suggestions.IsEmpty ? None
                : Some(Choices<string>.Of(Value, rules.Suggestions, Item.Of, culture).Listing(Value.Value, Commit))),
            Role = search ? StyleRole.SearchField : StyleRole.Field,
            States = secret && !Value.Settable ? [StyleState.Disabled] : [],
            Rules = secret ? s_masked : StyleSheet.Empty,
            Behavior = Behavior.None with {
                Lift = secret ? None : Some(Lift.Text(_ => Value.Value)),
                Drop = Value.Settable ? Some(Drop.Of<DataTransfer.Text>((dropped, _, _) => editor.Validate(dropped.Value).Map(Apply))) : None,
            },
        }.Drawn(culture);

        IO<Unit> Commit(string raw) => editor.Validate(raw).Match(Succ: Apply, Fail: error => Value.Edited(new Edit<string>(EditPhase.Preview, _ => error)));

        IO<Unit> Apply(string committed) => Value.Write(EditPhase.Commit, committed) >> Submitted.Map(submit => submit(committed)).IfNone(unitIO);
    }

    internal static View Inline(View caption, Bound<string> text)
        => caption with {
            Behavior = caption.Behavior with { Interaction = new Interaction.Enter(text, new TextRules()) },
            Spoken = Accessible.Derived with { Role = AccessRole.TextBox, Label = text.Name, Value = text.Value.Map<AccessValue>(static held => new AccessValue.Text(held)) },
        };

    internal static bool Masked<T>(Domain<T> domain, Option<ControlKind> kind) where T : notnull
        => domain is Domain<T>.Text { Rules.Secret: true } || kind == Some(ControlKind.Secret);
}
