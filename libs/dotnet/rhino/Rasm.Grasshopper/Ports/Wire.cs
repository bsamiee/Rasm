using System.Globalization;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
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
    private const char Repeat = '#';

    internal abstract Type Item { get; }

    internal abstract Fin<AbstractParameter> Parameter(Port port);

    internal abstract Fin<object> Read(Solving at, int index, Port port);

    internal abstract Fin<Unit> Write(Solving at, int index, Port port, object? value);

    // --- [KEYS]

    internal static string Keyed(IDocumentObject parameter) => parameter.CustomValues.Get(KeyName, "");

    internal static Option<(IParameter Parameter, int Index)> Found(Component owner, Side side, Name key)
        => toSeq(side switch {
            Side.Input => owner.Parameters.Inputs,
            Side.Output => owner.Parameters.Outputs,
        })
            .Map(static (parameter, index) => (Parameter: parameter, Index: index))
            .Find(row => string.Equals(Keyed(row.Parameter), key.ToString(), StringComparison.Ordinal));

    internal static Name Repeated(Name key, int index) => new(string.Create(CultureInfo.InvariantCulture, $"{key}{Repeat}{index}"));

    internal static bool Repeats(IDocumentObject parameter, Name key) => Keyed(parameter).StartsWith(key.ToString() + Repeat, StringComparison.Ordinal);
}

public sealed record Wire<T> : Wire where T : notnull {
    public Option<Func<Port, AbstractParameter>> Source { get; init; }
    public Seq<Preset<T>> Presets { get; init; }

    internal Option<Wire> Carrier { get; init; }
    internal Func<Solving, object, Fin<T>> Decode { get; init; } = static (_, held) => Conversions.Cast<T>(held);
    internal Func<Solving, T, Fin<object>> Encode { get; init; } = static (_, value) => value;

    internal override Type Item => typeof(T);

    public Wire<TValue> Map<TValue>(Func<Solving, T, Fin<TValue>> read, Func<Solving, TValue, Fin<T>> write) where TValue : notnull
        => new() {
            Carrier = Some<Wire>(this),
            Decode = (at, held) => Decode(at, held).Bind(value => read(at, value)),
            Encode = (at, value) => write(at, value).Bind(written => Encode(at, written)),
        };

    // --- [PARAMETERS]

    internal override Fin<AbstractParameter> Parameter(Port port)
        => Carrier.Map(carrier => carrier.Parameter(port)).IfNone(() => Made(port)).Map(parameter => Configured(parameter, port));

    private Fin<AbstractParameter> Made(Port port)
        => (Source.Map(source => Try.lift(() => source(port)).Run())
            || TypeDefinition.Declared(typeof(T)).Map(declared => declared.Constructed(port.Nomen, port.Access))
            || Conversions.Present(ObjectProxies.StandardParameterIoId(typeof(T))).Map(id =>
                from type in Conversions.Required(GrasshopperIO.IO.ResolveType(id), subject: id)
                from made in Try.lift(() => Activator.CreateInstance(type, port.Nomen, port.Access)).Run()
                from parameter in Conversions.Cast<AbstractParameter>(made, type)
                select parameter))
            .IfNone(() => Fault.Of(RhinoReason.Missing, (port.Key, typeof(T))));

    private AbstractParameter Configured(AbstractParameter parameter, Port port) {
        parameter.FallbackName = port.Code;
        parameter.Requirement = port.Requirement;
        parameter.AccessVariability = port.Variability;
        parameter.Modifiers = port.Modifiers;
        parameter.HardMetaData = port.HardMeta;
        parameter.SoftMetaData = port.SoftMeta;
        port.Colour.Iter(colour => parameter.ColourOverride = colour);
        port.Expression.Iter(text => (parameter.ExpressionText, parameter.ExpressionEnabled) = (text, true));
        parameter.CustomValues.Set(KeyName, port.Key.ToString());
        (port.Placement switch {
            Placement.Optional { Icon: var icon } => icon,
            Placement.Wired or Placement.Panel or Placement.Pinned or Placement.Repeated or Placement.Viewport => None,
        }).Iter(icon => parameter.CustomValues.Set(Grasshopper2.Components.ModularComponent.__Icon, icon));
        Optional(parameter as IParameter<T>).Iter(typed => {
            Presets.Iter(preset => typed.Presets.Add(preset));
            port.Fallback.Bind(static held => held is T value ? Some(value) : None).Iter(value => typed.PersistentData = Garden.TreeFromList([value], [], []));
        });
        return parameter;
    }

