using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PickerField<T>(Bound<Option<T>> Value, Func<SKRect, IO<Option<T>>> Pick) : View.Component where T : notnull {
    public Func<T, string> Format { get; init; } = static value => Item.Named(unit, value).Name;
    public Option<Func<T, View>> Preview { get; init; }
    public Option<string> EmptyText { get; init; }
    public Option<Icon> Icon { get; init; }
    public bool Clearable { get; init; } = true;
    public Seq<View> Actions { get; init; }
    public Option<string> PickLabel { get; init; }
    public Option<Func<Option<T>, IO<Unit>>> Changed { get; init; }

    public override View Drawn(Context context) {
        Option<T> selected = Value.Value.Bind(identity);
        bool empty = selected.IsNone && !Value.Mixed;
        string formatted = selected.Map(Format).IfNone(() => EmptyText.IfNone(""));
        Key pickKey = new Key.Named("Pick").Under(Value.Key);
        Key clearKey = new Key.Named("Clear").Under(Value.Key);

        IO<Unit> Apply(Option<T> next)
            => Value.Write(EditPhase.Commit, next) >> Changed.Map(run => run(next)).IfNone(unitIO);

        View display = Value.Mixed
            ? Bound.Blank
            : selected.Match(
                Some: held => Preview.Map(draw => draw(held)).IfNone(() => new Text(Format(held)) {
                    Role = TypeRole.Body,
                    MaxLines = 1,
                    Truncation = Fraction.Half,
                }),
                None: () => new Text(EmptyText.IfNone("")) {
                    Role = TypeRole.Note,
                    MaxLines = 1,
                    Style = new(StyleRole.Placeholder),
                });

        View pickTrigger = new Flex(PhysicalAxis.Horizontal,
            Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + Seq(display with { BoxSizing = display.BoxSizing with { Width = Sizing.Fill } })
            + Seq<View>(new Layers { Style = new(StyleRole.Overflow) })) {
            Key = pickKey,
            Align = UnitPoint.Center,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Part = Value.Settable
                    ? Some<Part>(new Part.Press(frame => Pick(frame).Bind(picked => picked.Match(
                        Some: chosen => Apply(Some(chosen)),
                        None: static () => unitIO))) {
                        Reset = Value.Default.IsSome ? Some(Value.Reset) : None,
                        Delete = Clearable && selected.IsSome ? Some(Apply(None)) : None,
                    })
                    : None,
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = PickLabel.IfNone(Value.Name),
                Help = Value.Refused.Map(static error => error.Message) || Value.Help,
                Value = empty ? EmptyText.Map<AccessValue>(static text => new AccessValue.Text(text))
                    : selected.Map(held => (AccessValue)new AccessValue.Text(Format(held))),
                Validation = Value.Refused.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message }),
            },
        };

        View clearButton = Form.Dismiss(Apply(None)) with {
            Key = clearKey,
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, "Cancel"),
            },
        };

        return new Flex(PhysicalAxis.Horizontal,
            Seq(pickTrigger)
            + (Clearable && selected.IsSome && Value.Settable ? Seq(clearButton) : [])
            + Actions) {
            Key = Value.Key,
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Value.Marks.Union(Value.Settable ? [] : [StyleState.Disabled]) },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Help = Value.Refused.Map<View>(static error => new Text(error.Message)),
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Group,
                Label = Value.Name,
                Help = Value.Help,
                Value = formatted.Length > 0 ? Some<AccessValue>(new AccessValue.Text(formatted)) : None,
            },
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PickerField {
    public static PickerField<T> Of<T>(Bound<T> value, Func<SKRect, IO<Option<T>>> pick) where T : notnull {
        Bound<Option<T>> lifted = new(value.Key, value.Name, Some(value.Value), edit =>
            edit.From(Some(value.Value)).ToOption().Bind(identity)
                .Map(chosen => value.Write(edit.Phase, chosen)).IfNone(unitIO)) {
            Help = value.Help,
            Settable = value.Settable,
            Mixed = value.Mixed,
            Refused = value.Refused,
            DisplayFormat = value.DisplayFormat,
            Default = value.Default.Map(static held => Some(held)),
            Restored = value.Restored,
        };
        return new(lifted, pick) { Clearable = false };
    }
}
