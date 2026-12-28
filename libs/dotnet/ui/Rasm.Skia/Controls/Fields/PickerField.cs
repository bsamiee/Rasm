using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PickerField<T>(Bound<Option<T>> Value, Func<SKRect, IO<Option<T>>> Pick) : View.Component where T : notnull {
    public Func<T, Item<T>> Face { get; init; } = static value => Item.Named(unit, value);
    public Option<string> Placeholder { get; init; }
    public bool Clears { get; init; } = true;
    public Seq<View> Actions { get; init; }
    public Option<Func<Option<T>, IO<Unit>>> Submitted { get; init; }
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    public override View Drawn(Context context) {
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        Option<T> held = Value.Mixed ? None : Value.Value.Flatten();
        Option<Item<T>> face = held.Map(item => Face(item).In(culture));
        Option<AccessValue> spoken = (face.Map(static item => item.Name) || Placeholder).Map<AccessValue>(static text => new AccessValue.Text(text));
        Option<IO<Unit>> clear = Clears && Value.Settable && held.IsSome ? Some(Apply(None)) : None;
        View trigger = new Flex(PhysicalAxis.Horizontal,
            face.Map(item => Choices<T>.Drawn(item, Pictures)).IfNone(() => Value.Mixed ? Bound.Blank : new Text { Role = TypeRole.Body, MaxLines = 1, Placeholder = Placeholder }).Stretched(PhysicalAxis.Horizontal),
            new Layers { Style = StyleRole.Overflow }) {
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
            Spoken = (Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Readout.Words.Write(culture, "Value.Browse", ("field", Value.Name)),
                Value = spoken,
            }).Describing(Value),
        };
        return new FieldFrame(Value, trigger) {
            Cleared = clear,
            Actions = Actions,
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Value = spoken },
        }.Drawn(culture);

        IO<Unit> Apply(Option<T> next) => Value.Write(EditPhase.Commit, next) >> Submitted.Map(submit => submit(next)).IfNone(unitIO);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PickerField {
    public static PickerField<T> Of<T>(Bound<T> value, Func<SKRect, IO<Option<T>>> pick) where T : notnull
        => new(value.Mapped(static current => Some(current), chosen => chosen.ToFin(Fault.Of(EditingReason.Missing, value.Key))), pick) { Clears = false };
}
