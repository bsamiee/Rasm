using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Conversion;
using Grasshopper2.Types.ConversionMethods;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Editing.Properties;

namespace Rasm.Grasshopper.Types;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Conversion(Merit Merit) {
    internal abstract (Type Source, Type Target) Route { get; }
    internal abstract Fin<Unit> Register();

    internal Fin<Conversion> Supported
        => Fault.Unless(Route.Source != Route.Target && Merit is Merit.Direct or Merit.Fair or Merit.Plausible or Merit.Strange or Merit.Weird,
            RhinoReason.Unsupported, (Route, Merit)).Map(_ => this);
}

public sealed record Conversion<TSource, TTarget>(Merit Merit, Func<TSource, Fin<TTarget>> Convert) : Conversion(Merit)
    where TSource : notnull where TTarget : notnull {
    private static readonly Ref<Option<Func<TSource, Fin<TTarget>>>> s_converter = Ref(Option<Func<TSource, Fin<TTarget>>>.None);

    internal override (Type Source, Type Target) Route => (typeof(TSource), typeof(TTarget));

    internal override Fin<Unit> Register()
        => Merit switch {
            Merit.Direct => Attach(Direct),
            Merit.Fair => Attach(Fair),
            Merit.Plausible => Attach(Plausible),
            Merit.Strange => Attach(Strange),
            Merit.Weird => Attach(Weird),
            Merit.Zilch => Fault.Of(RhinoReason.Declined, (Route, Merit)),
        };

    private Fin<Unit> Attach(ConversionDelegate<TSource, TTarget> method)
        => atomic(() => (Prior: s_converter.Value, Current: s_converter.Swap(held => held.IsSome ? held : Some(Convert))).Prior.IsSome)
            ? Fault.Of(RhinoReason.Taken, Route)
            : Try.lift(() => Fault.Unless(ConversionServer.TryAddConversion(method.Method), RhinoReason.Declined, (Route, Merit))).Run()
                .MapFail(error => ignore(atomic(() => s_converter.Swap(static _ => None))).Return(error));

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
        => s_converter.Value.ToFin(Fault.Of(RhinoReason.Missing, (typeof(TSource), typeof(TTarget))))
            .Bind(convert => convert(source))
            .IfFail(static TTarget (error) => throw ConversionRepository.CustomError(typeof(TSource), typeof(TTarget), "{0}", nameA: error.Message));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DerivedConversions {
    internal static Fin<Seq<Conversion>> Of<T>(TypeDefinition<T> definition) where T : notnull
        => from overrides in Conversions.Unique(definition.Conversions, static conversion => conversion.Route)
           from supported in overrides.Traverse(static conversion => conversion.Supported).As()
           let routes = toSeq((supported + Derived(definition)).DistinctBy(static conversion => conversion.Route)).Strict()
           let taken = ConversionServer.Actions.Select(static action => (action.SourceType, action.TargetType)).ToFrozenSet()
           from free in routes.Traverse(route => Fault.Unless(!taken.Contains(route.Route), RhinoReason.Taken, route.Route)).As()
           select routes;

    private static Seq<Conversion> Derived<T>(TypeDefinition<T> definition) where T : notnull
        => DerivedDefaults<T>.Keyed.Map(key => StateShape.Of(key.KeyType).Read(new Keys<T>(Choices(definition.Presets)))).IfNone(() => Choices(definition.Presets))
            + Projected(definition.Curve)
            + Projected(definition.Surface)
            + definition.Geometry
                .Filter(static _ => !typeof(T).IsAssignableTo(typeof(GeometryBase)))
                .Map(static role => Seq<Conversion>(new Conversion<T, GeometryBase>(Merit.Plausible, value => role.Parts(value) switch {
                    [var part] => part,
                    var parts => Fault.Of(RhinoReason.Mismatched, (typeof(T), parts.Count)),
                })))
                .IfNone([]);

    private static Seq<Conversion> Choices<T>(Seq<Preset<T>> presets) where T : notnull
        => StateShape.Of<T>() switch {
            StateShape.Choice when !presets.IsEmpty => Pair<T, string>(
                    name => DerivedDefaults<T>.Choice(presets, name).ToFin(Fault.Of(RhinoReason.Missing, name)),
                    value => Placed(presets, value).Map(index => presets[index].Name))
                + Pair<T, int>(
                    index => Conversions.Within(index, presets.Count).Map(_ => presets[index].Value),
                    value => Placed(presets, value)),
            StateShape.Choice or StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        };

    internal static Fin<int> Placed<T>(Seq<Preset<T>> presets, T value) where T : notnull
        => presets.Map((preset, index) => (preset.Value, Index: index)).Find(row => EqualityComparer<T>.Default.Equals(row.Value, value))
            .Map(static row => row.Index).ToFin(Fault.Of(RhinoReason.Missing, value));

    private static Seq<Conversion> Projected<T, TGeometry>(Option<Func<T, TGeometry>> project) where T : notnull where TGeometry : GeometryBase
        => project
            .Filter(static _ => !typeof(TGeometry).IsAssignableFrom(typeof(T)))
            .Map(static projection => Seq<Conversion>(new Conversion<T, TGeometry>(Merit.Fair,
                value => Optional(projection(value)).ToFin(Fault.Of(RhinoReason.Invalid, typeof(TGeometry))))))
            .IfNone([]);

    private static Seq<Conversion> Pair<T, TCarrier>(Func<TCarrier, Fin<T>> read, Func<T, Fin<TCarrier>> write, Merit merit = Merit.Direct)
        where T : notnull where TCarrier : notnull => [new Conversion<TCarrier, T>(merit, read), new Conversion<T, TCarrier>(merit, write)];

    private sealed record Keys<T>(Seq<Conversion> Choices) : IShapeReader<Seq<Conversion>> where T : notnull {
        public Seq<Conversion> Read<TKey>() where TKey : notnull
            => StateShape.Keys<T, TKey>()
                .Map(form => Pair(form.FromKey, value => form.ToKey(value)) + Choices + (Domain.Numbered<TKey>(None, 0d).IsSome ? Numeric(form) : []))
                .IfNone(Choices);

        private static Seq<Conversion> Numeric<TKey>((Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey) form) where TKey : notnull
            => Pair<T, double>(number => Numbered(form, Integral<TKey>() ? double.Round(number, MidpointRounding.AwayFromZero) : number), value => Number(form, value), Merit.Fair)
                + Pair<T, int>(number => Numbered(form, number), value => Number(form, value).Bind(static number => Try.lift(() => Whole(number)).Run()), Merit.Fair)
                + Pair<T, BigInteger>(
                    number => Exact<TKey>()
                        ? Try.lift(() => Convert.ChangeType((decimal)number, typeof(TKey), CultureInfo.InvariantCulture)).Run().Bind(static made => Conversions.Cast<TKey>(made)).Bind(form.FromKey)
                        : Numbered(form, (double)number),
                    value => Exact<TKey>() && form.ToKey(value) is IConvertible whole
                        ? new BigInteger(whole.ToDecimal(CultureInfo.InvariantCulture))
                        : Number(form, value).Bind(static number => Try.lift(() => new BigInteger(number)).Run()), Merit.Fair);

        private static bool Integral<TKey>() => Type.GetTypeCode(typeof(TKey)) is >= TypeCode.SByte and <= TypeCode.UInt64;

        private static bool Exact<TKey>() => Integral<TKey>() || typeof(TKey) == typeof(decimal);

        private static Fin<T> Numbered<TKey>((Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey) form, double number) where TKey : notnull
            => Domain.Numbered<TKey>(None, number).ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TKey))).Bind(static made => made).Bind(form.FromKey);

        private static Fin<double> Number<TKey>((Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey) form, T value) where TKey : notnull
            => Domain.Number(form.ToKey(value)).ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TKey)));

        private static int Whole(double number) {
            IntegerConversions.Convert(number, out int whole);
            return whole;
        }
    }
}
