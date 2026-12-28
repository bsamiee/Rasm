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
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record PortCodec {
    private protected static readonly Guid s_genericIoId = ObjectProxies.StandardParameterIoId(typeof(object));

    internal const string KeyName = "Port.Key";

    internal Seq<Guid> Pins { get; init; }
    internal Option<PortCodec> Carrier { get; init; }
    public abstract Type Item { get; }
    internal PortCodec Storage => Carrier.Map(static codec => codec.Storage).IfNone(this);
    public Type Host => Storage.Item;
    public bool CanInitialize { get; internal init; } = true;
    public bool CanWrite { get; internal init; } = true;

    internal abstract string Explained(string? info);

    // --- [CODING]

    public abstract Fin<object> Decoded(object value, Option<Solving> context = default);
    public abstract Fin<object> Encoded(object value, Option<Solving> context = default);

    // --- [PARAMETERS]

    internal abstract bool Fits(IParameter parameter);
    internal abstract Fin<AbstractParameter> Create(Port port);
    internal abstract Fin<Option<ITree>> Initial(Port port);

    [System.ComponentModel.Description("Gives a parameter from a file the values and the range this version of the plug-in offers, in place of those it was stored with. One its author configures by hand stays as it is")]
    internal abstract Unit Renewed(IParameter parameter, Port port);

    // --- [CARRIERS]

    internal abstract Fin<object?> Unpacked(object? data);
    internal abstract Fin<ITree> Packed(Access access, object? value);

    // --- [ACCESS]

    internal abstract Fin<object?> Read(Solving at, int index, Port port, Access? access = null);
    internal abstract Fin<Unit> Write(Solving at, int index, Port port, object? value);

    // --- [STANDARDS]

    public static Option<PortCodec<T>> For<T>(Side side) where T : notnull
        => TypeDefinition.Declared<T>().IsSome || IsStandard(typeof(T)) ? Some(new PortCodec<T>())
            : HostValues.For(side, typeof(T)).Bind(static held => Optional(held as PortCodec<T>));

    public static PortCodec<int> Choices(params Seq<(string Name, string Info)> options)
        => new() { Indexed = true, Presets = options.Map(static (choice, index) => new Preset<int>(choice.Name, choice.Info, index)).Strict() };

    internal static Guid StandardIoId(Type type)
        => type switch {
            _ when type == typeof(Cage) => typeof(CageParameter).GetIoId(),
            _ when type == typeof(ViewportInfo) => typeof(ViewParameter).GetIoId(),
            _ when type == typeof(Brep) || type == typeof(SubD) || type.IsAssignableTo(typeof(Surface)) => typeof(SurfaceParameter).GetIoId(),
            _ when type.IsAssignableTo(typeof(Curve)) => typeof(CurveParameter).GetIoId(),
            _ => ObjectProxies.StandardParameterIoId(type),
        };

    internal static bool IsStandard(Type type)
        => type == typeof(object)
            || TypeAssistantServer.FindByType(type) is not null
            || StandardIoId(type) != s_genericIoId;

    // --- [KEYS]

    internal static Name Keyed(IDocumentObject parameter)
        => Conversions.Present(parameter.CustomValues.Get(KeyName, "")).Map(static value => (Name)value).IfNone(Name.Empty);

    internal static bool Repeats(Name candidate, Name key) => candidate.IsIndexed && string.Equals(candidate.Label, key.Label, StringComparison.Ordinal);
}

public sealed record PortCodec<T> : PortCodec where T : notnull {
    internal bool Indexed { get; init; }
    public Option<Func<Port, Parameter<T>>> Source { get; init; }
    public Seq<Preset<T>> Presets { get; init; }
    public Option<Action<AbstractParameter>> Configure { get; init; }

