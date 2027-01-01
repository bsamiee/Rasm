using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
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
    private static readonly object s_registration = ConversionServer._registrationLock;

    public abstract Type Source { get; }
    public abstract Type Target { get; }

    internal (Type Source, Type Target) Route => (Source, Target);
    internal abstract Conversion Opened { get; }

    internal abstract Conversion After<TFirst>() where TFirst : notnull;
    private protected abstract ConversionAction Action { get; }

    internal Fin<LanguageExt.Unit> Register() {
        ConversionAction action = Action;
        lock (s_registration)
            return Fault.Unless(ConversionServer._methods.TryAdd(Route, action) || ConversionServer._methods.TryUpdate(Route, action, comparisonValue: null),
                RhinoReason.Declined, (Route, Merit)).Map(static _ => ignore(Interlocked.Exchange(ref ConversionServer._mostRecent.source, value: null)));
    }

    // --- [BRANCHES]

    internal abstract bool Gathers { get; }

    internal abstract IPear? Gathered(ITwig branch, ConversionRecord record, CancellationToken token);

    internal static Conversion OfBranch<TItem, TTarget>(Merit merit, string explanation, Func<Twig<TItem>, Fin<TTarget>> convert) where TItem : notnull where TTarget : notnull
        => new Conversion<TItem, TTarget>(merit, explanation, item => convert(Garden.TwigFromOneValue(item))) { Whole = convert };

    // --- [REFUSALS]

    internal Fin<Conversion> Supported
        => Fault.Unless(Source != Target && Enum.IsDefined(Merit) && Merit is not Merit.Zilch,
            RhinoReason.Unsupported, (Route, Merit)).Map(_ => this);

    private protected ConversionException Refused(Error error) => ConversionRepository.CustomError(Source, Target, "{0}", nameA: error.Message);
}

