using Eto.Forms;
using Rasm.RhinoCommon.UI.Inputs;
using Rasm.RhinoCommon.UI.Rows;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Numeric;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SliderRow(Option<double> Value, NumberRange Range, Func<Edit<double>, IO<Unit>> Edited) : IRow<SliderRow> {
    private const int Ticks = 1000;

    public RowShape Shape { get; init; } = RowShape.Inline;

    static IO<RowCells> IRow<SliderRow>.Realize(IO<SliderRow> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from following in IO.lift(static () => Ref(Option<Func<Option<double>, IO<Unit>>>.None))
           from field in NumberFields.Scalar(first.Range, edit =>
               from sent in latest.Bind(current => current.Edited(edit))
               from track in following.ValueIO
               from followed in track.Traverse(show => show(edit.Held)).As()
               select unit)
           from track in use(static () => new Slider { MinValue = 0, MaxValue = Ticks, SnapToTick = false })
           from moved in Values.Bound(track, Ticked(track, field.Control), static _ => true, Some(Released(track)), edit =>
               from shown in field.Show(edit.Held)
               from sent in latest.Bind(current => current.Edited(edit))
               select unit)
           from kept in atomicIO(() => following.Value = Some(moved))
           from line in RowTable.Lined([new TableCell(track, scaleWidth: true), new TableCell(field.Control)])
           select new RowCells(line,
               from current in latest
               from ranged in field.Control.Ranged(current.Range)
               from shown in field.Show(current.Value)
               from placed in moved(current.Value)
               select unit);

    private static BindableBinding<Slider, Option<double>> Ticked(Slider track, ScaledField field)
        => new(track,
            held => Some(Valued(field.Range, held.Value)),
            (held, value) => value.Iter(number => held.Value = Tick(field.Range, number)),
            static (held, handler) => held.ValueChanged += handler,
            static (held, handler) => held.ValueChanged -= handler);

    private static double Valued(NumberRange range, int tick)
        => range.Scale.Value(range, (double)tick / Ticks) switch { var raw => range.Step.IsSome ? range.Snapped(raw) : range.Clamped(raw) };

    private static int Tick(NumberRange range, double number)
        => (int)double.Round(range.Scale.Fraction(range, range.Clamped(number)) * Ticks, MidpointRounding.AwayFromZero);

    private static HostEvent<Unit> Released(Slider track)
        => Subscriptions.Merged(
            Subscriptions.Inline<MouseEventArgs>(h => track.MouseUp += h, h => track.MouseUp -= h).Signal,
            Subscriptions.Inline<KeyEventArgs>(h => track.KeyUp += h, h => track.KeyUp -= h).Signal);
}
