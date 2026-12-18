using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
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
    internal abstract Fin<AbstractParameter> Create(Port port);
    internal abstract Fin<object?> Read(Solving at, int index, Port port);
    internal abstract Fin<Unit> Write(Solving at, int index, Port port, object? value);

    internal Fin<AbstractParameter> Parameter(Port port)
        => Create(port).Map(parameter => {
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
            return parameter;
        });

    // --- [KEYS]

    internal static string Keyed(IDocumentObject parameter) => parameter.CustomValues.Get(KeyName, "");

    internal static Option<(IParameter Parameter, int Index)> Found(Component owner, Side side, Name key) {
        string name = key.ToString();
        return toSeq(side switch {
            Side.Input => owner.Parameters.Inputs,
            Side.Output => owner.Parameters.Outputs,
        }).Map(static (parameter, index) => (Parameter: parameter, Index: index))
            .Find(row => string.Equals(Keyed(row.Parameter), name, StringComparison.Ordinal));
    }

    internal static bool Repeats(Name candidate, Name key) => candidate.IsIndexed && string.Equals(candidate.Label, key.Label, StringComparison.Ordinal);
}

public sealed record Wire<T> : Wire where T : notnull {
    public Option<Func<Port, AbstractParameter>> Source { get; init; }
    public Seq<Preset<T>> Presets { get; init; }

    private Option<Wire> Carrier { get; init; }
    private Func<Solving, object, Fin<T>> Decode { get; init; } = static (_, held) => Conversions.Cast<T>(held);
    private Func<Solving, T, Fin<object>> Encode { get; init; } = static (_, value) => value;

    internal override Type Item => typeof(T);

    public Wire<TValue> Map<TValue>(Func<Solving, T, Fin<TValue>> read, Func<Solving, TValue, Fin<T>> write) where TValue : notnull
        => new() {
            Pins = Pins,
            Carrier = Some<Wire>(this),
            Decode = (at, held) => Decode(at, held).Bind(value => read(at, value)),
            Encode = (at, value) => write(at, value).Bind(written => Encode(at, written)),
        };

    // --- [PARAMETERS]

    internal override Fin<AbstractParameter> Create(Port port)
        => (Source.Map(source => Try.lift(() => source(port)).Run())
            || Carrier.Map(carrier => carrier.Create(port))
            || TypeDefinition.Constructed<T>(port.Nomen, port.Access))
            .IfNone(() => Try.lift(() => ObjectProxies.TryEmit<AbstractParameter>(ObjectProxies.StandardParameterIoId(typeof(T)))).Run()
                .Bind(held => Conversions.Required(held, subject: typeof(T)))
                .Map(parameter => {
                    parameter.ModifyNameAndInfo(port.Nomen.Name, port.Nomen.Info);
                    parameter.OverrideAccess(port.Access);
                    return parameter;
                }))
            .Map(parameter => {
                Optional(parameter as IParameter<T>).Iter(typed => {
                    Presets.Iter(preset => typed.Presets.Add(preset));
                    port.Fallback.Bind(static held => held is T item ? Some(item) : None).Iter(value => typed.PersistentData = Garden.TreeFromList([value]));
                });
                return parameter;
            });

    // --- [VALUES]

    internal override Fin<object?> Read(Solving at, int index, Port port)
        => (at.Access.AccessIn(index), port.Access) switch {
            (Access.Item or Access.Twig, Access.Tree) when port.Shared => Fault.Of(RhinoReason.Mismatched, (port.Key, port.Access)),
            (Access.Item, var target) when at.Access.GetIPear(index, out IPear pear) && pear is not null =>
                Decoded(at, pear).Map(object? (value) => target switch {
                    Access.Item => value,
                    Access.Twig => Garden.TwigFromOneValue(value),
                    Access.Tree => Garden.TreeFromPears([value]),
                }),
            (Access.Item, Access.Item) when port.Requirement is Requirement.MayBeNull or Requirement.MayBeMissing => Fin.Succ<object?>(value: null),
            (Access.Item, Access.Item) => Fault.Of(RhinoReason.Missing, at.Access.NameIn(index)),
            (Access.Twig, Access.Twig or Access.Tree) when at.Access.GetITwig(index, out ITwig twig) && twig is not null =>
                (twig is Twig<T> native && Carrier.IsNone
                    ? native
                    : toSeq<IPear?>(twig.Pears).Traverse(held => Optional(held).Traverse(pear => Decoded(at, pear)).As().Map(static pear => pear.ValueUnsafe())).As()
                        .Map(static pears => Garden.TwigFromPears(pears)))
                .Map(object? (value) => port.Access is Access.Twig ? value : Garden.TreeFromTwigs<T>([value])),
            (Access.Item or Access.Twig, Access.Twig) => Garden.TwigEmpty<T>(),
            (Access.Tree, Access.Tree) when at.Access.GetITree(index, out ITree tree) && tree is not null =>
                tree is Tree<T> native && Carrier.IsNone ? native : Try.lift(() => (object?)tree.ConvertItems(
                    item => Decode(at, item).ThrowIfFail(), nullReplacement: null, at.Token)).Run(),
            (Access.Item or Access.Twig or Access.Tree, Access.Tree) => Garden.TreeEmpty<T>(),
            (var actual, var declared) => Fault.Of(RhinoReason.Mismatched, (at.Access.NameIn(index), actual, declared)),
        };

    private Fin<Pear<T>> Decoded(Solving at, IPear pear) => Decode(at, pear.Item).Map(item => Garden.Pear(item, pear.Meta));

    internal override Fin<Unit> Write(Solving at, int index, Port port, object? value)
        => value switch {
            null => unit,
            Pear<T> pear => Encode(at, pear.Item).Map(item => fun(() => at.Access.SetItem(index, item, pear.Meta))()),
            T item when port.Access is Access.Item => Encode(at, item).Map(encoded => fun(() => at.Access.SetItem(index, encoded))()),
            Twig<T> twig when Carrier.IsNone => fun(() => at.Access.SetTwig(index, twig))(),
            Tree<T> tree when Carrier.IsNone => at.Written(index, tree),
            Tree<T> tree => Try.lift(() => at.Written(index,
                tree.ConvertPears(pear => Garden.IPear(Encode(at, pear.Item).ThrowIfFail(), pear.Meta), token: at.Token))).Run(),
            Twig<T> twig => Twigs(at, index, toSeq<Pear<T>?>(twig.Pears)),
            Seq<Option<T>> items => Twigs(at, index, items.Map(static item => item.Match(Some: static held => (Pear<T>?)Garden.Pear(held), None: static () => null))),
            Seq<T> items when Carrier.IsNone => fun(() => at.Access.SetTwig(index, Garden.TwigFromList(items)))(),
            Seq<T> items => Twigs(at, index, items.Map(static item => (Pear<T>?)Garden.Pear(item))),
            var other => Fault.Of(RhinoReason.Mismatched, (port.Key, other.GetType(), typeof(T))),
        };

    private Fin<Unit> Twigs(Solving at, int index, Seq<Pear<T>?> pears)
        => pears.Traverse(pear => pear is null
                ? Fin.Succ<IPear?>(value: null)
                : Encode(at, pear.Item).Map(item => (IPear?)Garden.IPear(item, pear.Meta)))
            .As().Map(items => fun(() => at.Access.SetTwig(index, Garden.ITwigFromPears(items)))());
}
