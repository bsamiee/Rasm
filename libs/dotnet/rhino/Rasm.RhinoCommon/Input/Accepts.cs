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
                (getter, doc) => IO.lift(() => {
                    getter.AcceptNumber(enable: true, acceptZero: scale.Nearest(0d).Refusal.IsNone);
                    return @default.Bind(Domain.Number).Iter(based => {
                        LengthUnit length = Viewports.Units(doc, Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport));
                        getter.SetDefaultNumber(scale.Dimension.Shown(based, length));
                    });
                }),
                (getter, doc) => IO.lift(() => {
                    LengthUnit length = Viewports.Units(doc, (Optional(getter.View()) || Optional(doc.Views.ActiveView)).Map(static view => view.ActiveViewport));
                    return domain.Entered(@default, scale.Dimension.Based(getter.Number(), length), doc);
                }).Bind(then)),
            (Domain<string> rule, Func<string, IO<T>> text, Option<string> seed) => Accepted(
                rule, GetResult.String, seed, static getter => getter.AcceptString(enable: true), static (getter, value) => getter.SetDefaultString(value),
                static (getter, _) => IO.lift(getter.StringResult), text),
            (Domain<System.Drawing.Color> rule, Func<System.Drawing.Color, IO<T>> color, Option<System.Drawing.Color> seed) => Accepted(
                rule, GetResult.Color, seed, static getter => getter.AcceptColor(enable: true), static (getter, value) => getter.SetDefaultColor(value),
                static (getter, _) => IO.lift(getter.Color), color),
            (Domain<PointPick> rule, Func<PointPick, IO<T>> pick, Option<PointPick> seed) => Accepted(
                rule, GetResult.Point, seed, static getter => getter.AcceptPoint(enable: true), static (getter, value) => getter.SetDefaultPoint(value.Point),
                PointPick.Of, pick),
            (Domain<Point3d> rule, Func<Point3d, IO<T>> point, Option<Point3d> seed) => Accepted(
                rule, GetResult.Point, seed, static getter => getter.AcceptPoint(enable: true), static (getter, value) => getter.SetDefaultPoint(value),
                static (getter, _) => IO.lift(getter.Point), point),
            (Domain<TValue>.Any or Domain<TValue>.Offered or Domain<TValue>.Text or Domain<TValue>.File, _, _) => Unsupported<T, TValue>(),
        };

    private static AcceptedValue<T> Accepted<T, TValue>(
        Domain<TValue> domain, GetResult result, Option<TValue> seed, Action<GetBaseClass> enable, Action<GetBaseClass, TValue> set,
        Func<GetBaseClass, RhinoDoc, IO<TValue>> read, Func<TValue, IO<T>> then) where TValue : notnull
        => new(result,
            (getter, _) => IO.lift(() => {
                enable(getter);
                return seed.Iter(value => set(getter, value));
            }),
            (getter, doc) => read(getter, doc).Bind(value => IO.lift(() => domain.Admitted(value))).Bind(then));

    private static AcceptedValue<T> Unsupported<T, TValue>() {
        Error error = Fault.Of(RhinoReason.Mismatched, typeof(TValue));
        return new(GetResult.NoResult, (_, _) => IO.fail<Unit>(error), (_, _) => IO.fail<T>(error));
    }
}

internal static class Dimensions {
    extension<T>(Domain<T> domain) where T : notnull {
        internal Fin<T> Decoded(Option<T> current, double based)
            => (domain is Domain<T>.Measured { Scale.Dimension: Rasm.UI.Editing.Quantities.Dimension.Number } && PromptOptions.Integral<T>() && !double.IsInteger(based)
                ? None
                : Domain.Numbered(current, based)).IfNone(() => Fault.Of(RhinoReason.Mismatched, (typeof(T), based)));

        internal Fin<T> Entered(Option<T> current, double based, RhinoDoc doc)
            => domain.Decoded(current, based).Bind(value => domain.Admitted(value, RhinoQuantities.Of(doc)));
    }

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

        public rhino_number_format Format
            => dimension switch {
                Rasm.UI.Editing.Quantities.Dimension.Spatial { Power: 1 } => rhino_number_format.distance,
                Rasm.UI.Editing.Quantities.Dimension.Angle { Unit: UnitsNet.Units.AngleUnit.Radian } => rhino_number_format.radians,
                Rasm.UI.Editing.Quantities.Dimension.Angle { Unit: UnitsNet.Units.AngleUnit.Degree } => rhino_number_format.degrees,
                Rasm.UI.Editing.Quantities.Dimension.Spatial or Rasm.UI.Editing.Quantities.Dimension.Angle or Rasm.UI.Editing.Quantities.Dimension.Physical or Rasm.UI.Editing.Quantities.Dimension.Number or Rasm.UI.Editing.Quantities.Dimension.Time => rhino_number_format.general,
            };
    }

    private static double PerMeter(LengthUnit length) => Quantities.As(UnitsNet.Length.FromMeters(1), length);

    private static UnitsNet.UnitInfo Info(Enum unit) => UnitsNet.UnitsNetSetup.Default.Quantities.GetUnitInfo(unit);
}
