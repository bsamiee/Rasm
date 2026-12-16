using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.UI.Editing.Properties;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Accepts<T> {
    public Option<NothingEntry<T>> Nothing { get; init; }
    public Option<IO<T>> Undo { get; init; }
    public Seq<AcceptedValue<T>> Values { get; init; }
    public Option<TimeoutEntry<T>> Timeout { get; init; }
    public Option<ChangedEntry<T>> Changed { get; init; }
    public Option<Func<object, IO<T>>> Message { get; init; }
    public Option<Func<Error, IO<T>>> Refused { get; init; }

    internal Accepts<TOut> Bind<TOut>(Func<T, IO<TOut>> next)
        => new() {
            Nothing = Nothing.Map(entry => new NothingEntry<TOut>(entry.Shown, entry.Then.Bind(next))),
            Undo = Undo.Map(then => then.Bind(next)),
            Values = Values.Map(value => value.Bind(next)),
            Timeout = Timeout.Map(entry => new TimeoutEntry<TOut>(entry.Wait, entry.Then.Bind(next))),
            Changed = Changed.Map(entry => new ChangedEntry<TOut>(entry.Signal, entry.Then.Bind(next))),
            Message = Message.Map<Func<object, IO<TOut>>>(then => message => then(message).Bind(next)),
            Refused = Refused.Map<Func<Error, IO<TOut>>>(then => error => then(error).Bind(next)),
        };
}

public sealed record AcceptedValue<T> {
    internal AcceptedValue(GetResult result, Func<GetBaseClass, RhinoDoc, IO<Unit>> enable, Func<GetBaseClass, RhinoDoc, IO<T>> read)
        => (Result, Enable, Read) = (result, enable, read);

    internal GetResult Result { get; }
    internal Func<GetBaseClass, RhinoDoc, IO<Unit>> Enable { get; }
    internal Func<GetBaseClass, RhinoDoc, IO<T>> Read { get; }

    internal AcceptedValue<TOut> Bind<TOut>(Func<T, IO<TOut>> next) => new(Result, Enable, (getter, doc) => Read(getter, doc).Bind(next));
}

public sealed record NothingEntry<T>(Option<string> Shown, IO<T> Then);

public sealed record TimeoutEntry<T>(NodaTime.Duration Wait, IO<T> Then);

public sealed record ChangedEntry<T>(HostEvent<Unit> Signal, IO<T> Then);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AcceptedValue {
    public static AcceptedValue<T> Of<T, TValue>(Domain<TValue> domain, Func<TValue, IO<T>> then, Option<TValue> @default = default) where TValue : notnull
        => (domain, then, @default) switch {
            (Domain<TValue>.Measured { Scale: var scale }, _, _) => new(
                GetResult.Number,
                (getter, doc) => IO.lift(() => getter.AcceptNumber(enable: true, acceptZero: scale.Low <= 0d && scale.High >= 0d))
                    .Bind(_ => @default.Bind(static held => Domain.Number(held))
                        .Traverse(based => IO.lift(() => getter.SetDefaultNumber(scale.Dimension.Shown(based, Viewports.Units(doc, None)))))
                        .As())
                    .Map(static _ => unit),
                (getter, doc) =>
                    from length in IO.lift(() => Viewports.Units(doc, Optional(getter.View()).Map(static view => view.ActiveViewport)))
                    from number in IO.lift(getter.Number)
                    from value in IO.lift(Domain.Numbered(@default, scale.Dimension.Based(number, length)).ToFin(Fault.Of(RhinoReason.Mismatched, number)).Bind(static made => made).Bind(value => domain.Admitted(value, RhinoQuantities.Of(doc))))
                    from answer in then(value)
                    select answer),
            (_, Func<string, IO<T>> text, Option<string> held) => new(
                GetResult.String,
                (getter, _) => IO.lift(() => getter.AcceptString(enable: true)).Bind(_ => held.Traverse(value => IO.lift(() => getter.SetDefaultString(value))).As()).Map(static _ => unit),
                (getter, _) => IO.lift(getter.StringResult).Bind(text)),
            (_, Func<System.Drawing.Color, IO<T>> color, Option<System.Drawing.Color> held) => new(
                GetResult.Color,
                (getter, _) => IO.lift(() => getter.AcceptColor(enable: true)).Bind(_ => held.Traverse(value => IO.lift(() => getter.SetDefaultColor(value))).As()).Map(static _ => unit),
                (getter, _) => IO.lift(getter.Color).Bind(color)),
            (_, Func<PointPick, IO<T>> pick, Option<PointPick> held) => new(
                GetResult.Point,
                (getter, _) => IO.lift(() => getter.AcceptPoint(enable: true)).Bind(_ => held.Traverse(value => IO.lift(() => getter.SetDefaultPoint(value.Point))).As()).Map(static _ => unit),
                (getter, doc) => PointPick.Of(getter, doc).Bind(pick)),
            (_, Func<Point3d, IO<T>> point, Option<Point3d> held) => new(
                GetResult.Point,
                (getter, _) => IO.lift(() => getter.AcceptPoint(enable: true)).Bind(_ => held.Traverse(value => IO.lift(() => getter.SetDefaultPoint(value))).As()).Map(static _ => unit),
                (getter, _) => IO.lift(getter.Point).Bind(point)),
            (Domain<TValue>.Any or Domain<TValue>.Offered or Domain<TValue>.Text or Domain<TValue>.File, _, _) => new(
                GetResult.NoResult,
                static (_, _) => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, typeof(TValue))),
                static (_, _) => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, typeof(TValue)))),
        };
}

