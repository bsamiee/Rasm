using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.UI.Inputs;
using Rasm.RhinoCommon.UI.Rows;
using Rhino;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class Hosts {

    // --- [ROWS]

    public static ControlRows Rows<T>(WidgetBinding<T> binding, Func<WidgetState<T>, Widget> definition) where T : notnull
        => new(scope =>
            from state in binding.Read
            from tolerances in IO.lift(scope.Document.Match(Some: static doc => doc, None: static () => Conversions.Required(RhinoDoc.ActiveDoc)).Map(Space.Model.Read))
            from presence in binding.Presence
            from locks in binding.Locks
            select Declare(state, tolerances, definition, locks)
                .Map(property => property.Measure.Components.Map((component, at) => Field(binding, property, component, at, tolerances) with {
                    Enabled = Conversions.Present(!presence.Enabled || property.Locked, new RowRule(static _ => IO.pure(value: false))),
                }))
                .Bind(static rows => rows)
                .Strict()) {
            Signals = _ => IO.pure(binding.Changed.ToSeq()),
        };

    private static Row Field<T>(WidgetBinding<T> binding, DeclaredProperty<T> property, MeasureComponent component, int at, UnitsAndTolerances units) where T : notnull
        => component.Format.SwitchPartially(
            (Binding: binding, Property: property, Component: component, At: at, Units: units),
            @default: static (held, _) => Row.Of(held.Property.Captioned(held.At), Values.Number(
                Valued(held.Binding, held.Property, held.At, held.Component.Shown, held.Component.Held),
                held.Component.Displayed)),
            length: static (held, _) => Row.Of(held.Property.Captioned(held.At), Values.Distance(
                Valued(held.Binding, held.Property, held.At, value => Quantities.From(value, held.Units.LengthUnit), length => Quantities.As(length, held.Units.LengthUnit)),
                Quantities.From(held.Component.Range.Low, held.Units.LengthUnit),
                Quantities.From(held.Component.Range.High, held.Units.LengthUnit),
                Space.Model)),
            item: static (held, item) => Listed(held.Binding, held.Property, item, held.At));

    private static Row Listed<T>(WidgetBinding<T> binding, DeclaredProperty<T> property, ValueFormat.Item item, int at) where T : notnull
        => property.Measure is Measure<bool> && item.Labels.Count is 2
            ? Row.Of(property.Captioned(at), Values.Check(Valued(binding, property, at, static value => value is not 0d, static flag => flag ? 1d : 0d)))
            : Row.Of(property.Captioned(at), Values.Choice(
                Valued(binding, property, at, static value => (int)Math.Round(value, MidpointRounding.ToEven), static index => (double)index),
                item.Labels.Map(static (label, index) => new ChoiceItem<int>(index, label))));

    private static RowValue<TShown> Valued<T, TShown>(WidgetBinding<T> binding, DeclaredProperty<T> property, int at, Func<double, TShown> shown, Func<TShown, double> held)
        where T : notnull
        where TShown : notnull
        => RowValue.Of(Conversions.Present(property.Values[at]).Map(shown), edit => binding.Edited(edit.Mapped(value => property.With(at, held(value)))));

    // --- [PROMPTS]

    private const string Finished = "Press Enter when done";

    public static IO<T> Prompt<T>(RhinoDoc doc, T initial, Func<WidgetState<T>, Widget> definition) where T : notnull
        => Getters.Stages<T, T>(initial, (state, transitions) =>
            IO.lift(() => Space.Model.Read(doc)).Bind(tolerances => Getters.Choice(doc, new GetterRequest<GetOption, StageStep<T, T>>(Finished) {
                Accept = transitions.Accept with { Nothing = Some(new NothingEntry<StageStep<T, T>>(None, transitions.Done(state))) },
                Options = Declare(state, tolerances, definition).Bind(property => property.Measure.Components.Map((component, at) =>
                    OptionSpec.Of(property.Captioned(at), Typed(property.Measure, component), property.Values[at], value => property.With(at, value)(state).Match(Succ: transitions.Advance, Fail: transitions.Retry)))),
            })));

    private static OptionType<double> Typed(Measure measure, MeasureComponent component)
        => component.Format.SwitchPartially(
            (Measure: measure, Component: component),
            @default: static (held, _) => Ranged(held.Measure, held.Component),
            item: static (held, item) => Picked(held.Measure, item));

    private static OptionType<double> Picked(Measure measure, ValueFormat.Item item)
        => measure is Measure<bool> && item.Labels.Count is 2
            ? OptionType.Toggle(new LabelPair(item.Labels[0], item.Labels[1])).Map(static flag => flag ? 1d : 0d, static value => value is not 0d)
            : OptionType.List(toSeq(Enumerable.Range(0, item.Labels.Count)), index => item.Labels[index]).Map(static index => (double)index, static value => (int)Math.Round(value, MidpointRounding.ToEven));

    private static OptionType<double> Ranged(Measure measure, MeasureComponent component)
        => measure is Measure<int>
            ? OptionType.Integer(Whole(component.Range.Low), Whole(component.Range.High)).Map(static count => (double)count, static value => (int)Math.Round(value, MidpointRounding.ToEven))
            : OptionType.Number(
                Conversions.Present(component.Displayed.Low > double.MinValue, component.Displayed.Low),
                Conversions.Present(component.Displayed.High < double.MaxValue, component.Displayed.High)).Map(component.Held, component.Shown);

    private static Option<int> Whole(double bound) => Optional(bound).Filter(static held => held is >= int.MinValue and <= int.MaxValue).Map(static held => (int)held);
}
