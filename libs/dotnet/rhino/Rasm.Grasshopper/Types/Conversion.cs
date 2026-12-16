using System.Numerics;
using Grasshopper2.Types.Conversion;
using Grasshopper2.Types.ConversionMethods;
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
    private static readonly Lock s_gate = new();
    private static readonly Atom<Option<Func<TSource, Fin<TTarget>>>> s_converter = Atom(Option<Func<TSource, Fin<TTarget>>>.None);

    internal override IO<Unit> Registered
        => IO.lift(() => {
            lock (s_gate)
                return Fault.Unless(Enum.IsDefined(Merit), RhinoReason.Unsupported, (typeof(TSource), typeof(TTarget), Merit))
                    .Bind(Fin<ConversionDelegate<TSource, TTarget>> (_) => Merit switch {
                        Merit.Direct => new ConversionDelegate<TSource, TTarget>(Direct),
                        Merit.Fair => new ConversionDelegate<TSource, TTarget>(Fair),
                        Merit.Plausible => new ConversionDelegate<TSource, TTarget>(Plausible),
                        Merit.Strange => new ConversionDelegate<TSource, TTarget>(Strange),
                        Merit.Weird => new ConversionDelegate<TSource, TTarget>(Weird),
                        Merit.Zilch => Fault.Of(RhinoReason.Declined, (typeof(TSource), typeof(TTarget), Merit)),
                    })
                    .Bind(method => Fault.Unless(ConversionServer.TryAddConversion(method.Method), RhinoReason.Declined, (typeof(TSource), typeof(TTarget), Merit)))
                    .Map(_ => ignore(s_converter.Swap(_ => Some(Convert))));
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

    private static TTarget Converted(TSource source) {
        Option<Func<TSource, Fin<TTarget>>> converter;
        lock (s_gate)
            converter = s_converter.Value;

        return converter.ToFin(Fault.Of(RhinoReason.Missing, (typeof(TSource), typeof(TTarget))))
            .Bind(convert => convert(source))
            .IfFail(static TTarget (error) => throw ConversionRepository.CustomError(typeof(TSource), typeof(TTarget), "{0}", nameA: error.Message));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DerivedConversions {
    internal static Seq<Conversion> Of<T>() where T : notnull {
        Option<Data.KeyForm> keyed = DerivedDefaults<T>.Keyed.Filter(static held => held.KeyType != typeof(string));
        return keyed.Map(static held => StateShape.Of(held.KeyType).Read(new Keys<T>())).IfNone([])
            + StateShape.Of<T>() switch {
                StateShape.Choice { Items: var items } => Chosen<T>(items, keyed.Map(static held => held.KeyType)),
                StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
            };
    }

    private static Seq<Conversion> Chosen<T>(Seq<(string Name, string Identifier, object Item)> items, Option<Type> key) where T : notnull {
        Seq<(object Item, int Index)> values = items.Map(static (item, index) => (item.Item, index)).Strict();
        return Pair<T, string>(key,
                static name => DerivedDefaults<T>.Choice(name).ToFin(Fault.Of(RhinoReason.Missing, name)),
                static value => StateShape.Of<T>().Named(value).ToFin(Fault.Of(RhinoReason.Missing, value)))
            + Pair<T, int>(key,
                index => values.At(index).ToFin(Fault.Of(RhinoReason.OutOfRange, index)).Bind(row => Conversions.Cast<T>(row.Item, index)),
                value => values.Find(row => Equals(row.Item, value))
                    .Map(static row => row.Index).ToFin(Fault.Of(RhinoReason.Missing, value)));
    }

    private static Seq<Conversion> Pair<T, TCarrier>(Option<Type> key, Func<TCarrier, Fin<T>> read, Func<T, Fin<TCarrier>> write)
        where T : notnull where TCarrier : notnull
        => key.Exists(static type => type == typeof(TCarrier))
            ? []
            : [new Conversion<TCarrier, T>(Merit.Direct, read), new Conversion<T, TCarrier>(Merit.Direct, write)];

    private sealed record Keys<T> : IShapeReader<Seq<Conversion>> where T : notnull {
        public Seq<Conversion> Read<TKey>() where TKey : notnull
            => StateShape.Keys<T, TKey>().Map(static form => Pair<T, TKey>(None, form.FromKey, value => form.ToKey(value))
                + (Domain.Numbered<TKey>(None, 0d).IsSome ? Numeric(form) : [])).IfNone([]);

        private static Seq<Conversion> Numeric<TKey>((Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey) form) where TKey : notnull {
            Option<Type> key = Some(typeof(TKey));
            bool integral = Type.GetTypeCode(typeof(TKey)) is >= TypeCode.SByte and <= TypeCode.UInt64;
            Fin<T> Read(double number)
                => Domain.Numbered<TKey>(None, number).ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TKey)))
                    .Bind(static made => made).Bind(form.FromKey);
            Fin<double> Number(T value) => Domain.Number(form.ToKey(value)).ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TKey)));
            return Pair<T, double>(key, number => Read(integral ? double.Round(number, MidpointRounding.AwayFromZero) : number), Number)
                + Pair<T, int>(key, number => Read(number), value => Number(value).Bind(static number => Try.lift(() => {
                    IntegerConversions.Convert(number, out int whole);
                    return whole;
                }).Run()))
                + Pair<T, BigInteger>(key, number => Read((double)number), value => Number(value).Bind(static number => Try.lift(() => new BigInteger(number)).Run()));
        }
    }
}
