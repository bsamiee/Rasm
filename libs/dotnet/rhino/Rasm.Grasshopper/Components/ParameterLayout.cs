using System.Collections.Generic;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Undo;
using GrasshopperIO;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ParameterLayout {
    private const string ShownKey = "Port.Shown";

    private static readonly Name s_identifier = new("__ioid");
    private static readonly Name s_version = new("Plugin.Version");

    private readonly HashMap<(Side Side, Name Key), int> _indices;
    private readonly HashMap<Name, Seq<int>> _series;

    internal Seq<IParameter> Inputs { get; }
    internal Seq<IParameter> Outputs { get; }
    internal HashMap<int, Port> Results { get; }
    internal Seq<(Port Port, Placement.Repeated Repeat, Seq<int> Items, int Start)> Groups { get; }

    internal ParameterLayout(Component owner, PortSet ports) {
        Inputs = [.. owner.Parameters.Inputs];
        Outputs = [.. owner.Parameters.Outputs];
        Seq<(Name Key, int Index)> inputs = Inputs.Map(static (parameter, index) => (PortCodec.Keyed(parameter), index)).Strict();
        _indices = toHashMap(inputs.Map<((Side, Name), int)>(static row => ((Side.Input, row.Key), row.Index))
            + Outputs.Map<((Side, Name), int)>(static (parameter, index) => ((Side.Output, PortCodec.Keyed(parameter)), index)));
        _series = ports.Variable
            ? toHashMap(toSeq(inputs.Where(static row => row.Key.IsIndexed).GroupBy(static row => row.Key.Label, StringComparer.Ordinal))
                .Map(static group => (new Name(group.Key), toSeq(group.Select(static row => row.Index)).Strict())))
            : [];
        Groups = ports.Variable
            ? ports.Parameters.Offsets(0, (start, port) => start + (port.Placement is Placement.Repeated ? Repeated(port.Key).Count : 1),
                (port, start) => port.Placement is Placement.Repeated repeat ? Some((port, repeat, Repeated(port.Key), start)) : None).Somes().Strict()
            : [];
        Results = toHashMap(ports.Outputs.Choose(port => _indices.Find((Side.Output, port.Key)).Map(index => (index, port))));
    }

    // --- [LOOKUP]

    internal Fin<int> Located(Port port, Side side) => _indices.Find((side, port.Key)).ToFin(Fault.Of(RhinoReason.Missing, (port.Key, side)));
    internal Seq<int> Repeated(Name key) => _series.Find(key).IfNone([]);
    internal Seq<int> Inlets(Port port) => port.Placement is Placement.Repeated ? Repeated(port.Key) : _indices.Find((Side.Input, port.Key)).ToSeq();

    internal Seq<IParameter> Attached(Port port, Side side)
        => side is Side.Input ? Inlets(port).Map(index => Inputs[index]) : _indices.Find((side, port.Key)).Map(index => Outputs[index]).ToSeq();

    // --- [CREATION]

    internal static Fin<AbstractParameter> Created(Port port)
        => from initial in port.Codec.Initial(port)
           from parameter in port.Codec.Create(port)
           from configured in Try.lift(() => {
               parameter.Modifiers = port.Modifiers;
               parameter.HardMetaData = port.HardMeta;
               parameter.SoftMetaData = port.SoftMeta;
               port.Colour.Iter(colour => parameter.ColourOverride = colour);
               port.Expression.Iter(text => (parameter.ExpressionText, parameter.ExpressionEnabled) = (text, true));
               port.Settings.Iter(write => write(parameter));
               initial.Iter(tree => parameter.PersistentDataWeak = tree);
           }).Run()
           select parameter;

    internal static Unit Added(Component owner, Seq<Port> ports, Action<IParameter> add)
        => ports.Bind(static port => port.Placement is Placement.Repeated repeat
                ? toSeq(Enumerable.Range(0, repeat.Minimum)).Map(port.RepeatedItem)
                : Seq(port))
            .Iter(port => ignore(Created(port).Match(
                Succ: parameter => fun(add)(parameter),
                Fail: error => Session.Failed(Fault.Of(RhinoReason.Declined, (owner.Nomen.Name, port.Key), inner: error)))));

    // --- [RESTORATION]

    internal static IReader Readable(IReader archive, Version? version) {
        return archive is GrasshopperIO.DataBase.Node stored && !Unknown(stored).IsEmpty
            && !(stored.HasItem(s_version) && stored.Version(s_version) > version) ? Generic(stored) : archive;

        static Seq<GrasshopperIO.DataBase.Node> Unknown(GrasshopperIO.DataBase.Node component)
            => from side in Seq("in", "out")
               from parameters in Optional(component.FindNode(nameof(Component.Parameters))?.FindNode(side)).ToSeq()
               from parameter in toSeq(parameters.Nodes)
               where parameter.FindItem(s_identifier) is { Type: GrasshopperIO.DataBase.DataType.Guid128, GetGuid: var id } && GrasshopperIO.IO.ResolveType(id) is null
               select parameter;

        static GrasshopperIO.DataBase.Node Generic(GrasshopperIO.DataBase.Node component) {
            GrasshopperIO.DataBase.Node copy = StoredForm.Copy(component);
            Guid id = typeof(GenericParameter).GetIoId();
            _ = Unknown(copy).Iter(parameter => parameter.ReplaceItem(new(s_identifier, id)));
            return copy;
        }
    }

    internal static Unit Stamped(IWriter archive, Version? version) => Optional(version).Iter(value => archive.Version(s_version, value));

    internal static Unit Matched(Component owner, PortSet ports) {
        ComponentParameters parameters = owner.Parameters;
        return Seq(
                Fitted(owner, ports.Parameters, parameters.Inputs, parameters.AddInput, parameters.RemoveInput, parameters.SortInputs),
                Fitted(owner, ports.Outputs, parameters.Outputs, parameters.AddOutput, parameters.RemoveOutput, parameters.SortOutputs))
            .Traverse(identity).As().Bind(actions => Try.lift(() => actions.Iter(static apply => apply())).Run())
            .IfFail(static error => Session.Failed(error));
    }

    private static Fin<System.Action> Fitted(Component owner, Seq<Port> ports, IEnumerable<IParameter> parameters,
        Action<IParameter, ActionList> add, Action<IParameter, ActionList> remove, Action<int[]> sort) {
        bool restoring = owner.Pins is null;
        Seq<(IParameter Parameter, Name Key)> existing = toSeq(parameters).Map(static parameter => (parameter, PortCodec.Keyed(parameter))).Strict();
        if (!restoring && ports.Count == existing.Count && ports.Zip(existing).ForAll(static row =>
                row.First.Key == row.Second.Key && row.First.Codec.Fits(row.Second.Parameter)))
            return Fin.Succ<System.Action>(() => ports.AsIterable().Iter((port, index) => Describe(port, existing[index].Parameter)));
        ILookup<Name, (IParameter Parameter, Name Key)> keys = existing.ToLookup(static row => row.Key);
        ILookup<string, (IParameter Parameter, Name Key)> names = keys[Name.Empty].ToLookup(static row => row.Parameter.Nomen.Name, StringComparer.Ordinal);
        ILookup<string, (IParameter Parameter, Name Key)> indexed = existing.Where(static row => row.Key.IsIndexed)
            .ToLookup(static row => row.Key.Label, StringComparer.Ordinal);
        FrozenSet<Name> current = ports.Select(static port => port.Key).ToFrozenSet();

        Seq<(Port Port, Option<IParameter> Match)> Candidates(Port port, LanguageExt.HashSet<Guid> used) {
            bool Free((IParameter Parameter, Name Key) row) => !used.Contains(row.Parameter.InstanceId)
                && (row.Key == port.Key || !current.Contains(row.Key));

            Seq<Name> aliases = port.Key.Cons(port.Formerly);
            return port.Placement is Placement.Repeated repeat
                ? Repeated(port, repeat, toSeq(aliases.SelectMany(name => indexed[name.Label]).Where(Free).DistinctBy(static row => row.Key.Index)).Strict())
                : [(port, Optional(aliases.SelectMany(name => keys[name]).Concat(names[port.Nomen.Name])
                    .Where(Free).OrderByDescending(row => port.Codec.Fits(row.Parameter)).FirstOrDefault().Parameter))];
        }

        (_, Seq<(Port Port, Option<IParameter> Match)> matched) = ports.Fold(
            (Used: HashSet<Guid>(), Rows: Seq<(Port Port, Option<IParameter> Match)>()), (state, port) => {
                Seq<(Port Port, Option<IParameter> Match)> rows = Candidates(port, state.Used);
                return (rows.Choose(static row => row.Match).Fold(state.Used, static (ids, parameter) => ids.Add(parameter.InstanceId)), state.Rows + rows);
            });
        Seq<(Port Port, Option<IParameter> Former, Option<IParameter> Kept)> resolved = matched
            .Map(static row => (row.Port, row.Match, row.Match.Filter(row.Port.Codec.Fits))).Strict();
        return owner is ModularComponent { ModularInputs: not null }
            ? Fin.Succ<System.Action>(() => resolved.Iter(static row => row.Kept.Iter(parameter => Describe(row.Port, parameter))))
            : resolved.Traverse(row => row.Kept.Match(
                    Some: static parameter => Fin.Succ(parameter),
                    None: () => Created(row.Port).Bind(created => Try.lift(() => row.Former.Map<IParameter>(former => Replacing(former, created)).IfNone(created)).Run()))
                .Map(parameter => (row.Port, Parameter: parameter, Keep: row.Kept.IsSome))).As()
                .Map<System.Action>(rows => () => {
                    Dictionary<Guid, (bool Keep, int Index)> order = rows.Map(static (row, index) => (row.Parameter.InstanceId, row.Keep, Index: index))
                        .ToDictionary(static entry => entry.InstanceId, static entry => (entry.Keep, entry.Index));
                    _ = existing.Filter(row => !order.GetValueOrDefault(row.Parameter.InstanceId).Keep).Iter(row => remove(row.Parameter, ActionList.Empty));
                    _ = rows.Iter(row => {
                        _ = row.Keep ? unit : fun(() => add(row.Parameter, ActionList.Empty))();
                        Describe(row.Port, row.Parameter);
                        _ = restoring && row.Keep ? Renewed(row.Port, row.Parameter) : unit;
                    });
                    sort([.. parameters.Select(parameter => order[parameter.InstanceId].Index)]);
                });
    }

    private static AbstractParameter Replacing(IParameter former, AbstractParameter created) {
        AbstractParameter.SiphonProperties(former, created, StateAspects.Name | StateAspects.Display | StateAspects.Modifiers | StateAspects.Expression
            | (former.PersistentDataWeak.PathCount > 0 ? StateAspects.Data : StateAspects.None));
        (created.HardMetaData, created.SoftMetaData, created.Activity) = (former.HardMetaData, former.SoftMetaData, former.Activity);
        _ = (former.AccessVariability, created.AccessVariability, former.Access) switch {
            (AccessVariability.None, _, _) or (_, AccessVariability.None, _) or (_, AccessVariability.ItemsAndTwigs, Access.Tree)
                or (_, AccessVariability.ItemsAndTrees, Access.Twig) or (_, AccessVariability.TwigsAndTrees, Access.Item) => unit,
            (_, _, var chosen) => fun(() => created.OverrideAccess(chosen, expire: false))(),
        };
        _ = Optional(created as IDeclaredParameter).Map(static declared => toSeq(declared.ValueNames)).IfNone([]).Add(ModularComponent.__HiddenWires)
            .Filter(former.CustomValues.IsDefined).Iter(name => created.CustomValues.Set(name, value: false));
        created.CustomValues.Transfer(former.CustomValues, "*");
        _ = ModularList.IsOptional(created) && !ModularList.IsOptional(former) ? fun(() => created.CustomValues.Set(ShownKey, value: true))() : unit;
        created.InstanceId = former.InstanceId;
        _ = created.Inputs.Mimic(former.Inputs);
        _ = created.Outputs.Mimic(former.Outputs);
        return created;
    }

    internal static void Describe(Port port, IParameter parameter, bool created = false) {
        parameter.ModifyNameAndInfo(port.Nomen.Name, parameter.Kind is Kind.Output ? port.Nomen.Info : port.Explained);
        parameter.FallbackName = port.Code;
        parameter.Requirement = port.Requirement;
        Access access = parameter.Access;
        parameter.AccessVariability = port.Variability;
        parameter.CustomValues.Set(PortCodec.KeyName, port.Key.ToString());
        _ = port.Placement switch {
            Placement.Optional option => Modularity(parameter.CustomValues, option, created),
            _ when ModularList.IsOptional(parameter) => Seq(ShownKey, ModularComponent.__Optional, ModularComponent.__HideByDefault,
                ModularComponent.__Category, ModularComponent.__Colour, ModularComponent.__Icon).Iter(parameter.CustomValues.Delete),
            Placement.Wired or Placement.Panel or Placement.Pinned or Placement.Repeated or Placement.Viewport => unit,
        };
        _ = Optional(parameter as AbstractParameter).Filter(typed => created || typed.Access != access || port.Variability is AccessVariability.None)
            .Iter(typed => typed.OverrideAccess(port.Access, expire: false));
    }

    private static Unit Renewed(Port port, IParameter parameter)
        => Created(port).Match(
            Succ: created => {
                _ = (port.Codec.Storage, parameter, created, parameter.PresetsWeak, created.PresetsWeak) switch {
                    (PortCodec<int> { Indexed: true }, IParameter<int> held, IParameter<int> current, _, _) => Restored(held, current.Presets),
                    (_, _, _, { } held, { } current) when held.GetType() == current.GetType() => fun(held.Clear)().Return(ignore(held.TryCopyFrom(current))),
                    _ => unit,
                };
                return (parameter, created) switch {
                    (NumberParameter held, NumberParameter current) => ignore(held.Hint = current.Hint),
                    (IntegerParameter held, IntegerParameter current) => ignore((held.Hint, held.IsIndex) = (current.Hint, current.IsIndex)),
                    (FieldParameter held, FieldParameter current) => ignore(held.Hint = current.Hint),
                    _ => unit,
                };
            },
            Fail: static error => Session.Failed(error));

    private static Unit Restored(IParameter<int> parameter, Presets<int> choices) {
        Presets<int> presets = parameter.Presets;
        return presets.Count == choices.Count && Enumerable.Range(0, presets.Count).All(index => Same(presets[index], choices[index])) ? unit : Update();

        static bool Same(Preset<int> prior, Preset<int> current)
            => (prior.Name, prior.Category, prior.Info, prior.Tint, prior.Value) == (current.Name, current.Category, current.Info, current.Tint, current.Value);

        Unit Update() {
            FrozenDictionary<string, int> indices = choices.AllPresets.ToFrozenDictionary(static preset => preset.Name, static preset => preset.Value, StringComparer.Ordinal);
            Tree<int> selected = parameter.PersistentData.ModifyItems(replaceItem: value =>
                presets.FindByValue(value) is { } prior ? indices.GetValueOrDefault(prior.Name, -1) : value, token: CancellationToken.None);
            presets.Clear();
            _ = presets.TryCopyFrom(choices);
            parameter.PersistentData = selected;
            return unit;
        }
    }

    private static Unit Modularity(KeyedValues values, Placement.Optional option, bool created) {
        values.Set(ShownKey, values.Get(ShownKey, (!created && !values.Get(ModularComponent.__Optional, @default: false)) || !values.Get(ModularComponent.__HideByDefault, option.Hidden)));
        values.Set(ModularComponent.__Optional, value: true);
        values.Set(ModularComponent.__HideByDefault, option.Hidden);
        values.Set(ModularComponent.__Category, option.Category);
        values.Set(ModularComponent.__Colour, option.Colour.IfNone(OpenColor.Gray6));
        return option.Icon.Match(Some: icon => fun(() => values.Set(ModularComponent.__Icon, icon))(), None: () => fun(() => { values.Delete(ModularComponent.__Icon); })());
    }

    private static Seq<(Port, Option<IParameter>)> Repeated(Port port, Placement.Repeated repeat, Seq<(IParameter Parameter, Name Key)> existing) {
        int missing = Math.Max(0, repeat.Minimum - existing.Count);
        return existing.Map(row => (port.RepeatedItem(row.Key.Index), Optional(row.Parameter)))
            .Concat(Vacancies(port, existing.Map(static row => row.Key.Index), missing).Map(static item => (item, Option<IParameter>.None)));
    }

    internal static Seq<Port> Vacancies(Port port, Seq<int> indices, int count)
        => toSeq(Enumerable.Range(0, indices.Count + count).Except(indices).Take(count)).Map(port.RepeatedItem);

    // --- [VISIBILITY]

    internal static Unit Remembered(ModularComponent owner) => Seq(owner.ModularInputs, owner.ModularOutputs).Iter(static list => {
        _ = toSeq(list.AllParameters.Index()).Iter(row => ignore(Toggled(list, row.Index,
            !ModularList.IsOptional(row.Item) || row.Item.CustomValues.Get(ShownKey, list.IsVisible(row.Index)), undo: null)));
        list.Shown += static (_, args) => args.Parameter.CustomValues.Set(ShownKey, value: true);
        list.Hidden += static (_, args) => args.Parameter.CustomValues.Set(ShownKey, value: false);
    });

    internal static Unit Toggled(ModularList list, int index, bool shown, ActionList? undo)
        => shown ? fun(() => list.Show(index, undo))() : fun(() => list.Hide(index, undo))();
}
