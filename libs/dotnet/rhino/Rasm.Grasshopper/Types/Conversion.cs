using System.Numerics;
using System.Reflection;
using Grasshopper2.Types.Conversion;
using Grasshopper2.Types.ConversionMethods;
using Rasm.Grasshopper.Data;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing.Properties;
using Thinktecture.Internal;

namespace Rasm.Grasshopper.Types;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Conversion(Merit Merit) {
    internal abstract IO<Unit> Registered { get; }
}

public sealed record Conversion<TSource, TTarget>(Merit Merit, Func<TSource, Fin<TTarget>> Convert) : Conversion(Merit)
    where TSource : notnull where TTarget : notnull {
    internal override IO<Unit> Registered => IO.lift(() => MeritConversions<TSource, TTarget>.Registered(Merit, Convert));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MeritConversions<TSource, TTarget> where TSource : notnull where TTarget : notnull {
    private static readonly Atom<Option<Func<TSource, Fin<TTarget>>>> s_convert = Atom(Option<Func<TSource, Fin<TTarget>>>.None);

    // --- [MERITS]

    [Merit(Merit.Direct)]
    public static void Direct(TSource source, out TTarget target) => target = Converted(source);

    [Merit(Merit.Fair)]
    public static void Fair(TSource source, out TTarget target) => target = Converted(source);

    [Merit(Merit.Plausible)]
    public static void Plausible(TSource source, out TTarget target) => target = Converted(source);

    [Merit(Merit.Strange)]
    public static void Strange(TSource source, out TTarget target) => target = Converted(source);

    [Merit(Merit.Weird)]
    public static void Weird(TSource source, out TTarget target) => target = Converted(source);

    [Merit(Merit.Zilch)]
    public static void Zilch(TSource source, out TTarget target) => target = Converted(source);

    // --- [REGISTRATION]

    internal static Fin<Unit> Registered(Merit merit, Func<TSource, Fin<TTarget>> convert)
        => from stored in Fin.Succ(s_convert.Swap(_ => Some(convert)))
           from method in toSeq(typeof(MeritConversions<TSource, TTarget>).GetMethods(BindingFlags.Public | BindingFlags.Static))
               .Find(held => held.GetCustomAttribute<MeritAttribute>() is { } stated && stated.Merit == merit)
               .ToFin(Fault.Of(RhinoReason.Unsupported, merit))
           from added in Fault.Unless(ConversionServer.TryAddConversion(method), RhinoReason.Declined, (Source: typeof(TSource), Target: typeof(TTarget)))
           select added;

    private static TTarget Converted(TSource source)
        => s_convert.Value
            .ToFin(Fault.Of(RhinoReason.Missing, (Source: typeof(TSource), Target: typeof(TTarget))))
            .Bind(convert => convert(source))
            .IfFail(static TTarget (error) => throw ConversionRepository.CustomError(
                typeof(TSource), typeof(TTarget), error.Message.Replace("{", "{{", StringComparison.Ordinal).Replace("}", "}}", StringComparison.Ordinal)));
}

internal static class DerivedConversions {
    internal static Seq<Conversion> Of<T>() where T : notnull {
        Option<Metadata.Keyed> keyed = ShapeArchive.Keyed(typeof(T)).Filter(static held => held.KeyType != typeof(string));
        return keyed
                .Bind(static held => ((Func<Metadata.Keyed, Seq<Conversion>>)Keyed<T, int>).Method.GetGenericMethodDefinition()
                    .MakeGenericMethod(typeof(T), held.KeyType)
                    .Invoke(null, [held]) switch {
                        Seq<Conversion> made => Some(made),
                        _ => None,
                    })
                .IfNone([])
            + StateShape.Of<T>() switch {
                StateShape.Choice { Items: var items } => Chosen<T>(items, keyed.Map(static held => held.KeyType)),
                StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => [],
            };
    }

    private static Seq<Conversion> Keyed<T, TKey>(Metadata.Keyed keyed) where T : notnull where TKey : notnull
        => Seq<Conversion>(
                new Conversion<TKey, T>(Merit.Direct, key => ShapeArchive.FromKey(keyed, key).Bind(static made => Conversions.Cast<T>(made, typeof(T)))),
                new Conversion<T, TKey>(Merit.Direct, value => Conversions.Cast<TKey>(keyed.GetKey(value), typeof(TKey))))
            + toSeq(typeof(TKey).GetInterfaces())
                .Find(static held => held.IsConstructedGenericType && held.GetGenericTypeDefinition() == typeof(INumber<>))
                .Bind(static _ => Optional(typeof(NumberKeys<>).MakeGenericType(typeof(TKey)).GetMethod(nameof(NumberKeys<int>.Of), BindingFlags.NonPublic | BindingFlags.Static)))
                .Bind(method => method.MakeGenericMethod(typeof(T)).Invoke(null, [keyed]) switch {
                    Seq<Conversion> made => Some(made),
                    _ => None,
                })
                .IfNone([]);

    private static Seq<Conversion> Chosen<T>(Seq<(string Name, object Item)> items, Option<Type> key) where T : notnull
        => Seq<(Type Carrier, Conversion Inbound, Conversion Outbound)>(
                (typeof(string),
                    new Conversion<string, T>(Merit.Direct, name => items
                        .Find(item => string.Equals(item.Name, name.Trim(), StringComparison.OrdinalIgnoreCase))
                        .Bind(static item => item.Item is T value ? Some(value) : None)
                        .ToFin(Fault.Of(RhinoReason.Missing, name))),
                    new Conversion<T, string>(Merit.Direct, value => items.Find(item => Equals(item.Item, value)).Map(static item => item.Name).ToFin(Fault.Of(RhinoReason.Missing, value)))),
                (typeof(int),
                    new Conversion<int, T>(Merit.Direct, index => items.At(index).Bind(static item => item.Item is T value ? Some(value) : None).ToFin(Fault.Of(RhinoReason.OutOfRange, index))),
                    new Conversion<T, int>(Merit.Direct, value => items
                        .Map(static (item, index) => (item.Item, Index: index))
                        .Find(row => Equals(row.Item, value))
                        .Map(static row => row.Index)
                        .ToFin(Fault.Of(RhinoReason.Missing, value)))))
            .Filter(row => !key.Exists(held => held == row.Carrier))
            .Bind(static row => Seq(row.Inbound, row.Outbound));
}

internal static class NumberKeys<TKey> where TKey : INumber<TKey> {
    private static readonly bool s_integral = typeof(TKey).GetInterfaces().Any(static held => held.IsConstructedGenericType && held.GetGenericTypeDefinition() == typeof(IBinaryInteger<>));

    internal static Seq<Conversion> Of<T>(Metadata.Keyed keyed) where T : notnull
        => Seq<(Type Number, Conversion Inbound, Conversion Outbound)>(
                (typeof(double),
                    new Conversion<double, T>(Merit.Direct, number => Keyed<T, double>(keyed, s_integral ? double.Round(number, MidpointRounding.AwayFromZero) : number)),
                    new Conversion<T, double>(Merit.Direct, value => Key(keyed, value).Bind(static key => Try.lift(() => double.CreateChecked(key)).Run()))),
                (typeof(int),
                    new Conversion<int, T>(Merit.Direct, number => Keyed<T, int>(keyed, number)),
                    new Conversion<T, int>(Merit.Direct, value => Key(keyed, value).Bind(static key => Try.lift(() => {
                        IntegerConversions.Convert(double.CreateChecked(key), out int whole);
                        return whole;
                    }).Run()))),
                (typeof(BigInteger),
                    new Conversion<BigInteger, T>(Merit.Direct, number => Keyed<T, BigInteger>(keyed, number)),
                    new Conversion<T, BigInteger>(Merit.Direct, value => Key(keyed, value).Bind(static key => Try.lift(() => BigInteger.CreateChecked(key)).Run()))))
            .Filter(static row => row.Number != typeof(TKey))
            .Bind(static row => Seq(row.Inbound, row.Outbound));

    private static Fin<T> Keyed<T, TNumber>(Metadata.Keyed keyed, TNumber number) where T : notnull where TNumber : INumberBase<TNumber>
        => Try.lift(() => TKey.CreateChecked(number)).Run()
            .Bind(key => ShapeArchive.FromKey(keyed, key))
            .Bind(static made => Conversions.Cast<T>(made, typeof(T)));

    private static Fin<TKey> Key<T>(Metadata.Keyed keyed, T value) where T : notnull => Conversions.Cast<TKey>(keyed.GetKey(value), typeof(TKey));
}
