using System.Collections;
using System.Collections.Generic;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Conversion;
using Grasshopper2.Types.Shapes;
using Grasshopper2.UI;
using GrasshopperIO;
using Rasm.Editing.Properties;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon;
using Rhino.DocObjects;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record PortCodec {
    internal const string KeyName = "Port.Key";

    internal Seq<Guid> Pins { get; init; }
    internal Option<PortCodec> Carrier { get; init; }
    public bool CanInitialize { get; internal init; } = true;
    public bool CanWrite { get; internal init; } = true;

    public abstract Type Item { get; }
    internal PortCodec Storage => Carrier.Map(static codec => codec.Storage).IfNone(this);
    public Type Host => Storage.Item;

    internal abstract string Explained(string? info);

    // --- [CODING]

    public abstract Fin<object> Decoded(object value, Option<Solving> context = default);
    public abstract Fin<object> Encoded(object value, Option<Solving> context = default);

    // --- [PARAMETERS]

    internal abstract bool Fits(IParameter parameter);
    internal abstract Fin<AbstractParameter> Create(Port port);
    internal abstract Fin<Option<ITree>> Initial(Port port);

    // --- [CARRIERS]

    internal abstract Fin<object?> Unpacked(object? data, Option<Solving> context = default);
    internal abstract Fin<ITree> Packed(Access access, object? value, CancellationToken cancellationToken);

    // --- [ACCESS]

    internal abstract Fin<Unit> Write(Solving at, int index, Port port, object? value);

    // --- [STANDARDS]

    public static Option<PortCodec<T>> For<T>(Side side) where T : notnull
        => TypeDefinition.Declared<T>().IsSome || typeof(T) == typeof(object) || TypeAssistantServer.FindByType(typeof(T)) is not null
            || StandardId(typeof(T)) != typeof(GenericParameter).GetIoId()
                ? Some(new PortCodec<T>()) : HostValues.For(side, typeof(T)).Bind(static held => Optional(held as PortCodec<T>));

    public static PortCodec<int> Choices(params Seq<(string Name, string Info)> options)
        => new() { Indexed = true, Presets = options.Map(static (choice, index) => new Preset<int>(choice.Name, choice.Info, index)).Strict() };

    internal static Guid StandardId(Type type)
        => type == typeof(Cage) ? typeof(CageParameter).GetIoId()
            : type == typeof(ViewportInfo) ? typeof(ViewParameter).GetIoId()
            : type == typeof(Brep) || type == typeof(SubD) || type.IsAssignableTo(typeof(Surface)) ? typeof(SurfaceParameter).GetIoId()
            : type.IsAssignableTo(typeof(Curve)) ? typeof(CurveParameter).GetIoId()
            : ObjectProxies.StandardParameterIoId(type);

    // --- [KEYS]

    internal static Name Keyed(IDocumentObject parameter)
        => Conversions.Present(parameter.CustomValues.Get(KeyName, "")).Map(static value => (Name)value).IfNone(Name.Empty);
}

public sealed record PortCodec<T> : PortCodec where T : notnull {
    private static readonly Guid s_standardId = StandardId(typeof(T));

    internal bool Indexed { get; init; }
    public Option<Func<Port, Parameter<T>>> Source { get; init; }
    public Seq<Preset<T>> Presets { get; init; }
    public Option<Action<AbstractParameter>> Configure { get; init; }

    private Func<Option<Solving>, object, Fin<T>> Decode { get; init; } = static (_, held) => held is T direct
        ? direct
        : typeof(T) switch {
            var type when type == typeof(Curve) => CurveBroker.ToRhinoCurve(held) is T curve ? curve : Converted(held),
            var type when type == typeof(NurbsCurve) => Nurbs(held) is T curve ? curve : Converted(held),
            var type when type == typeof(Brep) || type == typeof(Surface) || type == typeof(NurbsSurface) || type == typeof(SubD) => SurfaceValue(held),
            _ => Converted(held),
        };

    private Func<Option<Solving>, T, Fin<object>> Encode { get; init; } = static (_, value) => value;

    public override Type Item => typeof(T);

    internal override string Explained(string? info) => Carrier.Match(Some: carrier => carrier.Explained(info), None: () => TypeDefinition.Explained<T>(info));

    // --- [CODING]