    // --- [VALUES]

    internal override Fin<object> Read(Solving at, int index, Port port)
        => port.Access switch {
            Access.Item => at.Access.GetIPear(index, out IPear pear) && pear is not null
                ? Decoded(at, pear).Map(static object (held) => held)
                : Fault.Of(RhinoReason.Missing, at.Access.NameIn(index)),
            Access.Twig => at.Access.GetITwig(index, out ITwig twig) && twig is not null
                ? toSeq(twig.Pears).Traverse(pear => Optional(pear).Traverse(held => Decoded(at, held)).As()).As()
                    .Map(static object (pears) => Garden.TwigFromList(pears.Map(static pear => pear.Map(static held => held.Item).ValueUnsafe()), pears.Map(static pear => pear.Map(static held => held.Meta).IfNone(MetaData.Empty)), pears.Map(static pear => pear.IsNone)))
                : Garden.TwigEmpty<T>(),
            Access.Tree => at.Access.GetITree(index, out ITree tree) && tree is not null
                ? Try.lift(() => (object)tree.ConvertPears(pear => Decoded(at, pear).ThrowIfFail(), nullReplacement: null, at.Token)).Run()
                : Garden.TreeEmpty<T>(),
        };

    internal override Fin<Unit> Write(Solving at, int index, Port port, object? value)
        => value switch {
            null => unit,
            Pear<T> pear => Encode(at, pear.Item).Map(item => fun(() => at.Access.SetPear(index, Garden.IPear(item, pear.Meta)))()),
            T item => Encode(at, item).Map(encoded => fun(() => at.Access.SetItem(index, encoded))()),
            Twig<T> twig => toSeq(twig.Pears)
                .Traverse(pear => Optional(pear).Traverse(held => Encode(at, held.Item).Map(item => (Item: item, held.Meta))).As())
                .As()
                .Map(static pears => Garden.ITwigFromList(
                    pears.Map(static pear => pear.Map(static held => held.Item).ValueUnsafe()),
                    pears.Map(static pear => pear.Map(static held => held.Meta).IfNone(MetaData.Empty)),
                    pears.Map(static pear => pear.IsNone)))
                .Map(made => fun(() => at.Access.SetTwig(index, made))()),
            Tree<T> tree => Try.lift(() => tree.ConvertPears(pear => Garden.IPear(Encode(at, pear.Item).ThrowIfFail(), pear.Meta), nullReplacement: null, at.Token)).Run()
                .Map(converted => fun(() => at.Access.SetTree(index, converted))()),
            Seq<Option<T>> held => held
                .Traverse(item => item.Traverse(present => Encode(at, present)).As())
                .As()
                .Map(items => Garden.ITwigFromList(items.Map(static item => item.ValueUnsafe()), held.Map(static _ => MetaData.Empty), held.Map(static item => item.IsNone)))
                .Map(made => fun(() => at.Access.SetTwig(index, made))()),
            Seq<T> items => items
                .Traverse(item => Encode(at, item))
                .As()
                .Map(encoded => fun(() => at.Access.SetTwig(index, Garden.ITwigFromList(encoded, [], [])))()),
            var other => Fault.Of(RhinoReason.Mismatched, (port.Key, other.GetType(), typeof(T))),
        };

    private Fin<Pear<T>> Decoded(Solving at, IPear pear) => Decode(at, pear.Item).Map(item => Garden.Pear(item, pear.Meta));
}
