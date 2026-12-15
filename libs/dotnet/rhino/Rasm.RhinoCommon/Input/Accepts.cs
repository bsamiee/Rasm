using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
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

    public static AcceptedValue<T> Of<TValue>(Domain<TValue> domain, Func<TValue, IO<T>> then, Option<TValue> @default = default) where TValue : notnull
        => domain switch {
            Domain<TValue>.Measured { Scale: var scale } => new(
                GetResult.Number,
                (getter, doc) => IO.lift(() => getter.AcceptNumber(enable: true, scale.Low <= 0d && scale.High >= 0d))
                    .Bind(_ => @default.Bind(Domain<TValue>.Number).Traverse(based =>
                        IO.lift(() => getter.SetDefaultNumber(scale.Quantity.Shown(based, Viewports.Units(doc, None))))).As())
                    .Map(static _ => unit),
                (getter, doc) =>
                    from unit in IO.lift(() => Viewports.Units(doc, Optional(getter.View()).Map(static view => view.ActiveViewport)))
                    from number in IO.lift(getter.Number)
                    from value in IO.lift(Domain<TValue>.Numbered(@default, scale.Quantity.Based(number, unit)).ToFin(Fault.Of(RhinoReason.Mismatched, number)).Bind(static made => made))
                    from answer in then(value)
                    select answer),
            Domain<TValue>.Any or Domain<TValue>.Offered or Domain<TValue>.Text or Domain<TValue>.File
                => s_entries.Find(typeof(TValue)).Match(
                    Some: entry => new AcceptedValue<T>(
                        entry.Result,
                        (getter, _) => IO.lift(() => entry.Accept(getter)).Bind(_ => @default.Traverse(held => IO.lift(() => entry.Seed(getter, held))).As()).Map(static _ => unit),
                        (getter, doc) => entry.Read(getter, doc).Bind(read => read is TValue value ? then(value) : IO.fail<T>(Fault.Of(RhinoReason.Mismatched, read.GetType())))),
                    None: () => new AcceptedValue<T>(
                        GetResult.NoResult,
                        static (_, _) => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, typeof(TValue))),
                        static (_, _) => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, typeof(TValue))))),
        };

    private static readonly HashMap<Type, Entry> s_entries = toHashMap(Seq(
        (typeof(string), new Entry(GetResult.String, static getter => getter.AcceptString(enable: true),
            static (getter, held) => getter.SetDefaultString(Conversions.Unset(Optional(held as string))),
            static (getter, _) => IO.lift(() => (object)getter.StringResult()))),
        (typeof(System.Drawing.Color), new Entry(GetResult.Color, static getter => getter.AcceptColor(enable: true),
            static (getter, held) => getter.SetDefaultColor(held is System.Drawing.Color color ? color : System.Drawing.Color.Empty),
            static (getter, _) => IO.lift(() => (object)getter.Color()))),
        (typeof(Point3d), new Entry(GetResult.Point, static getter => getter.AcceptPoint(enable: true),
            static (getter, held) => getter.SetDefaultPoint(held is Point3d point ? point : Point3d.Unset),
            static (getter, _) => IO.lift(() => (object)getter.Point()))),
        (typeof(PointPick), new Entry(GetResult.Point, static getter => getter.AcceptPoint(enable: true),
            static (getter, held) => getter.SetDefaultPoint(held is PointPick pick ? pick.Point : Point3d.Unset),
            static (getter, doc) => PointPick.Of(getter, doc).Map(static pick => (object)pick)))));

    private sealed record Entry(GetResult Result, Action<GetBaseClass> Accept, Action<GetBaseClass, object> Seed, Func<GetBaseClass, RhinoDoc, IO<object>> Read);
}

public sealed record NothingEntry<T>(Option<string> Shown, IO<T> Then);

public sealed record TimeoutEntry<T>(NodaTime.Duration Wait, IO<T> Then);

public sealed record ChangedEntry<T>(HostEvent<Unit> Signal, IO<T> Then);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QuantityEntry {
    extension(Quantity quantity) {
        public double Shown(double based, LengthUnit length)
            => quantity switch {
                Quantity.Length => Quantities.As(UnitsNet.Length.FromMeters(Quantities.Exact(based)), length),
                Quantity.Angle { Unit: var unit } => UnitsNet.QuantityInfoExtensions.ConvertValueFromBaseUnit(UnitsNet.Quantity.GetUnitInfo(unit), Quantities.Exact(based)).ToDouble(),
                Quantity.Unit { Of: var unit } => UnitsNet.QuantityInfoExtensions.ConvertValueFromBaseUnit(UnitsNet.Quantity.GetUnitInfo(unit), Quantities.Exact(based)).ToDouble(),
                Quantity.Number or Quantity.Time => based,
            };

        public double Based(double shown, LengthUnit length)
            => quantity switch {
                Quantity.Length => Quantities.From(shown, length).Meters.ToDouble(),
                Quantity.Angle { Unit: var unit } => UnitsNet.QuantityInfoExtensions.ConvertValueToBaseUnit(UnitsNet.Quantity.GetUnitInfo(unit), Quantities.Exact(shown)).ToDouble(),
                Quantity.Unit { Of: var unit } => UnitsNet.QuantityInfoExtensions.ConvertValueToBaseUnit(UnitsNet.Quantity.GetUnitInfo(unit), Quantities.Exact(shown)).ToDouble(),
                Quantity.Number or Quantity.Time => shown,
            };

        public Option<string> Symbol(LengthUnit length)
            => quantity switch {
                Quantity.Length => Some(length.Symbol),
                Quantity.Angle { Unit: var unit } => Some(UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(UnitsNet.Quantity.GetUnitInfo(unit), LocalText.Culture)),
                Quantity.Unit { Of: var unit } => Some(UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(UnitsNet.Quantity.GetUnitInfo(unit), LocalText.Culture)),
                Quantity.Number { Suffix: var suffix } => Conversions.Present(suffix),
                Quantity.Time => None,
            };

        public rasm_rhino_number_format Format
            => quantity switch {
                Quantity.Length => rasm_rhino_number_format.distance,
                Quantity.Angle { Unit: UnitsNet.Units.AngleUnit.Radian } => rasm_rhino_number_format.radians,
                Quantity.Angle => rasm_rhino_number_format.degrees,
                Quantity.Number or Quantity.Time or Quantity.Unit => rasm_rhino_number_format.general,
            };
    }
}