    public override Fin<object> Decoded(object value, Option<Solving> context = default)
        => Try.lift(() => Decode(context, value)).Run().Map(static object (decoded) => decoded);

    public override Fin<object> Encoded(object value, Option<Solving> context = default)
        => Conversions.Cast<T>(value).Bind(item => Try.lift(() => Encode(context, item)).Run());

    public Fin<Tree<T>> Decoded(ITree tree, Option<Solving> context = default, CancellationToken cancellationToken = default)
        => cancellationToken.IsCancellationRequested ? Errors.Cancelled
            : tree is Tree<T> typed && Carrier.IsNone ? typed
            : tree.MapPears((_, pear) => Decoded(context, pear), cancellationToken);

    public Fin<ITree> Encoded(Tree<T> tree, Option<Solving> context = default, CancellationToken cancellationToken = default)
        => cancellationToken.IsCancellationRequested ? Errors.Cancelled
            : !CanWrite || (context.IsNone && !CanInitialize) ? Fault.Of(RhinoReason.Unwritable, Item)
            : Carrier.IsNone ? tree
            : tree.MapPears((_, pear) => Encoded(context, pear), cancellationToken);

    public PortCodec<TValue> ReadAs<TValue>(Func<T, Fin<TValue>> read) where TValue : notnull
        => Mapped((_, value) => read(value), static (_, _) => Fault.Of(RhinoReason.Unwritable, typeof(TValue)), canInitialize: false) with { CanWrite = false };

    public PortCodec<TValue> Map<TValue>(Func<T, Fin<TValue>> read, Func<TValue, Fin<T>> write) where TValue : notnull
        => Mapped((_, value) => read(value), (_, value) => write(value), CanInitialize);

    public PortCodec<TValue> Map<TValue>(Func<Solving, T, Fin<TValue>> read, Func<Solving, TValue, Fin<T>> write) where TValue : notnull
        => Mapped(
            (context, value) => context.Match(Some: at => read(at, value), None: static () => Fault.Of(RhinoReason.Unavailable, typeof(TValue))),
            (context, value) => context.Match(Some: at => write(at, value), None: static () => Fault.Of(RhinoReason.Unavailable, typeof(TValue))), canInitialize: false);

    private PortCodec<TValue> Mapped<TValue>(Func<Option<Solving>, T, Fin<TValue>> read, Func<Option<Solving>, TValue, Fin<T>> write, bool canInitialize) where TValue : notnull
        => new() {
            Pins = Pins, Carrier = Some<PortCodec>(this), CanInitialize = canInitialize, CanWrite = CanWrite,
            Decode = (at, held) => Decode(at, held).Bind(value => read(at, value)),
            Encode = (at, value) => write(at, value).Bind(written => Encode(at, written)),
        };

    // --- [PARAMETERS]

    internal override bool Fits(IParameter parameter)
        => Carrier.Match(
            Some: carrier => carrier.Fits(parameter),
            None: () => parameter is IParameter<T> || (parameter is Parameter && (typeof(T) == typeof(object)
                || (parameter.GetType().TryGetIoId(out Guid id) && id == s_standardId
                    && (id != typeof(GenericParameter).GetIoId() || TypeDefinition.Declared<T>().IsNone)))));

    internal override Fin<Option<ITree>> Initial(Port port)
        => port is not Port<T> typed ? Fault.Of(RhinoReason.Mismatched, (port.Key, port.GetType(), typeof(T)))
            : (typed.Initial || typed.Default.Filter(_ => CanInitialize).Map(static item => Garden.TreeFromList([item])))
                .Traverse(tree => Encoded(tree, cancellationToken: CancellationToken.None)).As();

