using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using Eto.Forms;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parsing;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Conversion;
using Grasshopper2.Types.ConversionMethods;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Slider;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.PlugIns;
using static Rhino.Geometry.BoundingBox;
using SuperLinq;
using UUIDNext;

namespace Rasm.Grasshopper.Data;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IGeometric<TSelf> where TSelf : IGeometric<TSelf> {
    public static abstract Seq<GeometryBase> Geometry(TSelf value);

    public static abstract TSelf Transform(TSelf value, Transform transform);

    public static abstract TSelf Deform(TSelf value, SpaceMorph morph);
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class ValueAssistant<T>(string name, Seq<Preset<T>> presets = default) : TypeAssistant<T>(name) {

    // --- [CONTROLS]

    public abstract Option<Control> CreateValueControl(ValueParameter<T> parameter);

    public virtual Seq<Preset<T>> Presets { get; } = presets;
}

public sealed class ValueParameter<T> : Parameter<T>, GrasshopperIO.ICustomIoId {

    // --- [CONSTRUCTION]

    public ValueParameter() : base(new Nomen(typeof(T).Name, "")) { }

    public ValueParameter(string name, string userName, string info, Access access = Access.Item) : base(name, userName, info, access) { }

    public ValueParameter(GrasshopperIO.IReader reader) : base(reader) { }

    // --- [IDENTITY]

    public Guid CustomIoId => DataTypes.IoId(typeof(ValueParameter<T>));

    // --- [PRESENTATION]

    public override bool DisplayCapable => TypeAssistant.ZupportsDraw;

    private Option<ValueAssistant<T>> Assistant => Optional(TypeAssistant as ValueAssistant<T>);

    public override IPresets PresetsWeak {
        get {
            Assistant.Filter(_ => Presets.Count is 0).Iter(owner => owner.Presets.Iter(preset => Presets.Add(preset)));
            return Presets;
        }
    }

    public override Control CreateValueControl()
        => Assistant.Bind(owner => owner.CreateValueControl(this)).ValueUnsafe() ?? base.CreateValueControl();

    protected override IIcon? IconInternal => TypeAssistant?.Icon;

