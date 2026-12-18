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

    internal Fin<AbstractParameter> Parameter(Port port)
        => from initial in Initial(port)
           from parameter in Create(port)
           select fun(() => {
               parameter.FallbackName = port.Code;
               parameter.Requirement = port.Requirement;
               parameter.AccessVariability = port.Variability;
               parameter.Modifiers = port.Modifiers;
               parameter.HardMetaData = port.HardMeta;
               parameter.SoftMetaData = port.SoftMeta;
               port.Colour.Iter(colour => parameter.ColourOverride = colour);
               port.Expression.Iter(text => (parameter.ExpressionText, parameter.ExpressionEnabled) = (text, true));
               parameter.CustomValues.Set(KeyName, port.Key.ToString());
               (port.Placement as Placement.Optional)?.Icon.Iter(icon => parameter.CustomValues.Set(ModularComponent.__Icon, icon));
               _ = initial.Iter(tree => parameter.PersistentDataWeak = tree);
           })().Return(parameter);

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

    internal static Option<(IParameter Parameter, int Index)> Found(Component owner, Side side, Name key)
        => toSeq(side switch {
            Side.Input => owner.Parameters.Inputs,
            Side.Output => owner.Parameters.Outputs,
        }).Map(static (parameter, index) => (Parameter: parameter, Index: index))
            .Find(row => Keyed(row.Parameter) == key);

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
                    && (id != s_genericIoId || TypeDefinition.Declared(typeof(T)).IsNone)))));

    internal override Fin<Option<ITree>> Initial(Port port)
        => port is Port<T> typed
            ? typed.Initial.Map(tree => Carrier.IsNone
                    ? Some<ITree>(tree)
                    : Initialize.Map(initialize => tree.MapPears((_, pear) => Try.lift(() => initialize((T)pear.Item)).Run()
                            .Map(value => Garden.IPear(value, pear.Meta))).Map(Some))
                        .IfNone(() => Fault.Of(RhinoReason.Unsupported, (port.Key, nameof(Port<T>.Initial)))))
                .IfNone(() => typed.Default.Map(fallback => Carrier.IsNone
                        ? Some<ITree>(Garden.TreeFromList([fallback]))
                        : Initialize.Map(initialize => Try.lift(() => initialize(fallback)).Run()
                                .Map(static value => Some(Garden.ITreeFromIPears([Garden.IPear(value)]))))
                            .IfNone(Option<ITree>.None))
                    .IfNone(Option<ITree>.None))
            : Fault.Of(RhinoReason.Mismatched, (port.Key, port.GetType(), typeof(T)));

    internal override Fin<AbstractParameter> Create(Port port)
        => (Source.Map(source => Try.lift<AbstractParameter>(() => source(port)).Run())
            || Carrier.Map(carrier => carrier.Create(port))
            || TypeDefinition.Constructed<T>(port.Nomen, port.Access))
            .IfNone(() => Try.lift(() => ObjectProxies.TryEmit<AbstractParameter>(StandardIoId(typeof(T)))).Run()
                .Bind(held => Conversions.Required(held, subject: typeof(T)))
                .Map(parameter => {
                    parameter.ModifyNameAndInfo(port.Nomen.Name, port.Nomen.Info);
                    parameter.OverrideAccess(port.Access, expire: false);
                    return parameter;
                }))
            .Map(parameter => fun(() => {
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
            })().Return(parameter));

    // --- [VALUES]

    internal override Fin<object?> Read(Solving at, int index, Port port, Access? access = null)
        => (at.Access.AccessIn(index), access ?? port.Access) switch {
            (Access.Item or Access.Twig, Access.Tree) when port.Shared => Fault.Of(RhinoReason.Mismatched, (port.Key, port.Access)),
            (Access.Item, var target) when at.Access.GetIPear(index, out IPear pear) && pear is not null =>
                Decoded(at, pear).Map(object? (value) => target switch {
                    Access.Item => value,
                    Access.Twig => Garden.TwigFromOneValue<T>(value),
                    Access.Tree => Garden.TreeFromPears([value]),
                }),
            (Access.Item, Access.Item) when port.HasDefault || port.Requirement is Requirement.MayBeNull or Requirement.MayBeMissing => Fin.Succ<object?>(value: null),
            (Access.Item, Access.Item) => Fault.Of(RhinoReason.Missing, at.Access.NameIn(index)),
            (Access.Twig, (Access.Twig or Access.Tree) and var target) when at.Access.GetITwig(index, out ITwig twig) && twig is not null =>
                (twig is Twig<T> native && Carrier.IsNone
                    ? native
                    : twig.MapPears<T>((_, pear) => Decoded(at, pear), at.Token))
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

    internal override Fin<Unit> Write(Solving at, int index, Port port, object? value)
        => value switch {
            null => unit,
            Pear<T> pear when port.Access is Access.Item => Carrier.IsNone
                ? at.Write(() => at.Access.SetPear(index, pear))
                : Encode(at, pear.Item).Map(item => at.Write(() => at.Access.SetItem(index, item, pear.Meta))),
            T item when port.Access is Access.Item => Carrier.IsNone
                ? at.Write(() => at.Access.SetItem(index, item))
                : Encode(at, item).Map(encoded => at.Write(() => at.Access.SetItem(index, encoded))),
            Twig<T> twig when port.Access is Access.Twig => Carrier.IsNone
                ? at.Write(() => at.Access.SetTwig(index, twig))
                : Twigs(at, index, twig.Pears),
            Tree<T> tree when port.Access is Access.Tree => Carrier.IsNone
                ? at.Written(index, tree)
                : tree.MapPears((_, pear) => Encode(at, (T)pear.Item).Map(item => Garden.IPear(item, pear.Meta)), at.Token)
                    .Map(items => at.Written(index, items)),
            IEnumerable<Option<T>> items when port.Access is Access.Twig => Carrier.IsNone
                ? at.Write(() => at.Access.SetTwig(index, Garden.TwigFromPears(items.Select(static item => item.Map(static value => Garden.Pear(value)).ValueUnsafe()))))
                : Twigs(at, index, items.Select(static item => item.Map(static value => Garden.Pear(value)).ValueUnsafe())),
            IEnumerable<T> items when port.Access is Access.Twig => Carrier.IsNone
                ? at.Write(() => at.Access.SetTwig(index, Garden.TwigFromList(items)))
                : Twigs(at, index, items.Select(static item => (Pear<T>?)Garden.Pear(item))),
            var other => Fault.Of(RhinoReason.Mismatched, (port.Key, other.GetType(), typeof(T))),
        };

    private Fin<Unit> Twigs(Solving at, int index, IEnumerable<Pear<T>?> pears)
        => toSeq(pears).Traverse(pear => {
                at.Token.ThrowIfCancellationRequested();
                return pear is null ? Fin.Succ<IPear?>(value: null) : Encode(at, pear.Item).Map(item => (IPear?)Garden.IPear(item, pear.Meta));
            }).As().Map(items => Garden.ITwigFromPears(items)).Map(twig => at.Write(() => at.Access.SetTwig(index, twig)));
}