    internal override Fin<AbstractParameter> Create(Port port)
        => (Source.Map(source => Try.lift<AbstractParameter>(() => source(port)).Run())
            || Carrier.Map(carrier => carrier.Create(port))
            || TypeDefinition.Assistant<T>().Map(assistant => assistant.Parameter(port.Nomen, port.Access)))
            .IfNone(() => Try.lift(() => ObjectProxies.TryEmit<AbstractParameter>(s_standardId)).Run()
                .Bind(held => Conversions.Required(held, subject: typeof(T))))
            .Bind(parameter => Try.lift(() => {
                _ = Conversions.Present(Carrier.IsNone || Source.IsSome, parameter).Iter(held => ParameterLayout.Describe(port, held, created: true));
                _ = Conversions.Present(Carrier.IsNone, parameter).Iter(held => {
                    _ = Optional(held as IParameter<T>).Iter(typed => Presets.Iter(preset => typed.Presets.Add(preset)));
                    _ = Optional(port as Port<T>).Bind(static typed => typed.Hint).Iter(hint => ignore(held switch {
                        NumberParameter number => ignore(number.Hint = hint),
                        IntegerParameter integer => ignore(integer.Hint = new UiInteger(int.CreateSaturating(decimal.Round(hint.Value, MidpointRounding.ToEven)),
                            int.CreateSaturating(decimal.Floor(hint.Lower)), int.CreateSaturating(decimal.Ceiling(hint.Upper)))),
                        _ => unit,
                    }));
                });
                _ = Configure.Iter(configure => configure(parameter));
                return parameter;
            }).Run());

    // --- [CARRIERS]

    internal static Option<Tree<T>> Carried(Access access, object value)
        => (access, value) switch {
            (_, Tree<T> tree) => Some(tree),
            (Access.Item, Pear<T> pear) => Some(Garden.TreeFromPears([pear])),
            (Access.Item, Option<T> option) => option.Map(static item => Garden.TreeFromList([item])),
            (Access.Twig, _) => Branch(value).Map(static twig => Garden.TreeFromTwigs([twig])),
            (Access.Tree, Seq<Option<object>> rows) => rows.Traverse(static row => row.Match(
                Some: Branch, None: static () => Some(Garden.TwigEmpty<T>()))).As().Map(static twigs => Garden.TreeFromTwigs(twigs)),
            (Access.Tree, IEnumerable branches) => toSeq(branches.Cast<object>()).Traverse(static branch => Branch(branch)).As().Map(static twigs => Garden.TreeFromTwigs(twigs)),
            _ => None,
        };

    internal static Option<Twig<T>> Branch(object? value)
        => value switch {
            Twig<T> twig => Some(twig),
            IEnumerable<Option<T>> items => Some(Garden.TwigFromPears(items.Select(static item => item.Map(Pear<T>.Create).ValueUnsafe()))),
            IEnumerable<T> items => Some(Garden.TwigFromList(items)),
            IEnumerable items when StateShape.Of(items.GetType()) is StateShape.Sequence { Element: StateShape.Maybe maybe } && maybe.Inner.Type == typeof(T)
                => Some(Garden.TwigFromPears(items.Cast<object?>().Select(item => maybe.Present(item).Map(static value => Garden.Pear((T)value)).ValueUnsafe()))),
            _ => None,
        };

    internal override Fin<object?> Unpacked(object? data, Option<Solving> context = default)
        => data switch {
            null => Fin.Succ<object?>(value: null),
            IPear pear => Decoded(context, pear).Map(static object? (item) => item),
            ITwig twig => Decoded(context, twig).Map(static object? (items) => items),
            ITree tree => Decoded(tree, context, context.Map(static at => at.Token).IfNone(default(CancellationToken))).Map(static object? (items) => items),
            _ => Fault.Of(RhinoReason.Mismatched, (Item, data.GetType())),
        };

    internal override Fin<ITree> Packed(Access access, object? value, CancellationToken cancellationToken)
        => value switch {
            null => Fin.Succ(Garden.ITreeEmpty()),
            T item when access is Access.Item && value is not (Pear<T> or Option<T>) => Encoded(Garden.TreeFromList([item]), cancellationToken: cancellationToken),
            _ => Carried(access, value).ToFin(Fault.Of(RhinoReason.Mismatched, (access, value.GetType(), Item))).Bind(tree => Encoded(tree, cancellationToken: cancellationToken)),
        };

    // --- [ACCESS]

    private Fin<Pear<T>> Decoded(Option<Solving> context, IPear pear)
        => pear is Pear<T> typed && Carrier.IsNone ? typed : Try.lift(() => Decode(context, pear.Item)).Run().Map(item => Garden.Pear(item, pear.Meta));

    private Fin<Twig<T>> Decoded(Option<Solving> context, ITwig twig)
        => twig is Twig<T> native && Carrier.IsNone
            ? native
            : twig.MapPears((_, pear) => Decoded(context, pear), context.Map(static at => at.Token).IfNone(default(CancellationToken)));