    private Func<Option<Solving>, object, Fin<T>> Decode { get; init; } = static (context, held) => held is T direct
        ? direct
        : typeof(T) switch {
            var type when type == typeof(Curve) => Brokered(CurveBroker.ToRhinoCurve(held), held),
            var type when type == typeof(NurbsCurve) => Brokered(CurveBroker.ToRhinoCurve(held)?.ToNurbsCurve(), held),
            var type when type == typeof(Brep) => Brokered(SurfaceBroker.ToBrep(held), held),
            var type when type == typeof(Surface) => SurfaceBroker.ToSurface(held, out string failure) is T surface ? surface : Refused(held, failure),
            var type when type == typeof(NurbsSurface) => SurfaceBroker.ToNurbsSurface(held, out _, out string error) is T nurbs ? nurbs : Refused(held, error),
            var type when type == typeof(SubD) => SurfaceBroker.ToSubD(held, out string failure) is T subD ? subD : Refused(held, failure),
            _ => Garden.IPear(held).Converted<T>(held, Merit.Fair).Map(static pear => pear.Item),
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
                || (parameter.GetType().TryGetIoId(out Guid id) && id == StandardIoId(typeof(T))
                    && (id != s_genericIoId || TypeDefinition.Declared<T>().IsNone)))));

    internal override Fin<Option<ITree>> Initial(Port port)
        => port is not Port<T> typed ? Fault.Of(RhinoReason.Mismatched, (port.Key, port.GetType(), typeof(T)))
            : (typed.Initial || typed.Default.Filter(_ => CanInitialize).Map(static item => Garden.TreeFromList([item])))
                .Traverse(tree => Encoded(tree)).As();

    internal override Fin<AbstractParameter> Create(Port port)
        => (Source.Map(source => Try.lift<AbstractParameter>(() => source(port)).Run())
            || Carrier.Map(carrier => carrier.Create(port))
            || TypeDefinition.Assistant<T>().Map(assistant => assistant.Parameter(port.Nomen, port.Access)))
            .IfNone(() => Try.lift(() => ObjectProxies.TryEmit<AbstractParameter>(StandardIoId(typeof(T)))).Run()
                .Bind(held => Conversions.Required(held, subject: typeof(T))))
            .Bind(parameter => Try.lift(() => {
                _ = Conversions.Present(Carrier.IsNone || Source.IsSome, parameter).Iter(held => ParameterLayout.Describe(port, held, created: true));
                _ = Carrier.IsNone ? Offered(parameter, port) : unit;
                _ = Configure.Iter(configure => configure(parameter));
                return parameter;
            }).Run());

    internal override Unit Renewed(IParameter parameter, Port port)
        => Carrier.Match(
            Some: carrier => carrier.Renewed(parameter, port),
            None: () => (Configure.IsSome, parameter) switch {
                (true, _) => unit,
                (_, IParameter<int> choices) when this is PortCodec<int> { Indexed: true, Presets: var options } => ParameterLayout.Restored(choices, options),
                (_, IParameter<T> typed) when !Presets.IsEmpty && parameter is not (IDeclaredParameter or IPin) => fun(typed.Presets.Clear)().Return(Offered(parameter, port)),
                _ => Offered(parameter, port),
            });

    private Unit Offered(IParameter parameter, Port port) {
        _ = Optional(parameter as IParameter<T>).Iter(typed => Presets.Iter(preset => typed.Presets.Add(preset)));
        return Optional(port as Port<T>).Bind(static typed => typed.Hint).Iter(hint => ignore(parameter switch {
            NumberParameter number => ignore(number.Hint = hint),
            IntegerParameter integer => fun(() => {
                int lower = int.CreateSaturating(decimal.Floor(hint.Lower));
                int upper = int.Max(lower, int.CreateSaturating(decimal.Ceiling(hint.Upper)));
                int current = int.Clamp(int.CreateSaturating(decimal.Round(hint.Value, MidpointRounding.ToEven)), lower, upper);
                integer.Hint = new UiInteger(current, lower, upper);
            })(),
            _ => unit,
        }));
    }

    // --- [CARRIERS]

    internal static Option<Tree<T>> Carried(Access access, object value)
        => (access, value) switch {
            (_, Tree<T> tree) => Some(tree),
            (Access.Item, Pear<T> pear) => Some(Garden.TreeFromPears([pear])),
            (Access.Item, Option<T> option) => option.Map(static item => Garden.TreeFromList([item])),
            (Access.Twig, Twig<T> twig) => Some(Garden.TreeFromTwigs([twig])),
            (Access.Twig, IEnumerable<T> items) => Some(Garden.TreeFromList(items)),
            (Access.Twig, IEnumerable<Option<T>> items) => Some(Garden.TreeFromPears(items.Select(static item => item.Map(Pear<T>.Create).ValueUnsafe()))),
            (Access.Tree, IEnumerable<Seq<T>> branches) => Some(Garden.TreeFromTwigs(branches.Select(static branch => Garden.TwigFromList(branch)))),
            _ => None,
        };

    internal override Fin<object?> Unpacked(object? data)
        => data switch {
            null => Fin.Succ<object?>(value: null),
            IPear pear => Decoded(None, pear).Map(static object? (item) => item),
            ITwig twig => Decoded(None, twig).Map(static object? (items) => items),
            ITree tree => Decoded(tree).Map(static object? (items) => items),
            _ => Fault.Of(RhinoReason.Mismatched, (Item, data.GetType())),
        };

    internal override Fin<ITree> Packed(Access access, object? value)
        => value switch {
            null => Fin.Succ(Garden.ITreeEmpty()),
            T item when access is Access.Item && value is not (Pear<T> or Option<T>) => Encoded(Garden.TreeFromList([item])),
            _ => Carried(access, value).ToFin(Fault.Of(RhinoReason.Mismatched, (access, value.GetType(), Item))).Bind(tree => Encoded(tree)),
        };

    // --- [ACCESS]

    internal override Fin<object?> Read(Solving at, int index, Port port, Access? access = null)
        => (at.Access.AccessIn(index), access ?? port.Access) switch {
            (Access.Item or Access.Twig, Access.Tree) when port.Shared => Fault.Of(RhinoReason.Mismatched, (port.Key, port.Access)),
            (Access.Item, var target) when at.Access.GetIPear(index, out IPear pear) && pear is not null =>
                Decoded(at, pear).Map(object? (value) => target switch {
                    Access.Item => value,
                    Access.Twig => Garden.TwigFromOneValue(pear: value),
                    Access.Tree => Garden.TreeFromPears([value]),
                }),
            (Access.Item, Access.Item) when port.HasDefault || port.Requirement is Requirement.MayBeNull or Requirement.MayBeMissing => Fin.Succ<object?>(value: null),
            (Access.Item, Access.Item) => Fault.Of(RhinoReason.Missing, at.Access.NameIn(index)),
            (Access.Twig, (Access.Twig or Access.Tree) and var target) when at.Access.GetITwig(index, out ITwig twig) && twig is not null =>
                Decoded(at, twig)
                .Map(object? (value) => target is Access.Twig ? value : Garden.TreeFromTwigs<T>([value])),
            (Access.Item or Access.Twig, Access.Twig) => Garden.TwigEmpty<T>(),
            (Access.Tree, Access.Tree) when at.Access.GetITree(index, out ITree tree) && tree is not null =>
                Decoded(tree, at, at.Token).Map(static object? (items) => items),
            (Access.Item or Access.Twig or Access.Tree, Access.Tree) => Garden.TreeEmpty<T>(),
            (var actual, var declared) => Fault.Of(RhinoReason.Mismatched, (at.Access.NameIn(index), actual, declared)),
        };

    private Fin<Pear<T>> Decoded(Option<Solving> context, IPear pear)
        => pear is Pear<T> typed && Carrier.IsNone ? typed : Try.lift(() => Decode(context, pear.Item)).Run().Map(item => Garden.Pear(item, pear.Meta));

    private Fin<Twig<T>> Decoded(Option<Solving> context, ITwig twig)
        => twig is Twig<T> native && Carrier.IsNone
            ? native
            : twig.MapPears((_, pear) => Decoded(context, pear), context.Map(static at => at.Token).IfNone(default(CancellationToken)));

    private static Fin<T> Brokered(object? converted, object held)
        => converted is T value ? value : Garden.IPear(held).Converted<T>(held, Merit.Fair).Map(static pear => pear.Item);

    private static Fin<T> Refused(object held, string? reason)
        => Fault.Of(RhinoReason.Mismatched, (held.GetType(), typeof(T)),
            inner: Conversions.Present(reason).Map(static message => Error.New(message)));

    internal override Fin<Unit> Write(Solving at, int index, Port port, object? value) {
        Fin<Unit> Branch(Twig<T> twig) => (Carrier.IsNone ? twig : twig.MapPears((_, pear) => Encoded(at, pear), at.Token))
            .Map(encoded => at.Write(() => at.Access.SetTwig(index, encoded)));
        return (port.Access, value) switch {
            (_, null) => unit,
            (var access, _) when at.Access.AccessOut(index) != access => Fault.Of(RhinoReason.Mismatched, (port.Key, access, at.Access.AccessOut(index))),
            (Access.Item, Pear<T> pear) => Carrier.IsNone
                ? at.Write(() => at.Access.SetPear(index, pear))
                : Encode(at, pear.Item).Map(item => at.Write(() => at.Access.SetItem(index, item, pear.Meta))),
            (Access.Item, T item) => Carrier.IsNone
                ? at.Write(() => at.Access.SetItem(index, item))
                : Encode(at, item).Map(encoded => at.Write(() => at.Access.SetItem(index, encoded))),
            (Access.Twig, Twig<T> twig) => Branch(twig),
            (Access.Twig, IEnumerable<Option<T>> items) => Branch(Garden.TwigFromPears(items.Select(static item => item.Map(Pear<T>.Create).ValueUnsafe()))),
            (Access.Twig, IEnumerable<T> items) => Branch(Garden.TwigFromList(items)),
            (Access.Tree, Tree<T> tree) => Encoded(tree, at, at.Token).Map(items => at.Written(index, items)),
            (_, var other) => Fault.Of(RhinoReason.Mismatched, (port.Key, other.GetType(), typeof(T))),
        };
    }

    private Fin<IPear> Encoded(Option<Solving> context, IPear pear)
        => Try.lift(() => Encode(context, (T)pear.Item)).Run().Map(value => Garden.IPear(value, pear.Meta));
}