public sealed record Conversion<TSource, TTarget>(Merit Merit, string Explanation, Func<TSource, Fin<TTarget>> Convert) : Conversion(Merit, Explanation)
    where TSource : notnull where TTarget : notnull {
    private sealed record Branch(Conversion<TSource, TTarget> Stated) : IShapeReader<Conversion> {
        public Conversion Read<TItem>() where TItem : notnull
            => Stated.Convert is Func<Twig<TItem>, Fin<TTarget>> convert ? OfBranch(Stated.Merit, Stated.Explanation, convert) : Stated;
    }

    internal Func<Twig<TSource>, Fin<TTarget>>? Whole { get; init; }

    public override Type Source => typeof(TSource);
    public override Type Target => typeof(TTarget);
    internal override bool Gathers => Whole is not null;

    internal override Conversion Opened
        => Slot.Argument(typeof(TSource), typeof(Twig<>)).Map(item => StateShape.Of(item).Read(new Branch(this))).IfNone(this);

    internal override Conversion After<TFirst>()
        => new Conversion<TFirst, TTarget>(Merit, Explanation, first => ConversionServer.ConvertTQ(first, out TSource? source, out _, out string failure) && source is not null
            ? Convert(source) : Fault.Of(RhinoReason.Mismatched, (typeof(TFirst), typeof(TSource)), inner: Error.New(failure)));

    private protected override ConversionAction Action => new ConversionAction<TSource, TTarget>(Source, Target, Merit, Explanation, Converted);

    private void Converted(TSource source, out TTarget target) => target = Convert(source).IfFail(TTarget (error) => throw Refused(error));

    internal override IPear? Gathered(ITwig branch, ConversionRecord record, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        Fin<TTarget> gathered = Try.lift(() => Whole is { } gather && branch.TryConvert<TSource>(token, record) is { } converted
            ? gather(converted) : Fault.Of(RhinoReason.Unsupported, Route)).Run();
        token.ThrowIfCancellationRequested();
        return gathered.Match(
            Succ: value => {
                record.Add(Merit, $"Conversion from {Naming.Format<TSource>(Prose.GrammarNumber.Plural)} to {Naming.Format<TTarget>()}. {Explanation}");
                return Garden.Pear(value, branch.CommonMetaData);
            },
            Fail: Pear<TTarget>? (error) => {
                record.Add(Merit.Zilch, Refused(error).Message);
                return null;
            });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DerivedConversions {
    private sealed record Following(Conversion Next) : IShapeReader<Conversion> {
        public Conversion Read<TFirst>() where TFirst : notnull => Next.After<TFirst>();
    }

    private sealed record Accepting<T>(string Explanation, Func<object, Fin<T>> Made) : IShapeReader<Option<Conversion>> where T : notnull {
        public Option<Conversion> Read<TValue>() where TValue : notnull
            => PortCodec.For<TValue>(Side.Input).Filter(static codec => codec.Pins.IsEmpty)
                    .Map(codec => StateShape.Of(codec.Host).Read(new Routed<T>(Explanation, value => codec.Decoded(value).Bind(Made))))
                || ShapeArchive.FormatOf(StateShape.Of<TValue>()).Key.Map(form => form.Shape.Read(new Routed<T>(Explanation, key => form.FromKey(key).Bind(Made))))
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

    private sealed record Keys<T>(Seq<Conversion> Choices) : IShapeReader<Seq<Conversion>> where T : notnull {
        public Seq<Conversion> Read<TKey>() where TKey : notnull
            => StateShape.Keys<T, TKey>().Map(form => {
                bool integral = ShapeArchive.IsIntegral(typeof(TKey));
                bool exact = integral || typeof(TKey) == typeof(decimal);
                Fin<T> Numbered(double number) => Domain.Numbered<TKey>(None, number).IfNone(() => Fault.Of(RhinoReason.Unsupported, typeof(TKey))).Bind(form.FromKey);
                Fin<double> Number(T value) => Domain.Number(form.ToKey(value)).ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TKey)));

                return Pair(form.FromKey, value => form.ToKey(value)) + Choices + (Domain.Numbered<TKey>(None, 0d).IsNone ? []
                    : Pair<T, double>(number => Numbered(integral ? double.Round(number, MidpointRounding.AwayFromZero) : number), Number, Merit.Fair)
                    + Pair<T, int>(number => Numbered(number), value => Number(value).Bind(static number => Try.lift(() => {
                        IntegerConversions.Convert(number, out int whole);
                        return whole;
                    }).Run()), Merit.Fair)
                    + Pair<T, BigInteger>(
                        number => exact
                            ? Try.lift(() => Convert.ChangeType((decimal)number, typeof(TKey), CultureInfo.InvariantCulture)).Run().Bind(static made => Conversions.Cast<TKey>(made)).Bind(form.FromKey)
                            : Numbered((double)number),
                        value => exact && form.ToKey(value) is IConvertible whole
                            ? new BigInteger(whole.ToDecimal(CultureInfo.InvariantCulture))
                            : Number(value).Bind(static number => Try.lift(() => new BigInteger(number)).Run()), Merit.Fair));
            }).IfNone(Choices);
    }

    internal static Fin<(Seq<Conversion> Accepted, Seq<Conversion> Routes)> Of<T>(TypeDefinition<T> definition) where T : notnull
        => from stated in Conversions.Unique(definition.Conversions.Map(static conversion => conversion.Opened).Strict(), static conversion => conversion.Route)
           from supported in stated.Traverse(static conversion => conversion.Supported).As()
           let listed = Distinct(supported + (StateShape.Of<T>() is StateShape.Cases cases ? Alternatives<T>(cases) : []))
           let accepted = listed.Filter(static conversion => conversion.Target == typeof(T)).Strict()
           let routes = Distinct(listed + Derived(definition) + Reached<T>(accepted))
           from free in routes.Traverse(static conversion => Fault.Unless(ConversionServer._methods.GetValueOrDefault(conversion.Route) is null, RhinoReason.Taken, conversion.Route)).As()
           select (accepted, routes);

    private static Seq<Conversion> Distinct(Seq<Conversion> conversions) => toSeq(conversions.DistinctBy(static conversion => conversion.Route)).Strict();

    private static Seq<Conversion> Reached<T>(Seq<Conversion> accepted)
        => toSeq(from conversion in accepted.AsEnumerable()
                 where conversion.Source != typeof(string)
                 join action in ConversionServer.Actions.Where(static action => action is { Merit: Merit.Direct, Derived: false } && action.SourceType != typeof(T))
                     on conversion.Source equals action.TargetType
                 where !action.SourceType.IsAssignableTo(conversion.Source)
                 select StateShape.Of(action.SourceType).Read(new Following(conversion)));

    // --- [CASES]

    private static Seq<Conversion> Alternatives<T>(StateShape.Cases cases) where T : notnull
        => cases.Variants.Map((variant, index) => {
            Fin<T> Made(object payload) => cases.Marshal(index, payload).ToFin(Fault.Of(RhinoReason.Mismatched, (typeof(T), variant.Name))).Bind(static made => Conversions.Cast<T>(made));
            return (variant.Shape.Type.IsAssignableTo(typeof(T)) ? None : variant.Shape.Read(new Accepting<T>(variant.Name, Made)))
                || Lead(variant.Shape).Bind(lead => lead.Shape.Read(new Accepting<T>(variant.Name,
                    value => ShapeArchive.FormatOf(variant.Shape).Build(member => Conversions.Present(member.Key == lead.Key, value)).Bind(Made))));
        }).Somes().Strict();

    private static Option<StateMember> Lead(StateShape payload)
        => payload.Parameters.Filter(member => member.Shape is not StateShape.Maybe && (payload.Source is not IObjectTypeShape { Constructor.Parameters: var parameters }
                || parameters.Any(parameter => parameter is { IsRequired: true, HasDefaultValue: false }
                    && member.Key is Key.Named { Name: var name } && string.Equals(parameter.Name, name, StringComparison.OrdinalIgnoreCase)))) switch {
                        [var only] => Some(only),
                        _ => None,
                    };

    // --- [KEYS]

    private static Seq<Conversion> Derived<T>(TypeDefinition<T> definition) where T : notnull
        => DerivedDefaults<T>.Keyed.Map(key => key.Shape.Read(new Keys<T>(Choices(definition.Presets)))).IfNone(() => Choices(definition.Presets))
            + Projected("Its curve.", definition.Curve)
            + Projected("Its surface.", definition.Surface)
            + (definition.HasParts && !typeof(T).IsAssignableTo(typeof(GeometryBase))
                ? Seq<Conversion>(new Conversion<T, GeometryBase>(Merit.Plausible, "Its only shape.", value => definition.Placed(Garden.Pear(value)) switch {
                    [var shape] => shape.Moved(),
                    var shapes => Fault.Of(RhinoReason.Mismatched, (typeof(T), shapes.Count)),
                }))
                : []);

    private static Seq<Conversion> Choices<T>(Seq<Preset<T>> presets) where T : notnull
        => StateShape.Of<T>() switch {
            StateShape.Choice when !presets.IsEmpty => Pair<T, string>(
                    name => DerivedDefaults<T>.Choice(presets, name).ToFin(Fault.Of(RhinoReason.Missing, name)),
                    value => Placed(presets, value).Map(index => presets[index].Name), explanation: "Its name.")
                + Pair<T, int>(
                    index => Conversions.Within(index, presets.Count).Map(_ => presets[index].Value),
                    value => Placed(presets, value), explanation: "Its position in the list."),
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

    private static Seq<Conversion> Pair<T, TCarrier>(Func<TCarrier, Fin<T>> read, Func<T, Fin<TCarrier>> write, Merit merit = Merit.Direct, string explanation = "Its value.")
        where T : notnull where TCarrier : notnull => [new Conversion<TCarrier, T>(merit, explanation, read), new Conversion<T, TCarrier>(merit, explanation, write)];
}
