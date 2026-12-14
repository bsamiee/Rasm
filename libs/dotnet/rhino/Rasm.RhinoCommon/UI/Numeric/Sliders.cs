using System.ComponentModel;
using Eto.Forms;
using Rasm.RhinoCommon.UI.Inputs;
using Rasm.RhinoCommon.UI.Rows;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Numeric;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SliderRow(RowValue<double> Value, NumberRange Range) : IRow<SliderRow> {
    private const int Ticks = 1000;

    public RowShape Shape { get; init; } = RowShape.Inline;

    static IO<RowCells> IRow<SliderRow>.Realize(IO<SliderRow> latest, LocalizeStringPair label, RowScope scope)
        => from environment in IO.env
           from editor in RowEditor<double>.Open(latest.Map(static row => row.Value))
           from frame in Containers.Frame(static () => new Panel())
           from held in IO.lift(static () => Ref(Option<Owned<(NumberRange Range, Func<Option<double>, IO<Unit>> Show)>>.None))
           let shown =
               from row in latest
               from value in editor.Shown
               from prior in held.ValueIO
               from track in prior.Filter(owned => owned.Value.Range == row.Range).Match(
                   Some: static owned => IO.pure(owned.Value),
                   None: () => Products.Replace(held,
                       from made in Hosted(row.Range) ? Host(row.Range, editor, frame) : Scaled(row.Range, editor)
                       from placed in Products.Changed(() => frame.Content, content => frame.Content = content, made.Control)
                       select (row.Range, made.Show)).Scoped(environment))
               from placed in track.Show(value)
               select unit
           from following in editor.Following(shown)
           select new RowCells(frame, shown >> following);

    private static bool Hosted(NumberRange range) => range.Scale == NumberScale.Linear && range.Suffix.IsNone && range.Bounded && range.High > range.Low;

    // --- [HOST]

    private static IO<(Control Control, Func<Option<double>, IO<Unit>> Show)> Host(NumberRange range, RowEditor<double> editor, Control parent)
        => from track in use(() => new Rhino.UI.Controls.Slider(parent, usePercentageSign: false) { AlternateText = LocalText.Varies })
           from ranged in IO.lift(() => {
               track.SetMinMax(range.Low, range.High);
               track.Decimals = range.Precision;
           })
           from show in Values.Bound(
               track,
               new BindableBinding<Rhino.UI.Controls.Slider, double?>(track, Binding.Property(static (Rhino.UI.Controls.Slider held) => held.Value1))
                   .Convert(held => Optional(held).Map(range.Placed), value => value.Map(range.Clamped).ToNullable()),
               static _ => true,
               Some(Subscriptions.On<PropertyChangedEventHandler, PropertyChangedEventArgs>(
                       h => track.PropertyChanged += h, h => track.PropertyChanged -= h, static raise => (sender, args) => raise(sender, args))
                   .Choose(static args => Conversions.Present(args.PropertyName is "OnEndChanged", unit))),
               edit => editor.Edited(edit).Bind(_ => edit.Applied.Traverse(value => IO.lift(() => { track.Value1 = value; })).As()).Map(unit))
           select ((Control)track, show);

    // --- [SCALED]

    private static IO<(Control Control, Func<Option<double>, IO<Unit>> Show)> Scaled(NumberRange range, RowEditor<double> editor)
        => from following in IO.lift(static () => Ref(Option<Func<Option<double>, IO<Unit>>>.None))
           from field in NumberFields.Scalar(range, edit =>
               from sent in editor.Edited(edit)
               from track in following.ValueIO
               from followed in track.Traverse(show => show(edit.Held)).As()
               select unit)
           from track in use(static () => new Slider { MinValue = 0, MaxValue = Ticks, SnapToTick = false })
           from moved in Values.Bound(track, Ticked(track, range), static _ => true, Some(Released(track)), edit =>
               from shown in field.Show(edit.Held)
               from sent in editor.Edited(edit)
               select unit)
           from kept in atomicIO(() => following.Value = Some(moved))
           from line in Containers.Grid(new TableRow(new TableCell(track, scaleWidth: true), field.Control))
           select (line, fun((Option<double> value) => field.Show(value) >> moved(value)));

    private static BindableBinding<Slider, Option<double>> Ticked(Slider track, NumberRange range)
        => new(track,
            held => Some(range.Placed(range.Scale.Value(range, (double)held.Value / Ticks))),
            (held, value) => value.Iter(number => held.Value = (int)double.Round(range.Scale.Fraction(range, range.Clamped(number)) * Ticks, MidpointRounding.AwayFromZero)),
            static (held, handler) => held.ValueChanged += handler,
            static (held, handler) => held.ValueChanged -= handler);

    private static HostEvent<Unit> Released(Slider track)
        => Subscriptions.Merged(
            Subscriptions.On<MouseEventArgs>(h => track.MouseUp += h, h => track.MouseUp -= h).Signal,
            Subscriptions.On<KeyEventArgs>(h => track.KeyUp += h, h => track.KeyUp -= h).Signal);
}
