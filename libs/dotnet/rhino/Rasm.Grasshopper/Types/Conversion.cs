using System.Globalization;
using System.Numerics;
using Grasshopper2.Types.Conversion;
using Grasshopper2.Types.ConversionMethods;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing.Properties;

namespace Rasm.Grasshopper.Types;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Conversion(Merit Merit) {
    internal abstract (Type Source, Type Target) Route { get; }
    internal abstract IO<Unit> Registered { get; }
}

public sealed record Conversion<TSource, TTarget>(Merit Merit, Func<TSource, Fin<TTarget>> Convert) : Conversion(Merit)
    where TSource : notnull where TTarget : notnull {
    private static readonly Lock s_gate = new();
    private static readonly Atom<Option<Func<TSource, Fin<TTarget>>>> s_converter = Atom(Option<Func<TSource, Fin<TTarget>>>.None);

    internal override (Type Source, Type Target) Route => (typeof(TSource), typeof(TTarget));

    internal override IO<Unit> Registered
        => IO.lift(() => {
            lock (s_gate)
                return Merit switch {
                    Merit.Direct => Register(Direct),
                    Merit.Fair => Register(Fair),
                    Merit.Plausible => Register(Plausible),
                    Merit.Strange => Register(Strange),
                    Merit.Weird => Register(Weird),
                    Merit.Zilch => Fault.Of(RhinoReason.Declined, (Route, Merit)),
                    _ => Fault.Of(RhinoReason.Unsupported, (Route, Merit)),
                };
        });

    private Fin<Unit> Register(ConversionDelegate<TSource, TTarget> method)
        => s_converter.Value.IsSome ? Fault.Of(RhinoReason.Taken, Route)
            : Try.lift(() => {
                _ = s_converter.Swap(_ => Some(Convert));
                return Fault.Unless(ConversionServer.TryAddConversion(method.Method), RhinoReason.Declined, (Route, Merit));
            }).Run().MapFail(error => {
                _ = s_converter.Swap(static _ => None);
                return error;
            });

    // --- [MERITS]

    [Merit(Merit.Direct)]
    private static void Direct(TSource source, out TTarget target) => target = Converted(source);

    [Merit(Merit.Fair)]
    private static void Fair(TSource source, out TTarget target) => target = Converted(source);

    [Merit(Merit.Plausible)]
    private static void Plausible(TSource source, out TTarget target) => target = Converted(source);

    [Merit(Merit.Strange)]
    private static void Strange(TSource source, out TTarget target) => target = Converted(source);

    [Merit(Merit.Weird)]
    private static void Weird(TSource source, out TTarget target) => target = Converted(source);

    private static TTarget Converted(TSource source)
        => s_converter.Value.Match(
            Some: convert => convert(source).IfFail(static TTarget (error) => throw ConversionRepository.CustomError(typeof(TSource), typeof(TTarget), "{0}", nameA: error.Message)),
            None: static () => throw ConversionRepository.CustomError(typeof(TSource), typeof(TTarget), "The conversion is unavailable."));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DerivedConversions {
    internal static Fin<Seq<Conversion>> Of<T>(TypeDefinition<T> definition) where T : notnull {
        Seq<Grasshopper2.Parameters.Preset<T>> presets = definition.Presets.Strict();
        Seq<T> values = presets.Map(static preset => preset.Value).Strict();
        Option<Data.KeyForm> keyed = DerivedDefaults<T>.Keyed;
        Seq<Conversion> choices = StateShape.Of<T>() is not StateShape.Choice || values.IsEmpty ? [] :
            (keyed.Exists(static key => key.KeyType == typeof(string)) ? Seq<Conversion>() : Pair<T, string>(
                name => DerivedDefaults<T>.Choice(presets, name).ToFin(Fault.Of(RhinoReason.Missing, name)),
                value => Conversions.Present(values.IndexOf(value)).Map(index => presets[index].Name).ToFin(Fault.Of(RhinoReason.Missing, value))))
            + Pair<T, int>(
                index => Conversions.Within(index, values.Count).Map(_ => values[index]),
                value => Conversions.Present(values.IndexOf(value)).ToFin(Fault.Of(RhinoReason.Missing, value)));
        Seq<Conversion> derived = keyed.Map(key => StateShape.Of(key.KeyType).Read(new Keys<T>(choices))).IfNone(choices)
            + Projected(definition.Curve)
            + Projected(definition.Surface)
            + (definition.Geometry.IsSome && !typeof(T).IsAssignableTo(typeof(GeometryBase)) ? Seq<Conversion>(new Conversion<T, GeometryBase>(Merit.Plausible,
                value => definition.Parts(value) switch {
                    [var part] => part,
                    var parts => Fault.Of(RhinoReason.Mismatched, (typeof(T), parts.Count)),
                })) : []);
        return from overrides in Conversions.Unique(definition.Conversions, static conversion => conversion.Route)
               from supported in overrides.Traverse(static conversion => Fault.Unless(conversion.Route.Source != conversion.Route.Target
                   && Enum.IsDefined(conversion.Merit) && conversion.Merit < Merit.Zilch, RhinoReason.Unsupported, (conversion.Route, conversion.Merit))).As()
               select toSeq((overrides + derived).DistinctBy(static conversion => conversion.Route)).Strict();
    }

    private static Seq<Conversion> Projected<T, TGeometry>(Option<Func<T, TGeometry>> project) where T : notnull where TGeometry : GeometryBase
        => typeof(TGeometry).IsAssignableFrom(typeof(T)) ? [] : project.Map(projection => Seq<Conversion>(new Conversion<T, TGeometry>(Merit.Fair,
            value => Optional(projection(value)).ToFin(Fault.Of(RhinoReason.Invalid, typeof(TGeometry)))))).IfNone([]);

    private static Seq<Conversion> Pair<T, TCarrier>(Func<TCarrier, Fin<T>> read, Func<T, Fin<TCarrier>> write, Merit merit = Merit.Direct)
        where T : notnull where TCarrier : notnull => [new Conversion<TCarrier, T>(merit, read), new Conversion<T, TCarrier>(merit, write)];

    private sealed record Keys<T>(Seq<Conversion> Choices) : IShapeReader<Seq<Conversion>> where T : notnull {
        public Seq<Conversion> Read<TKey>() where TKey : notnull
            => StateShape.Keys<T, TKey>().Map(form => Pair(form.FromKey, value => form.ToKey(value))
                + Choices + (Domain.Numbered<TKey>(None, 0d).IsSome ? Numeric(form) : [])).IfNone(Choices);

        private static Seq<Conversion> Numeric<TKey>((Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey) form) where TKey : notnull {
            bool integral = Type.GetTypeCode(typeof(TKey)) is >= TypeCode.SByte and <= TypeCode.UInt64;
            bool exactInteger = integral || typeof(TKey) == typeof(decimal);
            Fin<T> Read(double number)
                => Domain.Numbered<TKey>(None, number).ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TKey)))
                    .Bind(static made => made).Bind(form.FromKey);
            Fin<double> Number(T value) => Domain.Number(form.ToKey(value)).ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TKey)));
            return Pair<T, double>(number => Read(integral ? double.Round(number, MidpointRounding.AwayFromZero) : number), Number, Merit.Fair)
                + Pair<T, int>(number => Read(number), value => Number(value).Bind(static number => Try.lift(() => {
                    IntegerConversions.Convert(number, out int whole);
                    return whole;
                }).Run()), Merit.Fair)
                + Pair<T, BigInteger>(number => exactInteger ? Try.lift(() => (TKey)Convert.ChangeType((decimal)number, typeof(TKey), CultureInfo.InvariantCulture)).Run().Bind(form.FromKey)
                        : Read((double)number),
                    value => exactInteger && form.ToKey(value) is IConvertible whole
                        ? new BigInteger(whole.ToDecimal(CultureInfo.InvariantCulture))
                        : Number(value).Bind(static number => Try.lift(() => new BigInteger(number)).Run()), Merit.Fair);
        }
    }
}
