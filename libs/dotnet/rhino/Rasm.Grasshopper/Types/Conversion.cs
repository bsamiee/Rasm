using System.Numerics;
using Grasshopper2.Types.Conversion;
using Grasshopper2.Types.ConversionMethods;
using Rasm.Grasshopper.Data;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing.Properties;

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
    private delegate void Converting(TSource source, out TTarget target);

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
        => from method in (merit switch {
                   Merit.Direct => Some<Converting>(Direct),
                   Merit.Fair => Some<Converting>(Fair),
                   Merit.Plausible => Some<Converting>(Plausible),
                   Merit.Strange => Some<Converting>(Strange),
                   Merit.Weird => Some<Converting>(Weird),
                   Merit.Zilch => Some<Converting>(Zilch),
                   _ => Option<Converting>.None,
               }).Map(static held => held.Method).ToFin(Fault.Of(RhinoReason.Unsupported, merit))
           from stored in Fin.Succ(s_convert.Swap(_ => Some(convert)))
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
        Option<KeyForm> keyed = ShapeArchive.Keyed(typeof(T)).Filter(static held => held.KeyType != typeof(string));
        return keyed.Map(static held => StateShape.Of(held.KeyType).Read(new Keys<T>(held))).IfNone([])
            + StateShape.Of<T>() switch {
                StateShape.Choice { Items: var items } => Chosen<T>(items, keyed.Map(static held => held.KeyType)),
                StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Dictionary or StateShape.Maybe => [],
            };
    }

    private static Seq<Conversion> Chosen<T>(Seq<(string Name, string Identifier, object Item)> items, Option<Type> key) where T : notnull
        => Seq<(Type Carrier, Conversion Inbound, Conversion Outbound)>(
                (typeof(string),
                    new Conversion<string, T>(Merit.Direct, name => items
                        .Find(item => string.Equals(item.Name, name.Trim(), StringComparison.OrdinalIgnoreCase))
                        .Bind(static item => item.Item is T value ? Some(value) : None)
                        .ToFin(Fault.Of(RhinoReason.Missing, name))),
                    new Conversion<T, string>(Merit.Direct, value => StateShape.Of<T>().Named(value).ToFin(Fault.Of(RhinoReason.Missing, value)))),
                (typeof(int),
                    new Conversion<int, T>(Merit.Direct, index => items.At(index).Bind(static item => item.Item is T value ? Some(value) : None).ToFin(Fault.Of(RhinoReason.OutOfRange, index))),
                    new Conversion<T, int>(Merit.Direct, value => items
                        .Map(static (item, index) => (item.Item, Index: index))
                        .Find(row => Equals(row.Item, value))
                        .Map(static row => row.Index)
                        .ToFin(Fault.Of(RhinoReason.Missing, value)))))
            .Filter(row => !key.Exists(held => held == row.Carrier))
            .Bind(static row => Seq(row.Inbound, row.Outbound));

    private sealed record Keys<T>(KeyForm Keyed) : IShapeReader<Seq<Conversion>> where T : notnull {
        public Seq<Conversion> Read<TKey>() where TKey : notnull
            => Seq<Conversion>(
                    new Conversion<TKey, T>(Merit.Direct, key => Keyed.FromKey(key).Bind(static made => Conversions.Cast<T>(made, typeof(T)))),
                    new Conversion<T, TKey>(Merit.Direct, value => Keyed.Key(value).Bind(static key => Conversions.Cast<TKey>(key, typeof(TKey)))))
                + (Domain.Numbered<TKey>(None, 0d).IsSome ? NumberKeys<T, TKey>.Rows(Keyed) : []);
    }
}

internal static class NumberKeys<T, TKey> where T : notnull where TKey : notnull {
    private static readonly bool s_integral = Type.GetTypeCode(typeof(TKey)) is >= TypeCode.SByte and <= TypeCode.UInt64;

    internal static Seq<Conversion> Rows(KeyForm keyed)
        => Seq<(Type Number, Conversion Inbound, Conversion Outbound)>(
                (typeof(double),
                    new Conversion<double, T>(Merit.Direct, number => Keyed(keyed, s_integral ? double.Round(number, MidpointRounding.AwayFromZero) : number)),
                    new Conversion<T, double>(Merit.Direct, value => Number(keyed, value))),
                (typeof(int),
                    new Conversion<int, T>(Merit.Direct, number => Keyed(keyed, number)),
                    new Conversion<T, int>(Merit.Direct, value => Number(keyed, value).Bind(static number => Try.lift(() => {
                        IntegerConversions.Convert(number, out int whole);
                        return whole;
                    }).Run()))),
                (typeof(BigInteger),
                    new Conversion<BigInteger, T>(Merit.Direct, number => Keyed(keyed, (double)number)),
                    new Conversion<T, BigInteger>(Merit.Direct, value => Number(keyed, value).Bind(static number => Try.lift(() => new BigInteger(number)).Run()))))
            .Filter(static row => row.Number != typeof(TKey))
            .Bind(static row => Seq(row.Inbound, row.Outbound));

    private static Fin<T> Keyed(KeyForm keyed, double number)
        => Domain.Numbered<TKey>(None, number).ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TKey))).Bind(static made => made)
            .Bind(key => keyed.FromKey(key))
            .Bind(static made => Conversions.Cast<T>(made, typeof(T)));

    private static Fin<double> Number(KeyForm keyed, T value)
        => keyed.Key(value).Bind(static key => Conversions.Cast<TKey>(key, typeof(TKey))).Bind(static key => Domain.Number(key).ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TKey))));
}
