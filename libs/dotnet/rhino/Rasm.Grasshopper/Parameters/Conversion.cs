using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using Grasshopper2;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using Grasshopper2.Types;
using Grasshopper2.Types.Conversion;
using Grasshopper2.Types.ConversionMethods;
using PolyType.Abstractions;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Grasshopper.Components;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record Conversion(Merit Merit, string Explanation) {
    public abstract Type Source { get; }
    public abstract Type Target { get; }

    internal (Type Source, Type Target) Route => (Source, Target);

    internal virtual Conversion Opened => this;

    internal abstract Conversion After<TFirst>() where TFirst : notnull;

    internal abstract Fin<LanguageExt.Unit> Register();

    // --- [BRANCHES]

    internal abstract bool Gathers { get; }

    internal abstract bool Takes(Type item);

    internal abstract IPear? Gathered(ITwig branch, ConversionRecord record, CancellationToken token);

    internal static Conversion OfBranch<TItem, TTarget>(Merit merit, string explanation, Func<Twig<TItem>, Fin<TTarget>> convert) where TItem : notnull where TTarget : notnull
        => new Conversion<TItem, TTarget>(merit, explanation, item => convert(Garden.TwigFromOneValue(item))) { Whole = convert };

    // --- [REFUSALS]

    internal Fin<Conversion> Supported
        => Fault.Unless(Source != Target && Merit is Merit.Direct or Merit.Fair or Merit.Plausible or Merit.Strange or Merit.Weird,
            RhinoReason.Unsupported, (Route, Merit)).Map(_ => this);

    private protected ConversionException Refused(Error error) => ConversionRepository.CustomError(Source, Target, "{0}", nameA: error.Message);
}

public sealed record Conversion<TSource, TTarget>(Merit Merit, string Explanation, Func<TSource, Fin<TTarget>> Convert) : Conversion(Merit, Explanation)
    where TSource : notnull where TTarget : notnull {
    internal Func<Twig<TSource>, Fin<TTarget>>? Whole { get; init; }

    public override Type Source => typeof(TSource);
    public override Type Target => typeof(TTarget);

    internal override Conversion Opened
        => Slot.Argument(typeof(TSource), typeof(Twig<>)).Map(item => StateShape.Of(item).Read(new Branch(this))).IfNone(this);

    internal override Conversion After<TFirst>()
        => new Conversion<TFirst, TTarget>(Merit, Explanation, first => ConversionServer.ConvertTQ(first, out TSource? source, out _, out string failure) && source is not null
            ? Convert(source) : Fault.Of(RhinoReason.Mismatched, (typeof(TFirst), typeof(TSource)), inner: Error.New(failure)));

    internal override Fin<LanguageExt.Unit> Register()
        => Try.lift(() => Fault.Unless(ConversionServer.TryAddConversion(new ConversionMethod(Merit, Explanation, new ConversionDelegate<TSource, TTarget>(Converted))),
            RhinoReason.Declined, (Route, Merit))).Run();

    private void Converted(TSource source, out TTarget target) => target = Convert(source).IfFail(TTarget (error) => throw Refused(error));

    // --- [BRANCHES]

    internal override bool Gathers => Whole is not null;

    internal override bool Takes(Type item)
        => Gathers && (item.IsAssignableTo(typeof(TSource)) || ConversionServer.FindConversion(item, typeof(TSource)) is { Merit: Merit.Direct });

    internal override IPear? Gathered(ITwig branch, ConversionRecord record, CancellationToken token)
        => Try.lift(() => Whole is { } gather && branch.TryConvert<TSource>(token, record) is { } converted ? gather(converted) : Fault.Of(RhinoReason.Unsupported, Route)).Run().Match(
            Succ: value => {
                record.Add(Merit, $"Conversion from {Naming.Format<TSource>(Prose.GrammarNumber.Plural)} to {Naming.Format<TTarget>()}. {Explanation}");
                return Garden.Pear(value, branch.CommonMetaData);
            },
            Fail: Pear<TTarget>? (error) => {
                record.Add(Merit.Zilch, Refused(error).Message);
                return null;
            });

    private sealed record Branch(Conversion<TSource, TTarget> Stated) : IShapeReader<Conversion> {
        public Conversion Read<TItem>() where TItem : notnull
            => Stated.Convert is Func<Twig<TItem>, Fin<TTarget>> convert ? OfBranch(Stated.Merit, Stated.Explanation, convert) : Stated;
    }
}

