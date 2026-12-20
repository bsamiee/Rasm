using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters;
using Grasshopper2.Undo;
using GrasshopperIO;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Ports;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed class ParameterLayout {
    private readonly HashMap<(Side Side, Name Key), int> _indices;
    private readonly HashMap<Name, Seq<int>> _series;

    internal Seq<IParameter> Inputs { get; }
    internal Seq<IParameter> Outputs { get; }
    internal HashMap<int, Port> Results { get; }

    internal ParameterLayout(Component owner, PortSet ports) {
        Inputs = [.. owner.Parameters.Inputs];
        Outputs = [.. owner.Parameters.Outputs];
        Seq<(Name Key, int Index)> inputs = Inputs.Map(static (parameter, index) => (Wire.Keyed(parameter), index)).Strict();
        _indices = toHashMap(inputs.Map<((Side, Name), int)>(static row => ((Side.Input, row.Key), row.Index))
            + Outputs.Map<((Side, Name), int)>(static (parameter, index) => ((Side.Output, Wire.Keyed(parameter)), index)));
        _series = ports.Variable
            ? toHashMap(toSeq(inputs.Where(static row => row.Key.IsIndexed).GroupBy(static row => row.Key.Label, StringComparer.Ordinal))
                .Map(static group => (new Name(group.Key), toSeq(group.Select(static row => row.Index)).Strict())))
            : [];
        Results = toHashMap(ports.Outputs.Choose(port => _indices.Find((Side.Output, port.Key)).Map(index => (index, port))));
    }

    internal Fin<int> Located(Port port, Side side) => _indices.Find((side, port.Key)).ToFin(Fault.Of(RhinoReason.Missing, (port.Key, side)));

    internal Seq<int> Repeated(Name key) => _series.Find(key).IfNone([]);

    private const string ShownKey = "Port.Shown";

    // --- [CREATION]

    internal static Fin<AbstractParameter> Created(Port port)
        => from initial in port.Wire.Initial(port)
           from parameter in port.Wire.Create(port)
           from configured in Try.lift(() => {
               parameter.OverrideAccess(port.Access, expire: false);
               Describe(port, parameter);
               parameter.Modifiers = port.Modifiers;
               parameter.HardMetaData = port.HardMeta;
               parameter.SoftMetaData = port.SoftMeta;
               port.Colour.Iter(colour => parameter.ColourOverride = colour);
               port.Expression.Iter(text => (parameter.ExpressionText, parameter.ExpressionEnabled) = (text, true));
               initial.Iter(tree => parameter.PersistentDataWeak = tree);
           }).Run()
           select parameter;

    internal static Unit Added(Component owner, Seq<Port> ports, Action<IParameter> add)
        => ports.Bind(static port => port.Placement is Placement.Repeated repeat
                ? toSeq(Enumerable.Range(0, repeat.Minimum)).Map(port.RepeatedItem)
                : Seq(port))
            .Iter(port => Created(port).Match(
                Succ: parameter => fun(add)(parameter),
                Fail: error => Session.Failed(Fault.Of(RhinoReason.Declined, (owner.Nomen.Name, port.Key), inner: error))));

    // --- [RESTORATION]

    internal static Unit Matched(Component owner, PortSet ports)
        => Seq(
                Fitted(ports.Parameters, toSeq(owner.Parameters.Inputs).Strict(),
                    (parameter, index) => owner.Parameters.AddInput(parameter, index, ActionList.Empty),
                    parameter => owner.Parameters.RemoveInput(parameter, ActionList.Empty), owner.Parameters.IndexOfInput,
                    resize: owner is not ModularComponent { ModularInputs: not null }),
                Fitted(ports.Outputs, toSeq(owner.Parameters.Outputs).Strict(),
                    (parameter, index) => owner.Parameters.AddOutput(parameter, index, ActionList.Empty),
                    parameter => owner.Parameters.RemoveOutput(parameter, ActionList.Empty), owner.Parameters.IndexOfOutput,
                    resize: owner is not ModularComponent { ModularOutputs: not null }))
            .Iter(static fit => ignore(Session.Run(fit)));

    private static IO<Unit> Fitted(Seq<Port> ports, Seq<IParameter> held, Action<IParameter, int> add, Action<IParameter> remove, Func<IParameter, int> locate, bool resize)
        => from plan in IO.lift(() => Planned(ports, held, resize))
           from removed in IO.lift(() => (resize ? held.Filter(parameter => !plan.Used.Contains(parameter.InstanceId)) : []).Iter(remove))
           from placed in plan.Rows.FoldM(0, (next, row) => IO.lift(() => {
               bool retained = plan.Used.Contains(row.Parameter.InstanceId);
               _ = Conversions.Present(retained, row.Parameter).Iter(parameter => Describe(row.Port, parameter));
               return retained ? locate(row.Parameter) + 1 : fun(add)(row.Parameter, next).Return(next + 1);
           }))
           select unit;

    private static Fin<(HashSet<Guid> Used, Seq<(Port Port, IParameter Parameter)> Rows)> Planned(Seq<Port> ports, Seq<IParameter> held, bool resize) {
        Seq<(IParameter Parameter, Name Key)> existing = held.Map(static parameter => (parameter, Wire.Keyed(parameter))).Strict();
        ILookup<Name, (IParameter Parameter, Name Key)> keys = existing.ToLookup(static row => row.Key);
        ILookup<string, (IParameter Parameter, Name Key)> names = existing.ToLookup(static row => row.Parameter.Nomen.Name, StringComparer.Ordinal);
        ILookup<string, (IParameter Parameter, Name Key)> indexed = existing.Where(static row => row.Key.IsIndexed)
            .ToLookup(static row => row.Key.Label, StringComparer.Ordinal);
        FrozenSet<Name> current = ports.Select(static port => port.Key).ToFrozenSet();

        Seq<(Port Port, Option<IParameter> Match)> Candidates(Port port, HashSet<Guid> used) {
            bool Free((IParameter Parameter, Name Key) row) => !used.Contains(row.Parameter.InstanceId)
                && (row.Key == port.Key || !current.Contains(row.Key)) && port.Wire.Fits(row.Parameter);

            Seq<Name> aliases = port.Key.Cons(port.Formerly);
            return port.Placement is Placement.Repeated repeat
                ? Repeated(port, repeat, toSeq(aliases.SelectMany(name => indexed[name.Label]).Where(Free).DistinctBy(static row => row.Key.Index)).Strict())
                : [(port, Optional(aliases.SelectMany(name => keys[name])
                    .Concat(names[port.Nomen.Name].Where(static row => row.Key == Name.Empty)).FirstOrDefault(Free).Parameter))];
        }

        (HashSet<Guid> Used, Seq<(Port Port, Option<IParameter> Match)> Rows) plan = ports.Fold(
            (Used: HashSet<Guid>(), Rows: Seq<(Port Port, Option<IParameter> Match)>()), (state, port) => {
                Seq<(Port Port, Option<IParameter> Match)> rows = Candidates(port, state.Used);
                return (rows.Choose(static row => row.Match).Fold(state.Used, static (ids, parameter) => ids.Add(parameter.InstanceId)), state.Rows + rows);
            });
        return plan.Rows.Filter(row => resize || row.Match.IsSome)
            .Traverse(row => row.Match.Match(Some: static parameter => Fin.Succ(parameter), None: () => Created(row.Port).Map<IParameter>(static created => created))
                .Map(parameter => (row.Port, parameter))).As().Map(rows => (plan.Used, rows));
    }

    private static void Describe(Port port, IParameter parameter) {
        parameter.ModifyNameAndInfo(port.Nomen.Name, port.Nomen.Info);
        parameter.FallbackName = port.Code;
        parameter.Requirement = port.Requirement;
        parameter.AccessVariability = port.Variability;
        parameter.CustomValues.Set(Wire.KeyName, port.Key.ToString());
        _ = port.Placement switch {
            Placement.Optional option => fun(() => {
                parameter.CustomValues.Set(ModularComponent.__Optional, true);
                parameter.CustomValues.Set(ModularComponent.__HideByDefault, option.Hidden);
                parameter.CustomValues.Set(ModularComponent.__Category, option.Category);
                parameter.CustomValues.Set(ModularComponent.__Colour, option.Colour.IfNone(OpenColor.Gray6));
                option.Icon.Iter(icon => parameter.CustomValues.Set(ModularComponent.__Icon, icon));
            })(),
            _ when ModularList.IsOptional(parameter) => fun(() => parameter.CustomValues.Set(ModularComponent.__Optional, false))(),
            _ => unit,
        };
        _ = Optional(parameter as AbstractParameter).Filter(_ => port.Variability is AccessVariability.None)
            .Iter(typed => typed.OverrideAccess(port.Access, expire: false));
    }

    private static Seq<(Port, Option<IParameter>)> Repeated(Port port, Placement.Repeated repeat, Seq<(IParameter Parameter, Name Key)> existing) {
        FrozenSet<int> keys = existing.Select(static row => row.Key.Index).ToFrozenSet();
        int missing = Math.Max(0, repeat.Minimum - existing.Count);
        return existing.Map(row => (port.RepeatedItem(row.Key.Index), Optional(row.Parameter)))
            + toSeq(Enumerable.Range(0, keys.Count + missing)).Filter(index => !keys.Contains(index)).Take(missing)
                .Map(index => (port.RepeatedItem(index), Option<IParameter>.None));
    }

    // --- [VISIBILITY]

    internal static Unit Remembered(ModularComponent owner) => Seq(owner.ModularInputs, owner.ModularOutputs).Iter(static list => {
        _ = toSeq(list.OptionalParameters).Iter(parameter => {
            int index = list.IndexOf(parameter);
            _ = Toggled(list, index, parameter.CustomValues.Get(ShownKey, list.IsVisible(index)), null);
        });
        list.Shown += static (_, args) => args.Parameter.CustomValues.Set(ShownKey, value: true);
        list.Hidden += static (_, args) => args.Parameter.CustomValues.Set(ShownKey, value: false);
    });

    internal static Unit Toggled(ModularList list, int index, bool shown, ActionList? undo)
        => shown ? fun(() => list.Show(index, undo))() : fun(() => list.Hide(index, undo))();
}