    protected override void CreateDisplayFromTree(Tree<T> tree, DisplayBag bag, CancellationToken token)
        => tree.NonNullPears.TakeWhile(_ => !token.IsCancellationRequested).AsIterable().Iter(pear => TypeAssistant.Draw(pear, bag));
}

file class ValueAssistant<TValue, TKey, TError>(ITypeAssistant<TKey> key, Option<Func<ValueParameter<TValue>, Control>> control = default, Seq<Preset<TValue>> presets = default)
    : ValueAssistant<TValue>($"{char.ToLowerInvariant(typeof(TValue).Name[0])}{typeof(TValue).Name[1..]}", presets)
    where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>
    where TKey : notnull
    where TError : class, IValidationError<TError> {

    // --- [IDENTITY]

    public override IIcon Icon => field ??= AbstractIcon.FromResource(typeof(TValue)) ?? key.Icon;

    public override IEnumerable<string> Constructors => field ??= [Name];

    // --- [VALUES]

    public override TValue Copy(TValue instance) => instance;

    public override int Sort(TValue a, TValue b) => a is null || b is null ? Comparer<TValue>.Default.Compare(a, b) : key.Sort(a.ToValue(), b.ToValue());

    public override string DescribePrimary(Pear<TValue> pear) => key.DescribePrimary(Keyed(pear));

    public override string DescribeSecondary(Pear<TValue> pear) => key.DescribeSecondary(Keyed(pear));

    public override IValueDisplay Show(Pear<TValue> pear) => key.Show(Keyed(pear));

    private static Pear<TKey> Keyed(Pear<TValue> pear) => Garden.Pear(pear.Item.ToValue(), pear.Meta);

    // --- [TEXT]

    public override string Format(TValue instance) => key.Format(instance.ToValue());

    public override Result<TValue> Parse(string constructor, string text, Pear<TValue> existing)
        => key.Parse(constructor: null, text, existing: null) switch {
            { Success: false } failed => Result<TValue>.Fail(failed.Error, text, failed.Start, failed.After),
            var parsed => KeyConversions<TValue, TKey, TError>.Validated(parsed.Value).Match(
                Succ: value => parsed.WithValue(value),
                Fail: error => Result<TValue>.Fail(error.Message, text, parsed.Start, parsed.After)),
        };

    // --- [PERSISTENCE]

    public override bool Write(GrasshopperIO.IWriter writer, GrasshopperIO.Name location, TValue instance) => key.Write(writer, location, instance.ToValue());

    public override bool Read(GrasshopperIO.IReader reader, GrasshopperIO.Name location, out TValue instance) {
        (bool read, TValue result) = key.Read(reader, location, out TKey stored)
            && TValue.Validate(stored, CultureInfo.InvariantCulture, out TValue? value) is null && value is not null
            ? (true, value)
            : (base.Read(reader, location, out TValue fallback), fallback);
        instance = result;
        return read;
    }

    // --- [CONTROLS]

    public override Option<Control> CreateValueControl(ValueParameter<TValue> parameter) => control.Map(create => create(parameter));
}

file sealed class GeometricAssistant<TValue, TKey, TError>(ITypeAssistant<TKey> key) : ValueAssistant<TValue, TKey, TError>(key)
    where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>, IGeometric<TValue>
    where TKey : notnull
    where TError : class, IValidationError<TError> {

    // --- [PREVIEW]

    public override void Draw(Pear<TValue> pear, DisplayBag bag)
        => Shapes(pear.Item).Iter(part => part.Assistant.Draw(Garden.IPear(part.Shape, pear.Meta), bag));

    public override IEnumerable<GeometryBase> ToGeometry(Pear<TValue> pear) => TValue.Geometry(pear.Item);

    private static Seq<(ITypeAssistant Assistant, GeometryBase Shape)> Shapes(TValue instance)
        => TValue.Geometry(instance).Choose(static shape => Optional(TypeAssistantServer.FindByValue(shape)).Map(assistant => (assistant, shape)));

    // --- [SPACES]

    public override BoundingBox BoundingBox(TValue instance)
        => TValue.Geometry(instance).Fold(base.BoundingBox(instance), static (box, shape) => Union(box, shape.GetBoundingBox(accurate: true)));

    public override BoundingBox TransformBox(TValue instance, Transform transformation)
        => TValue.Geometry(instance).Fold(base.TransformBox(instance, transformation), (box, shape) => Union(box, shape.GetBoundingBox(transformation)));

    public override object Transform(TValue instance, Transform matrix) => TValue.Transform(instance, matrix);

    public override object Deform(TValue instance, SpaceMorph morph) => TValue.Deform(instance, morph);

    // --- [POINTS]

    public override bool ClosestPoint(TValue instance, Point3d locus, out Point3d site)
        => Reached(instance, locus, static (part, at) => (part.Assistant.ClosestPoint(part.Shape, at, out Point3d found), found), static (sites, reach) => sites.MinBy(reach), out site);

    public override bool FurthestPoint(TValue instance, Point3d locus, out Point3d site)
        => Reached(instance, locus, static (part, at) => (part.Assistant.FurthestPoint(part.Shape, at, out Point3d found), found), static (sites, reach) => sites.MaxBy(reach), out site);

    private static bool Reached(
        TValue instance, Point3d locus, Func<(ITypeAssistant Assistant, GeometryBase Shape), Point3d, (bool Found, Point3d? Site)> find,
        Func<IEnumerable<Point3d?>, Func<Point3d?, double>, Point3d?> pick, out Point3d site) {
        Point3d? found = pick(Shapes(instance).AsEnumerable().Choose(part => find(part, locus)).Where(static at => at is { IsValid: true }), at => at.GetValueOrDefault().DistanceToSquared(locus));
        site = found ?? locus;
        return found is not null;
    }

    // --- [MEASURES]

    public override bool Length(TValue instance, out double length)
        => Measured(instance, static part => Conversions.Present(part.Assistant.Length(part.Shape, out double size), (size, Point3d.Origin)), out length, out _);

    public override bool Area(TValue instance, out double area)
        => Measured(instance, static part => Conversions.Present(part.Assistant.Area(part.Shape, out double size), (size, Point3d.Origin)), out area, out _);

    public override bool Volume(TValue instance, out double volume)
        => Measured(instance, static part => Conversions.Present(part.Assistant.Volume(part.Shape, out double size), (size, Point3d.Origin)), out volume, out _);

    public override bool AreaCentroid(TValue instance, out double area, out Point3d centroid)
        => Measured(instance, static part => Conversions.Present(part.Assistant.AreaCentroid(part.Shape, out double size, out Point3d center), (size, center)), out area, out centroid);

    public override bool VolumeCentroid(TValue instance, out double volume, out Point3d centroid)
        => Measured(instance, static part => Conversions.Present(part.Assistant.VolumeCentroid(part.Shape, out double size, out Point3d center), (size, center)), out volume, out centroid);

    private static bool Measured(TValue instance, Func<(ITypeAssistant Assistant, GeometryBase Shape), Option<(double Size, Point3d Center)>> measure, out double size, out Point3d center) {
        Seq<(double Size, Point3d Center)> parts = Shapes(instance).Choose(measure).Strict();
        double total = parts.Sum(static part => part.Size);
        size = total;
        center = total is 0d ? Point3d.Origin : parts.Fold(Point3d.Origin, (held, part) => held + (part.Center * (part.Size / total)));
        return !parts.IsEmpty;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class KeyConversions<TValue, TKey, TError>
    where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>
    where TKey : notnull
    where TError : class, IValidationError<TError> {

    // --- [VALIDATION]

    public static Fin<TValue> Validated(TKey key)
        => TValue.Validate(key, CultureInfo.InvariantCulture, out TValue? value) switch {
            null => value!,
            Error fault => fault,
            var rejected => Error.New(string.Create(CultureInfo.InvariantCulture, $"{rejected}")),
        };

    // --- [INBOUND]

    [Merit(Merit.Direct)]
    [Explanation("Validates key as value")]
    public static void Inbound(TKey source, out TValue target)
        => target = Validated(source).IfFail(static TValue (error) => throw ConversionRepository.CustomError(
            typeof(TKey), typeof(TValue), error.Message.Replace("{", "{{", StringComparison.Ordinal).Replace("}", "}}", StringComparison.Ordinal)));

    // --- [OUTBOUND]

    [Merit(Merit.Direct)]
    [Explanation("Reads value key")]
    public static void Outbound(TValue source, out TKey target) => target = source.ToValue();

    // --- [REGISTRATION]

    public static IO<Unit> Registered { get; } = unless(typeof(TKey) == typeof(string), Register(typeof(KeyConversions<TValue, TKey, TError>))).As();

    public static IO<Unit> Register(params Seq<Type> owners)
        => IO.lift(() => owners.Bind(static owner => toSeq(owner.GetMethods(BindingFlags.Public | BindingFlags.Static)))
            .Iter(static method => ignore(ConversionServer.TryAddConversion(method))));
}

file static class NumberConversions<TValue, TKey, TError>
    where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>
    where TKey : struct, INumber<TKey>
    where TError : class, IValidationError<TError> {

    // --- [KEYS]

    public static bool Integral { get; } = typeof(TKey).GetInterfaces().Any(static contract => contract.IsGenericType && contract.GetGenericTypeDefinition() == typeof(IBinaryInteger<>));

    // --- [INBOUND]

    [Merit(Merit.Direct)]
    [Explanation("Validates number as key, rounding integer keys")]
    public static void Inbound(double source, out TValue target)
        => KeyConversions<TValue, TKey, TError>.Inbound(TKey.CreateChecked(Integral ? double.Round(source, MidpointRounding.AwayFromZero) : source), out target);

    [Merit(Merit.Direct)]
    [Explanation("Validates integer as key")]
    public static void Inbound(int source, out TValue target) => KeyConversions<TValue, TKey, TError>.Inbound(TKey.CreateChecked(source), out target);

    [Merit(Merit.Direct)]
    [Explanation("Validates big integer as key")]
    public static void Inbound(BigInteger source, out TValue target) => KeyConversions<TValue, TKey, TError>.Inbound(TKey.CreateChecked(source), out target);

    // --- [OUTBOUND]

    [Merit(Merit.Direct)]
    [Explanation("Reads value key as number")]
    public static void Outbound(TValue source, out double target) => target = double.CreateChecked(source.ToValue());

    [Merit(Merit.Direct)]
    [Explanation("Rounds value key to integer")]
    public static void Outbound(TValue source, out int target) => IntegerConversions.Convert(double.CreateChecked(source.ToValue()), out target);

    // --- [REGISTRATION]

    public static IO<Unit> Registered { get; } = KeyConversions<TValue, TKey, TError>.Register(typeof(NumberConversions<TValue, TKey, TError>), typeof(KeyConversions<TValue, TKey, TError>));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class DataTypes {

    // --- [ROWS]

    public static IO<Unit> Value<TValue, TKey, TError>()
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>
        where TKey : notnull
        where TError : class, IValidationError<TError>
        => Keyed<TValue, TKey>(static key => new ValueAssistant<TValue, TKey, TError>(key), KeyConversions<TValue, TKey, TError>.Registered);

    public static IO<Unit> Choice<TValue, TKey, TError>()
        where TValue : ISmartEnum<TKey, TValue, TError>
        where TKey : notnull
        where TError : class, IValidationError<TError>
        => Keyed<TValue, TKey>(
            static key => new ValueAssistant<TValue, TKey, TError>(key, presets: toSeq(TValue.Items).Map(static item => new Preset<TValue>(string.Create(CultureInfo.InvariantCulture, $"{item.ToValue()}"), item))),
            KeyConversions<TValue, TKey, TError>.Registered);

    public static IO<Unit> Number<TValue, TKey, TError>()
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>
        where TKey : struct, INumber<TKey>
        where TError : class, IValidationError<TError>
        => Keyed<TValue, TKey>(static key => new ValueAssistant<TValue, TKey, TError>(key), NumberConversions<TValue, TKey, TError>.Registered);

    public static IO<Unit> Bounded<TValue, TKey, TError>()
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>, IMinMaxValue<TValue>
        where TKey : struct, INumber<TKey>
        where TError : class, IValidationError<TError>
        => Keyed<TValue, TKey>(
            static key => new ValueAssistant<TValue, TKey, TError>(key, Some(static Control (ValueParameter<TValue> parameter) => {
                Guid runtime = Guid.NewGuid();
                UiNumber standard = UiNumber.Standard(decimal.CreateSaturating(TValue.MinValue.ToValue()), decimal.CreateSaturating(TValue.MaxValue.ToValue()));
                UiNumber limits = NumberConversions<TValue, TKey, TError>.Integral ? standard.WithDecimals(0) : standard;
                Seq<decimal> current = toSeq(parameter.PersistentData.NonNullItems).Map(static value => decimal.CreateSaturating(value.ToValue()));
                SliderControl slider = new(limits) { Width = 200, Height = 24 };
                slider.Values.Assign(current.IsEmpty ? Seq(limits.Value) : current);
                slider.SliderValueChanged += (_, _) => Session.Run(
                    IO.lift(() => toSeq(slider.Values.AllValues).Traverse(static number => KeyConversions<TValue, TKey, TError>.Validated(TKey.CreateChecked(number))).As())
                        .Bind(picked => unless(picked.IsEmpty, IO.lift(() => {
                            parameter.AddUndoRecord(new VerbNoun("Set", parameter.TypeAssistant.Name), new PersistentDataAction(parameter, runtime));
                            parameter.PersistentData = Garden.TreeFromPears(
                                (parameter.PersistentData.PathCount > 0 ? parameter.PersistentData.Paths : Paths.Zero).First, picked.Map(static value => Garden.Pear(value)));
                            parameter.Document?.Solution.DelayedExpire(parameter);
                        })).As()),
                    unit);
                return slider;
            })),
            NumberConversions<TValue, TKey, TError>.Registered);

    public static IO<Unit> Geometric<TValue, TKey, TError>()
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey>, IGeometric<TValue>
        where TKey : notnull
        where TError : class, IValidationError<TError>
        => Keyed<TValue, TKey>(static key => new GeometricAssistant<TValue, TKey, TError>(key), KeyConversions<TValue, TKey, TError>.Registered);

    public static IO<Unit> Assistant<T>()
        => IO.lift(static () => ignore(GrasshopperIO.IO.RegisterRestorableType(typeof(ValueParameter<T>))));

    private static IO<Unit> Keyed<TValue, TKey>(Func<ITypeAssistant<TKey>, TypeAssistant<TValue>> assistant, IO<Unit> conversions)
        => from key in IO.lift(static () => Conversions.Required(TypeAssistantServer.Find<TKey>(), subject: typeof(TKey).ToString()))
           from registered in IO.lift(Fault.Unless(TypeAssistantServer.Register(assistant(key)), RhinoReason.Declined, typeof(TValue)))
           from converted in conversions
           from restorable in Assistant<TValue>()
           select unit;

    // --- [IDENTITY]

    private static readonly ConcurrentDictionary<Type, Guid> s_ids = [];

    internal static Guid IoId(Type type)
        => s_ids.GetOrAdd(type, static type => Uuid.NewNameBased(
            (PlugInRegistry.Identity(type.Assembly).ToOption()
                || Optional(PluginServer.FindPluginForObject(type)).Map(static plugin => plugin.Id)
                || Session.BoundPlugIn.Map(static plugIn => plugIn.Id))
            .IfNone(() => throw Fault.Of(RhinoReason.Missing, type).ToException()),
            type.ToString()));
}
