using System.Collections.Generic;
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
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Types;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;

namespace Rasm.Grasshopper.Ports;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Wire {
    private protected static readonly Guid s_genericIoId = ObjectProxies.StandardParameterIoId(typeof(object));

    internal const string KeyName = "Port.Key";

    internal Seq<Guid> Pins { get; init; }
    internal abstract Type Item { get; }
    internal abstract bool CanInitialize { get; }
    internal abstract bool Fits(IParameter parameter);
    internal abstract Fin<AbstractParameter> Create(Port port);
    internal abstract Fin<Option<ITree>> Initial(Port port);
    internal abstract Fin<object?> Read(Solving at, int index, Port port, Access? access = null);
    internal abstract Fin<Unit> Write(Solving at, int index, Port port, object? value);

    // --- [STANDARDS]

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

public sealed record Wire<T> : Wire where T : notnull {
    public Option<Func<Port, Parameter<T>>> Source { get; init; }
    public Seq<Preset<T>> Presets { get; init; }
    public Option<Action<AbstractParameter>> Configure { get; init; }

    private Option<Wire> Carrier { get; init; }
    private Func<Solving, object, Fin<T>> Decode { get; init; } = static (_, held) => held is T direct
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
    private Func<Solving, T, Fin<object>> Encode { get; init; } = static (_, value) => value;
    private Option<Func<T, Fin<object>>> Initialize { get; init; } = Some<Func<T, Fin<object>>>(static value => value);

    internal override Type Item => typeof(T);
    internal override bool CanInitialize => Initialize.IsSome;

    public Wire<TValue> Map<TValue>(Func<T, Fin<TValue>> read, Func<TValue, Fin<T>> write) where TValue : notnull
        => Map((_, value) => read(value), (_, value) => write(value)) with {
            Initialize = Initialize.Map(initialize => new Func<TValue, Fin<object>>(value => write(value).Bind(initialize))),
        };

    public Wire<TValue> Map<TValue>(Func<Solving, T, Fin<TValue>> read, Func<Solving, TValue, Fin<T>> write) where TValue : notnull
        => new() {
            Pins = Pins,
            Carrier = Some<Wire>(this),
            Decode = (at, held) => Decode(at, held).Bind(value => read(at, value)),
            Encode = (at, value) => write(at, value).Bind(written => Encode(at, written)),
            Initialize = None,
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
                .Traverse(tree => Carrier.IsNone ? Fin.Succ<ITree>(tree)
                    : Initialize.ToFin(Fault.Of(RhinoReason.Unsupported, (port.Key, nameof(Port<T>.Initial))))
                        .Bind(initialize => tree.MapPears((_, pear) => Encoded(pear, item => Try.lift(() => initialize(item)).Run())))).As();

    internal override Fin<AbstractParameter> Create(Port port)
        => (Source.Map(source => Try.lift<AbstractParameter>(() => source(port)).Run())
            || Carrier.Map(carrier => carrier.Create(port))
            || TypeDefinition.Assistant<T>().Map(assistant => assistant.Parameter(port.Nomen, port.Access)))
            .IfNone(() => Try.lift(() => ObjectProxies.TryEmit<AbstractParameter>(StandardIoId(typeof(T)))).Run()
                .Bind(held => Conversions.Required(held, subject: typeof(T))))
            .Map(parameter => {
                _ = Optional(parameter as IParameter<T>)
                    .Filter(_ => Carrier.IsNone)
                    .Iter(typed => Presets.Iter(preset => typed.Presets.Add(preset)));
                _ = Optional(port as Port<T>)
                    .Filter(_ => Carrier.IsNone)
                    .Bind(static typed => typed.Hint)
                    .Iter(hint => ignore(parameter switch {
                        NumberParameter number => fun(() => number.Hint = hint)(),
                        IntegerParameter integer => fun(() => {
                            int lower = (int)decimal.Clamp(decimal.Floor(hint.Lower), int.MinValue, int.MaxValue);
                            int upper = int.Max(lower, (int)decimal.Clamp(decimal.Ceiling(hint.Upper), int.MinValue, int.MaxValue));
                            int current = int.Clamp((int)decimal.Clamp(decimal.Round(hint.Value, MidpointRounding.ToEven), int.MinValue, int.MaxValue), lower, upper);
                            integer.Hint = new UiInteger(current, lower, upper);
                        })(),
                        _ => unit,
                    }));
                _ = Configure.Iter(configure => configure(parameter));
                return parameter;
            });

    // --- [VALUES]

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
                (twig is Twig<T> native && Carrier.IsNone
                    ? native
                    : twig.MapPears((_, pear) => Decoded(at, pear), at.Token))
                .Map(object? (value) => target is Access.Twig ? value : Garden.TreeFromTwigs<T>([value])),
            (Access.Item or Access.Twig, Access.Twig) => Garden.TwigEmpty<T>(),
            (Access.Tree, Access.Tree) when at.Access.GetITree(index, out ITree tree) && tree is not null =>
                tree is Tree<T> native && Carrier.IsNone ? native : tree.MapPears((_, pear) => Decoded(at, pear), at.Token).Map(static object? (items) => items),
            (Access.Item or Access.Twig or Access.Tree, Access.Tree) => Garden.TreeEmpty<T>(),
            (var actual, var declared) => Fault.Of(RhinoReason.Mismatched, (at.Access.NameIn(index), actual, declared)),
        };

    private Fin<Pear<T>> Decoded(Solving at, IPear pear)
        => pear is Pear<T> typed && Carrier.IsNone ? typed : Decode(at, pear.Item).Map(item => Garden.Pear(item, pear.Meta));

    private static Fin<T> Brokered(object? converted, object held)
        => converted is T value ? value : Garden.IPear(held).Converted<T>(held, Merit.Fair).Map(static pear => pear.Item);

    private static Fin<T> Refused(object held, string? reason)
        => Fault.Of(RhinoReason.Mismatched, (held.GetType(), typeof(T)),
            inner: Conversions.Present(reason).Map(static message => Error.New(message)));

    internal override Fin<Unit> Write(Solving at, int index, Port port, object? value) {
        Fin<IPear> Convert(IPear pear) => Encoded(pear, item => Encode(at, item));
        Fin<Unit> Branch(Twig<T> twig) => (Carrier.IsNone ? Fin.Succ<ITwig>(twig) : twig.MapPears((_, pear) => Convert(pear), at.Token))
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
            (Access.Tree, Tree<T> tree) => Carrier.IsNone
                ? at.Written(index, tree)
                : tree.MapPears((_, pear) => Convert(pear), at.Token).Map(items => at.Written(index, items)),
            (_, var other) => Fault.Of(RhinoReason.Mismatched, (port.Key, other.GetType(), typeof(T))),
        };
    }

    private static Fin<IPear> Encoded(IPear pear, Func<T, Fin<object>> encode)
        => encode((T)pear.Item).Map(value => Garden.IPear(value, pear.Meta));
}