internal static class Dimensions {
    extension(Rasm.UI.Editing.Quantities.Dimension dimension) {
        public double Shown(double based, LengthUnit length)
            => dimension switch {
                Rasm.UI.Editing.Quantities.Dimension.Spatial { Power: var power } => based * double.Pow(PerMeter(length), power),
                Rasm.UI.Editing.Quantities.Dimension.Angle { Unit: var unit } => Info(unit).ConversionFromBase.Evaluate(based).ToDouble(),
                Rasm.UI.Editing.Quantities.Dimension.Physical { Of: var unit } => Info(unit).ConversionFromBase.Evaluate(based).ToDouble(),
                Rasm.UI.Editing.Quantities.Dimension.Number or Rasm.UI.Editing.Quantities.Dimension.Time => based,
            };

        public double Based(double shown, LengthUnit length)
            => dimension switch {
                Rasm.UI.Editing.Quantities.Dimension.Spatial { Power: var power } => shown / double.Pow(PerMeter(length), power),
                Rasm.UI.Editing.Quantities.Dimension.Angle { Unit: var unit } => Info(unit).ConversionToBase.Evaluate(shown).ToDouble(),
                Rasm.UI.Editing.Quantities.Dimension.Physical { Of: var unit } => Info(unit).ConversionToBase.Evaluate(shown).ToDouble(),
                Rasm.UI.Editing.Quantities.Dimension.Number or Rasm.UI.Editing.Quantities.Dimension.Time => shown,
            };

        public Option<string> Symbol(LengthUnit length)
            => dimension switch {
                Rasm.UI.Editing.Quantities.Dimension.Spatial { Power: 1 } => Some(length.Symbol),
                Rasm.UI.Editing.Quantities.Dimension.Angle { Unit: var unit } => Some(UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(Info(unit), LocalText.Culture)),
                Rasm.UI.Editing.Quantities.Dimension.Physical { Of: var unit } => Some(UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(Info(unit), LocalText.Culture)),
                Rasm.UI.Editing.Quantities.Dimension.Number { Suffix: var suffix } => Conversions.Present(suffix),
                Rasm.UI.Editing.Quantities.Dimension.Spatial or Rasm.UI.Editing.Quantities.Dimension.Time => None,
            };

        public rasm_rhino_number_format Format
            => dimension switch {
                Rasm.UI.Editing.Quantities.Dimension.Spatial { Power: 1 } => rasm_rhino_number_format.distance,
                Rasm.UI.Editing.Quantities.Dimension.Angle { Unit: UnitsNet.Units.AngleUnit.Radian } => rasm_rhino_number_format.radians,
                Rasm.UI.Editing.Quantities.Dimension.Angle { Unit: UnitsNet.Units.AngleUnit.Degree } => rasm_rhino_number_format.degrees,
                Rasm.UI.Editing.Quantities.Dimension.Spatial or Rasm.UI.Editing.Quantities.Dimension.Angle or Rasm.UI.Editing.Quantities.Dimension.Physical or Rasm.UI.Editing.Quantities.Dimension.Number or Rasm.UI.Editing.Quantities.Dimension.Time => rasm_rhino_number_format.general,
            };
    }

    private static double PerMeter(LengthUnit length) => Quantities.As(UnitsNet.Length.FromMeters(1), length);

    private static UnitsNet.UnitInfo Info(Enum unit) => UnitsNet.UnitsNetSetup.Default.Quantities.GetUnitInfo(unit);
}
