using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Types;
using Rasm.RhinoCommon.Documents;
using GrasshopperIO;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Ports;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Wire {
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

    private Option<Wire> Carrier { get; init; }
    private Func<Solving, object, Fin<T>> Decode { get; init; } = static (_, held) => Conversions.Cast<T>(held);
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
        => Carrier.Match(Some: carrier => carrier.Fits(parameter),
            None: () => parameter is IParameter<T> || (typeof(T) == typeof(object) && parameter is Parameter));

    internal override Fin<Option<ITree>> Initial(Port port)
        => port is Port<T> typed
            ? (typed.Initial, typed.Default, Initialize, Carrier) switch {
                ({ IsSome: true } tree, _, _, { IsNone: true }) => Some<ITree>((Tree<T>)tree),
                ({ IsSome: true } tree, _, { IsSome: true } initialize, _) => ((Tree<T>)tree)
                    .MapPears((_, pear) => Try.lift(() => ((Func<T, Fin<object>>)initialize)((T)pear.Item)).Run()
                        .Map(value => Garden.IPear(value, pear.Meta)))
                    .Map(Some),
                ({ IsSome: true }, _, { IsNone: true }, _) => Fault.Of(RhinoReason.Unsupported, (port.Key, nameof(Port<T>.Initial))),
                (_, { IsSome: true } fallback, { IsSome: true } initialize, { IsSome: true }) =>
                    Try.lift(() => ((Func<T, Fin<object>>)initialize)((T)fallback)).Run()
                        .Map(static value => Some(Garden.ITreeFromIPears([Garden.IPear(value)]))),
                (_, { IsSome: true } fallback, _, { IsNone: true }) => Some<ITree>(Garden.TreeFromList([(T)fallback])),
                _ => Fin.Succ<Option<ITree>>(None),
            }
            : Fault.Of(RhinoReason.Mismatched, (port.Key, port.GetType(), typeof(T)));

    internal override Fin<AbstractParameter> Create(Port port)
        => (Source.Map(source => Try.lift<AbstractParameter>(() => source(port)).Run())
            || Carrier.Map(carrier => carrier.Create(port))
            || TypeDefinition.Constructed<T>(port.Nomen, port.Access))
            .IfNone(() => Try.lift(() => ObjectProxies.TryEmit<AbstractParameter>(ObjectProxies.StandardParameterIoId(typeof(T)))).Run()
                .Bind(held => Conversions.Required(held, subject: typeof(T)))
                .Map(parameter => {
                    parameter.ModifyNameAndInfo(port.Nomen.Name, port.Nomen.Info);
                    parameter.OverrideAccess(port.Access);
                    return parameter;
                }))
            .Map(parameter => Optional(parameter as IParameter<T>)
                .Filter(_ => Carrier.IsNone).Iter(typed => Presets.Iter(preset => typed.Presets.Add(preset))).Return(parameter));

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

    internal override Fin<Unit> Write(Solving at, int index, Port port, object? value)
        => value switch {
            null => unit,
            Pear<T> pear when port.Access is Access.Item && Carrier.IsNone => at.Write(() => at.Access.SetPear(index, pear)),
            Pear<T> pear when port.Access is Access.Item => Encode(at, pear.Item).Map(item => at.Write(() => at.Access.SetItem(index, item, pear.Meta))),
            T item when port.Access is Access.Item && Carrier.IsNone => at.Write(() => at.Access.SetItem(index, item)),
            T item when port.Access is Access.Item => Encode(at, item).Map(encoded => at.Write(() => at.Access.SetItem(index, encoded))),
            Twig<T> twig when port.Access is Access.Twig && Carrier.IsNone => at.Write(() => at.Access.SetTwig(index, twig)),
            Tree<T> tree when port.Access is Access.Tree && Carrier.IsNone => at.Written(index, tree),
            Tree<T> tree when port.Access is Access.Tree => tree.MapPears((_, pear) => Encode(at, (T)pear.Item).Map(value => Garden.IPear(value, pear.Meta)), at.Token)
                .Map(items => at.Written(index, items)),
            Twig<T> twig when port.Access is Access.Twig => Twigs(at, index, toSeq<Pear<T>?>(twig.Pears)),
            IEnumerable<Option<T>> items when port.Access is Access.Twig && Carrier.IsNone =>
                Fin.Succ(Garden.TwigFromPears(items.Select(static item => item.Map(static value => Garden.Pear(value)).ValueUnsafe())))
                    .Map(twig => at.Write(() => at.Access.SetTwig(index, twig))),
            IEnumerable<Option<T>> items when port.Access is Access.Twig =>
                Twigs(at, index, items.Select(static item => item.Map(static value => Garden.Pear(value)).ValueUnsafe())),
            IEnumerable<T> items when port.Access is Access.Twig && Carrier.IsNone =>
                Fin.Succ(Garden.TwigFromList(items)).Map(twig => at.Write(() => at.Access.SetTwig(index, twig))),
            IEnumerable<T> items when port.Access is Access.Twig => Twigs(at, index, items.Select(static item => (Pear<T>?)Garden.Pear(item))),
            var other => Fault.Of(RhinoReason.Mismatched, (port.Key, other.GetType(), typeof(T))),
        };

    private Fin<Unit> Twigs(Solving at, int index, IEnumerable<Pear<T>?> pears)
        => toSeq(pears).Traverse(pear => {
                at.Token.ThrowIfCancellationRequested();
                return pear is null ? Fin.Succ<IPear?>(value: null) : Encode(at, pear.Item).Map(item => (IPear?)Garden.IPear(item, pear.Meta));
            }).As().Map(items => Garden.ITwigFromPears(items)).Map(twig => at.Write(() => at.Access.SetTwig(index, twig)));
}
