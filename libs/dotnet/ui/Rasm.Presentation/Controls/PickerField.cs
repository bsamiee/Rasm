using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Controls;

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
        Option<T> selected = Value.Value.Flatten();
        Option<string> formatted = Value.Mixed ? None : selected.Map(Format) || EmptyText;
        Option<AccessValue> spoken = formatted.Filter(static text => text.Length > 0).Map<AccessValue>(static text => new AccessValue.Text(text));
        Option<IO<Unit>> clear = Clearable && Value.Settable && selected.IsSome ? Some(Apply(None)) : None;
        View display = Value.Mixed ? Bound.Blank : selected.Bind(held => Preview.Map(draw => draw(held)))
            .IfNone(() => formatted.Map<View>(text => selected.IsSome
                ? new Text(text) { Role = TypeRole.Body, MaxLines = 1, Truncation = Fraction.Half }
                : new Text(text) { Role = TypeRole.Note, MaxLines = 1, Style = new(StyleRole.Placeholder) })
                .IfNone(static () => new Layers()));
        View trigger = new Flex(PhysicalAxis.Horizontal, [
            .. Icon.Map<View>(static icon => new Glyph(icon)).ToSeq(),
            display with { BoxSizing = display.BoxSizing with { Width = Sizing.Fill } },
            new Layers { Style = new(StyleRole.Overflow) },
        ]) {
            Key = new Key.Named(nameof(Pick)).Under(Value.Key),
            Align = UnitPoint.Center,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Part = Value.Settable
                    ? Some<Part>(new Part.Press(frame => Pick(frame).Bind(picked => picked.IsSome ? Apply(picked) : unitIO)) {
                        Reset = Value.Default.IsSome ? Some(Value.Reset) : None,
                        Delete = clear,
                    })
                    : None,
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = PickLabel.IfNone(Value.Name),
                Help = Value.Refused.Map(static error => error.Message) || Value.Help,
                Value = spoken,
                Validation = Value.Refused.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message }),
            },
        };

        return new Flex(PhysicalAxis.Horizontal, [
            trigger,
            .. clear.Map(remove => Form.Dismiss(remove) with {
                Key = new Key.Named("Clear").Under(Value.Key),
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Button,
                    Label = Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, "Cancel"),
                },
            }).ToSeq(),
            .. Actions,
        ]) {
            Key = Value.Key,
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Value.Marks.Union(Value.Settable ? [] : [StyleState.Disabled]) },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Help = Value.Refused.Map<View>(static error => new Text(error.Message)),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = Value.Name, Help = Value.Help, Value = spoken },
        };

        IO<Unit> Apply(Option<T> next) => Value.Write(EditPhase.Commit, next).Bind(_ => Changed.Map(run => run(next)).IfNone(unitIO));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PickerField {
    public static PickerField<T> Of<T>(Bound<T> value, Func<SKRect, IO<Option<T>>> pick) where T : notnull
        => new(new Bound<Option<T>>(value.Key, value.Name, Some(value.Value), edit => edit.From(Some(value.Value)).ToOption().Flatten()
            .Map(next => value.Write(edit.Phase, next)).IfNone(unitIO)) {
            Help = value.Help,
            Settable = value.Settable,
            Mixed = value.Mixed,
            Refused = value.Refused,
            Default = value.Default.Map(static held => Some(held)),
            DisplayFormat = value.DisplayFormat,
            Restored = value.Restored,
        }, pick) { Clearable = false };
}