file sealed class ConversionMethod(Merit merit, string explanation, Delegate method) : MethodInfo {
    private readonly Attribute[] _attributes = [new MeritAttribute(merit), new ExplanationAttribute(explanation)];

    public override MethodAttributes Attributes => method.Method.Attributes;
    public override Type? DeclaringType => method.Method.DeclaringType;
    public override RuntimeMethodHandle MethodHandle => method.Method.MethodHandle;
    public override string Name => method.Method.Name;
    public override Type? ReflectedType => method.Method.ReflectedType;
    public override Type ReturnType => method.Method.ReturnType;
    public override ICustomAttributeProvider ReturnTypeCustomAttributes => method.Method.ReturnTypeCustomAttributes;

    public override Delegate CreateDelegate(Type delegateType) => method;

    public override MethodInfo GetBaseDefinition() => method.Method.GetBaseDefinition();

    public override Attribute[] GetCustomAttributes(bool inherit) => _attributes;

    public override Attribute[] GetCustomAttributes(Type attributeType, bool inherit) => [.. _attributes.Where(attributeType.IsInstanceOfType)];

    public override MethodImplAttributes GetMethodImplementationFlags() => method.Method.GetMethodImplementationFlags();

    public override ParameterInfo[] GetParameters() => method.Method.GetParameters();

    public override object? Invoke(object? obj, BindingFlags invokeAttr, Binder? binder, object?[]? parameters, CultureInfo? culture)
        => method.Method.Invoke(method.Target, invokeAttr, binder, parameters, culture);

    public override bool IsDefined(Type attributeType, bool inherit) => _attributes.Any(attributeType.IsInstanceOfType);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DerivedConversions {
    internal static Fin<(Seq<Conversion> Listed, Seq<Conversion> Routes)> Of<T>(TypeDefinition<T> definition) where T : notnull
        => from stated in Conversions.Unique(definition.Conversions.Map(static conversion => conversion.Opened).Strict(), static conversion => conversion.Route)
           from supported in stated.Traverse(static conversion => conversion.Supported).As()
           let listed = Distinct(supported + (StateShape.Of<T>() is StateShape.Cases cases ? Alternatives<T>(cases) : []))
           let actions = toSeq(ConversionServer.Actions).Strict()
           let routes = Distinct(listed + Derived(definition) + Reached<T>(listed, actions))
           let taken = actions.Select(static action => (action.SourceType, action.TargetType)).ToFrozenSet()
           from free in routes.Traverse(conversion => Fault.Unless(!taken.Contains(conversion.Route), RhinoReason.Taken, conversion.Route)).As()
           select (listed, routes);

    private static Seq<Conversion> Distinct(Seq<Conversion> conversions) => toSeq(conversions.DistinctBy(static conversion => conversion.Route)).Strict();

    // --- [REACH]

    private static Seq<Conversion> Reached<T>(Seq<Conversion> listed, Seq<ConversionAction> actions)
        => toSeq(from conversion in listed.AsEnumerable()
                 where conversion.Target == typeof(T) && conversion.Source != typeof(string)
                 join action in actions.Filter(static action => action is { Merit: Merit.Direct, Derived: false } && action.SourceType != typeof(T))
                     on conversion.Source equals action.TargetType
                 where !action.SourceType.IsAssignableTo(conversion.Source)
                 select StateShape.Of(action.SourceType).Read(new Following(conversion)));

    private sealed record Following(Conversion Next) : IShapeReader<Conversion> {
        public Conversion Read<TFirst>() where TFirst : notnull => Next.After<TFirst>();
    }

    // --- [CASES]

    private static Seq<Conversion> Alternatives<T>(StateShape.Cases cases) where T : notnull
        => cases.Variants.Map((variant, index) => {
            string explanation = Optional(variant.Shape.Source.AttributeProvider.GetCustomAttribute<DescriptionAttribute>(inherit: true))
                .Map(static stated => stated.Description).IfNone(variant.Name);
            Fin<T> Made(object payload) => cases.Marshal(index, payload).ToFin(Fault.Of(RhinoReason.Mismatched, (typeof(T), variant.Name))).Bind(static made => Conversions.Cast<T>(made));
            return (variant.Shape.Type.IsAssignableTo(typeof(T)) ? None : variant.Shape.Read(new Accepting<T>(explanation, Made)))
                || Lead(variant.Shape).Bind(lead => lead.Shape.Read(new Accepting<T>(explanation, value => variant.Shape.Read(new Leading(lead.Key, value)).Bind(Made))));
        }).Somes().Strict();

    private static Option<StateMember> Lead(StateShape payload)
        => payload.Parameters.Filter(member => member.Shape is not StateShape.Maybe && (payload.Source is not IObjectTypeShape { Constructor.Parameters: var parameters }
                || parameters.Any(parameter => parameter is { IsRequired: true, HasDefaultValue: false }
                    && member.Key is Key.Named { Name: var name } && string.Equals(parameter.Name, name, StringComparison.OrdinalIgnoreCase)))) switch {
                        [var only] => Some(only),
                        _ => None,
                    };

    private sealed record Leading(Key Lead, object Value) : IShapeReader<Fin<object>> {
        public Fin<object> Read<TPayload>() where TPayload : notnull
            => StateShape.Of<TPayload>().Built<TPayload>(member => Conversions.Present(member.Key == Lead, Value)).Map(static object (made) => made);
    }

    private sealed record Accepting<T>(string Explanation, Func<object, Fin<T>> Made) : IShapeReader<Option<Conversion>> where T : notnull {
        public Option<Conversion> Read<TValue>() where TValue : notnull
            => PortCodec.For<TValue>(Side.Input).Filter(static codec => codec.Pins.IsEmpty)
                    .Map(codec => StateShape.Of(codec.Host).Read(new Routed<T>(Explanation, value => codec.Decoded(value).Bind(Made))))
                || ShapeArchive.Keyed(typeof(TValue)).Map(form => form.Shape.Read(new Routed<T>(Explanation, key => form.FromKey(key).Bind(Made))))
                || (Slot.Argument(typeof(TValue), typeof(Twig<>)).Map(static item => StateShape.Of(item))
                        || (StateShape.Of<TValue>() is StateShape.Sequence sequence ? Some(sequence.Element) : None))
                    .Bind(item => item.Read(new Collected<TValue, T>(Explanation, Made)));
    }

    private sealed record Routed<T>(string Explanation, Func<object, Fin<T>> Made) : IShapeReader<Conversion> where T : notnull {
        public Conversion Read<TSource>() where TSource : notnull => new Conversion<TSource, T>(Merit.Direct, Explanation, value => Made(value));
    }

    private sealed record Collected<TValue, T>(string Explanation, Func<object, Fin<T>> Made) : IShapeReader<Option<Conversion>> where TValue : notnull where T : notnull {
        public Option<Conversion> Read<TItem>() where TItem : notnull
            => PortCodec.For<TItem>(Side.Input).Filter(static codec => codec.Carrier.IsNone)
                .Bind(static _ => typeof(TValue) == typeof(Twig<TItem>)
                    ? Some<Func<Twig<TItem>, object>>(static branch => branch)
                    : StateShape.Collection<TValue, TItem>().Bind(static form => form.Made)
                        .Map(static make => new Func<Twig<TItem>, object>(branch => make(toSeq(branch.NonNullItems).Strict()))))
                .Map(gather => Conversion.OfBranch<TItem, T>(Merit.Direct, Explanation, branch => Made(gather(branch))));
    }

    // --- [KEYS]

    private static Seq<Conversion> Derived<T>(TypeDefinition<T> definition) where T : notnull
        => DerivedDefaults<T>.Keyed.Map(key => key.Shape.Read(new Keys<T>(Choices(definition.Presets)))).IfNone(() => Choices(definition.Presets))
            + Projected("Its curve.", definition.Curve)
            + Projected("Its surface.", definition.Surface)
            + (definition.HasParts && !typeof(T).IsAssignableTo(typeof(GeometryBase))
                ? Seq<Conversion>(new Conversion<T, GeometryBase>(Merit.Plausible, "Its only shape.", value => definition.Shapes(Garden.Pear(value)) switch {
                    [var shape] => shape,
                    var shapes => Fault.Of(RhinoReason.Mismatched, (typeof(T), shapes.Count)),
                }))
                : []);

    private static Seq<Conversion> Choices<T>(Seq<Preset<T>> presets) where T : notnull
        => StateShape.Of<T>() switch {
            StateShape.Choice when !presets.IsEmpty => Pair<T, string>("Its name.",
                    name => DerivedDefaults<T>.Choice(presets, name).ToFin(Fault.Of(RhinoReason.Missing, name)),
                    value => Placed(presets, value).Map(index => presets[index].Name))
                + Pair<T, int>("Its position in the list.",
                    index => Conversions.Within(index, presets.Count).Map(_ => presets[index].Value),
                    value => Placed(presets, value)),
            StateShape.Choice or StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        };

    internal static Fin<int> Placed<T>(Seq<Preset<T>> presets, T value) where T : notnull
        => presets.Map((preset, index) => (preset.Value, Index: index)).Find(row => EqualityComparer<T>.Default.Equals(row.Value, value))
            .Map(static row => row.Index).ToFin(Fault.Of(RhinoReason.Missing, value));

    private static Seq<Conversion> Projected<T, TGeometry>(string explanation, Option<Func<T, TGeometry>> project) where T : notnull where TGeometry : GeometryBase
        => project
            .Filter(static _ => !typeof(TGeometry).IsAssignableFrom(typeof(T)))
            .Map(projection => Seq<Conversion>(new Conversion<T, TGeometry>(Merit.Fair, explanation,
                value => Optional(projection(value)).ToFin(Fault.Of(RhinoReason.Invalid, typeof(TGeometry))))))
            .IfNone([]);

    private static Seq<Conversion> Pair<T, TCarrier>(string explanation, Func<TCarrier, Fin<T>> read, Func<T, Fin<TCarrier>> write, Merit merit = Merit.Direct)
        where T : notnull where TCarrier : notnull => [new Conversion<TCarrier, T>(merit, explanation, read), new Conversion<T, TCarrier>(merit, explanation, write)];

    private sealed record Keys<T>(Seq<Conversion> Choices) : IShapeReader<Seq<Conversion>> where T : notnull {
        public Seq<Conversion> Read<TKey>() where TKey : notnull
            => StateShape.Keys<T, TKey>()
                .Map(form => Pair("Its value.", form.FromKey, value => form.ToKey(value)) + Choices + (Domain.Numbered<TKey>(None, 0d).IsSome ? Numeric(form) : []))
                .IfNone(Choices);

        private static Seq<Conversion> Numeric<TKey>((Func<T, TKey> ToKey, Func<TKey, Fin<T>> FromKey) form) where TKey : notnull
            => Pair<T, double>("Its value.", number => Numbered(form, Integral<TKey>() ? double.Round(number, MidpointRounding.AwayFromZero) : number), value => Number(form, value), Merit.Fair)
                + Pair<T, int>("Its value.", number => Numbered(form, number), value => Number(form, value).Bind(static number => Try.lift(() => Whole(number)).Run()), Merit.Fair)
                + Pair<T, BigInteger>("Its value.",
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
