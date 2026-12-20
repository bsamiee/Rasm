using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Fields;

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
                        Reset = Value.Restored || Value.Default.Map(_ => Value.Reset),
                        Delete = clear,
                    })
                    : None,
            },
            Spoken = Reading.Described(Value, Accessible.Derived with {
                Role = AccessRole.Button,
                Label = PickLabel,
                Value = spoken,
            }),
        };

        return Reading.Marked(new Flex(PhysicalAxis.Horizontal, [
            trigger,
            .. clear.Map(remove => Reading.Dismissed(Value, Value.Formatted(context.Format), remove)).ToSeq(),
            .. Actions,
        ]) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Value.Settable ? [] : [StyleState.Disabled] },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Value = spoken },
        }, Value);

        IO<Unit> Apply(Option<T> next) => Value.Write(EditPhase.Commit, next).Bind(_ => Changed.Map(run => run(next)).IfNone(unitIO));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PickerField {
    public static PickerField<T> Of<T>(Bound<T> value, Func<SKRect, IO<Option<T>>> pick) where T : notnull {
        static Option<Option<T>> Read(T current) => Some(Some(current));
        static Fin<T> Write(T current, Option<T> chosen) => chosen.IfNone(current);
        static Edit<T> Lift(Edit<Option<T>> edit) => edit.In<T>(Read, Write) with { Value = edit.Value.Flatten(), Replaces = edit.Replaces };

        return new(value.Focused(Read, Write, restored: value.Restored) with {
            Edited = edit => value.Edited(Lift(edit)),
            Staging = value.Staging.Map<Func<Edit<Option<T>>, StagedEdit>>(stage => edit => stage(Lift(edit))),
        }, pick) { Clearable = false };
    }
}