    private static NurbsCurve? Nurbs(object held) {
        Curve? curve = CurveBroker.ToRhinoCurve(held);
        using Curve? temporary = CurveBroker.IsCurve(held) is CurveType.None or CurveType.Curve ? null : curve;
        return curve?.ToNurbsCurve();
    }

    private static Fin<T> SurfaceValue(object held) {
        GeometryBase? temporary = null;
        string? failure = null;
        try {
            temporary = SourceOf(held);
            GeometryBase? source = temporary;
            if (held is not (Guid or BoundingBox or Sphere or Tube or Box or Plane)) temporary = null;
            GeometryBase? result = source is null ? null : typeof(T) switch {
                var type when type == typeof(Brep) => SurfaceBroker.ToBrep(source),
                var type when type == typeof(Surface) => SurfaceBroker.ToSurface(source, out failure),
                var type when type == typeof(NurbsSurface) => SurfaceBroker.ToNurbsSurface(source, out _, out failure),
                _ => SurfaceBroker.ToSubD(source, out failure),
            };
            if (ReferenceEquals(source, result) || (source is Brep && result is Surface)) temporary = null;
            return result is T value ? value : held switch {
                Guid or BoundingBox => Converted(held, failure),
                Brep or Surface or SubD => typeof(T) == typeof(Brep) ? Converted(held, failure) : Refused(),
                _ when typeof(T) == typeof(Brep) => Refused(),
                _ when source is Brep || typeof(T) == typeof(SubD) => Converted(held, failure),
                _ when typeof(T) == typeof(NurbsSurface) && (source is Surface || ConversionServer.FindConversion(held.GetType(), typeof(Surface)) is not { Derived: true })
                    => Converted(held, failure),
                _ => Refused(),
            };
        } finally {
            temporary?.Dispose();
        }

        Fin<T> Refused() => Fault.Of(RhinoReason.Mismatched, (held.GetType(), typeof(T)), inner: Optional(failure).Map(static reason => Error.New(reason)));

        static GeometryBase? SourceOf(object data)
            => SurfaceBroker.CastOrConvert(data, out Surface surface, out Brep brep, out SubD subD) switch {
                SurfaceLikeType.Surf => surface,
                SurfaceLikeType.Brep => brep,
                SurfaceLikeType.SubD => subD,
                _ => null,
            };
    }

    private static Fin<T> Converted(object held, string? failure = null)
        => ConversionServer.Convert(held, out T result, out Merit merit, out string explanation) && result is not null && merit <= Merit.Fair
            ? result : Fault.Of(RhinoReason.Mismatched, (held, held.GetType(), Target: typeof(T), merit),
                inner: Optional(failure ?? explanation).Map(static reason => Error.New(reason)));

    internal override Fin<Unit> Write(Solving at, int index, Port port, object? value)
        => (port.Access, value) switch {
            (_, null) => unit,
            (var access, _) when at.Access.AccessOut(index) != access => Fault.Of(RhinoReason.Mismatched, (port.Key, access, at.Access.AccessOut(index))),
            (Access.Item, Pear<T> pear) => Carrier.IsNone
                ? at.Write(() => at.Access.SetPear(index, pear))
                : Encode(at, pear.Item).Map(item => at.Write(() => at.Access.SetItem(index, item, pear.Meta))),
            (Access.Item, T item) => Carrier.IsNone
                ? at.Write(() => at.Access.SetItem(index, item))
                : Encode(at, item).Map(encoded => at.Write(() => at.Access.SetItem(index, encoded))),
            (Access.Twig, _) => Branch(value).ToFin(Fault.Of(RhinoReason.Mismatched, (port.Key, value.GetType(), typeof(T))))
                .Bind(twig => Carrier.IsNone ? twig : twig.MapPears((_, pear) => Encoded(at, pear), at.Token))
                .Map(encoded => at.Write(() => at.Access.SetTwig(index, encoded))),
            (Access.Tree, Tree<T> tree) => Encoded(tree, at, at.Token).Map(items => at.Written(index, items)),
            (_, var other) => Fault.Of(RhinoReason.Mismatched, (port.Key, other.GetType(), typeof(T))),
        };

    private Fin<IPear> Encoded(Option<Solving> context, IPear pear)
        => Try.lift(() => Encode(context, (T)pear.Item)).Run().Map(value => Garden.IPear(value, pear.Meta));
}
