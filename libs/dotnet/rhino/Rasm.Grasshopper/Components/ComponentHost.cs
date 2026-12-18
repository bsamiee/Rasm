using System.Collections.Generic;
using Grasshopper2.Animation;
using Grasshopper2.Bake;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.Undo;
using GrasshopperIO;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Ports;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IDeclaredHost : IAnimatableObject, IStateHost {
    public ComponentHost Host { get; }
    public PortSet Ports => Host.Ports;

    Fin<StateSource<TState>> IStateHost.State<TState>() => Host.State<TState>();

    bool IAnimatableObject.CanAnimate => Host.Animates;

    long IAnimatableObject.SuggestedFrameCount(IObjectState start, IObjectState end) => Host.Frames(start, end);

    IObjectState IAnimatableObject.GetCurrentState(out IObjectState lowest, out IObjectState highest) => Host.Current(out lowest, out highest);

    IObjectState IAnimatableObject.Animate(IObjectState start, IObjectState end, long currentFrame, long totalFrames) => Host.Posed(start, end, currentFrame, totalFrames);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ModularHost<TDefinition> : ModularComponent, ICustomIoId, IPinCushion, IBakeAware, IDeclaredHost
    where TDefinition : IDefined<ObjectDefinition> {
    private static readonly ComponentDefinition s_definition = (ComponentDefinition)TDefinition.Definition;
    private static readonly PortSet s_ports = s_definition.Layout.ThrowIfFail();
    public ComponentHost Host { get; }

    public ModularHost() : base(s_definition.Named(typeof(TDefinition))) => Host = new ComponentHost(this, s_definition, s_ports).Initialized().Shown(this);

    public ModularHost(IReader reader) : base(reader) => Host = new ComponentHost(this, s_definition, s_ports).Shown(this);

    public Guid CustomIoId => s_definition.Id;

    public IEnumerable<Guid> SupportedPins => s_ports.Pins;

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TDefinition), () => base.IconInternal);

    protected override IAttributes CreateAttributes()
        => (s_definition.Body || ViewportWidget.Body(s_ports.Inputs)).Map(body => (IAttributes)new BodyAttributes(base.CreateAttributes(), body)).IfNone(base.CreateAttributes);

    protected override void AddInputs(ModularInputAdder inputs) => _ = ComponentHost.Added(this, s_ports.Parameters, ComponentHost.Inputs(inputs));

    protected override void AddOutputs(ModularOutputAdder outputs) => _ = ComponentHost.Added(this, s_ports.Outputs, ComponentHost.Outputs(outputs));

    public override void VariableParameterMaintenance() => _ = ComponentHost.Matched(this, s_ports);

    protected override void Process(IDataAccess access) => _ = Host.Ran(access);

    protected override void Process(IDataAccess[] iterations, CancellationToken token) => _ = Host.Ran(iterations, base.Process, token);

    protected override void BeforeProcess(Solution solution) => _ = Host.Collecting(solution);

    protected override void PreProcess(Solution solution) => _ = Host.Starting(solution);

    protected override void PostProcess(Solution solution, FleetingCustomData customData) => Label = Host.Finished(solution, customData);

    protected override ITree PostProcessTree(ITree tree, int index, Solution solution) => Host.Tree(tree, index);

    public override bool DisplayCapable => Host.Displays(base.DisplayCapable);

    public override BoundingBox DisplayBounds() => Host.Bounds(base.DisplayBounds());

    protected override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) => _ = Host.Displayed(result, bag, base.PopulateDisplay, token);

    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode) => Host.Baked(context, mode);

    public override void AppendToInputPanel(InputPanel panel) => _ = Host.Panelled(panel, base.AppendToInputPanel);
}

internal sealed class VariableHost<TDefinition> : Component, ICustomIoId, IPinCushion, IBakeAware, IDeclaredHost
    where TDefinition : IDefined<ObjectDefinition> {
    private static readonly ComponentDefinition s_definition = (ComponentDefinition)TDefinition.Definition;
    private static readonly PortSet s_ports = s_definition.Layout.ThrowIfFail();
    public ComponentHost Host { get; }

    public VariableHost() : base(s_definition.Named(typeof(TDefinition))) => Host = new ComponentHost(this, s_definition, s_ports).Initialized();

    public VariableHost(IReader reader) : base(reader) => Host = new ComponentHost(this, s_definition, s_ports);

    public Guid CustomIoId => s_definition.Id;

    public IEnumerable<Guid> SupportedPins => s_ports.Pins;

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TDefinition), () => base.IconInternal);

    protected override IAttributes CreateAttributes()
        => (s_definition.Body || ViewportWidget.Body(s_ports.Inputs)).Map(body => (IAttributes)new VariableBodyAttributes(this, body)).IfNone(base.CreateAttributes);

    protected override void AddInputs(InputAdder inputs) => _ = ComponentHost.Added(this, s_ports.Parameters, (port, parameter) => fun(() => inputs.Add(parameter, port.Requirement))());

    protected override void AddOutputs(OutputAdder outputs) => _ = ComponentHost.Added(this, s_ports.Outputs, (_, parameter) => fun(() => outputs.Add(parameter))());

    public override bool CanCreateParameter(Side side, int index) => side is Side.Input && Host.Insertion(index).IsSome;

    public override bool CanRemoveParameter(Side side, int index)
        => side is Side.Input && Host.Groups.Exists(group => group.Indices.Count > group.Repeat.Minimum && group.Indices.Exists(at => at == index));

    public override void DoCreateParameter(Side side, int index, ActionList undo)
        => _ = (side switch {
            Side.Input => Host.Insertion(index),
            Side.Output => None,
        })
            .ToFin(Fault.Of(RhinoReason.OutOfRange, (side, index)))
            .Bind(port => port.Wire.Parameter(port))
            .Map(parameter => fun(() => Parameters.AddInput(parameter, index, undo))())
            .IfFail(static error => Session.Failed(error));

    public override void DoRemoveParameter(Side side, int index, ActionList undo)
        => _ = Fault.Unless(CanRemoveParameter(side, index), RhinoReason.OutOfRange, (side, index))
            .Map(_ => fun(() => base.DoRemoveParameter(side, index, undo))()).IfFail(static error => Session.Failed(error));

    public override void VariableParameterMaintenance() => _ = ComponentHost.Matched(this, s_ports);

    protected override void Process(IDataAccess access) => _ = Host.Ran(access);

    protected override void Process(IDataAccess[] iterations, CancellationToken token) => _ = Host.Ran(iterations, base.Process, token);

    protected override void BeforeProcess(Solution solution) => _ = Host.Collecting(solution);

    protected override void PreProcess(Solution solution) => _ = Host.Starting(solution);

    protected override void PostProcess(Solution solution, FleetingCustomData customData) => Label = Host.Finished(solution, customData);

    protected override ITree PostProcessTree(ITree tree, int index, Solution solution) => Host.Tree(tree, index);

    public override bool DisplayCapable => Host.Displays(base.DisplayCapable);

    public override BoundingBox DisplayBounds() => Host.Bounds(base.DisplayBounds());

    protected override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) => _ = Host.Displayed(result, bag, base.PopulateDisplay, token);

    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode) => Host.Baked(context, mode);

    public override void AppendToInputPanel(InputPanel panel) => _ = Host.Panelled(panel, base.AppendToInputPanel);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class ComponentHost {
    private const string ShownKey = "Port.Shown";

    internal Component Owner { get; }
    internal PortSet Ports { get; }
    internal Atom<Seq<string>> Labels { get; } = Atom(Seq<string>());
    internal Atom<HashMap<int, Paths>> OutputPaths { get; } = Atom(HashMap<int, Paths>());
    internal Option<RhinoDoc> Document { get; private set; }
    internal HashMap<(Side Side, Name Key), int> Indices { get; private set; }
    internal HashMap<Name, Seq<int>> Series { get; private set; }
    internal HashMap<string, WidgetInstances> Widgets => _widgets.Value;

    private readonly ComponentDefinition _definition;
    private readonly Lazy<HashMap<string, WidgetInstances>> _widgets;

    internal ComponentHost(Component owner, ComponentDefinition definition, PortSet ports) {
        (Owner, _definition, Ports) = (owner, definition, ports);
        _widgets = new(() => {
            ILookup<string, AbstractParameter> parameters = owner.Parameters.Inputs.OfType<AbstractParameter>()
                .ToLookup(static parameter => Wire.Keyed(parameter), StringComparer.Ordinal);
            return toHashMap(ports.Inputs
                .Choose(static port => port.Placement is Placement.Viewport { Widget: var widget } ? Some((Port: port, Widget: widget)) : None)
                .Map((row, display) => (row.Port.Key.ToString(), row.Widget.Shown(owner, display, parameters))));
        });
        _ = (definition with {
            Attached = held => definition.Attached(held).Bind(_ => toSeq(Widgets.Values).MapM(static widget => widget.Attached)).Map(static _ => unit),
        }).Attach(owner);
    }

    internal ComponentHost Initialized() {
        Owner.Threading = _definition.Threading;
        Owner.IconMode = _definition.IconMode;
        _ = _definition.Mixing.Applied(Owner, key => (Wire.Found(Owner, Side.Input, key) || Wire.Found(Owner, Side.Output, key))
            .Map(static row => row.Parameter.InstanceId).IfNone(Guid.Empty));
        return this;
    }

    // --- [PORTS]

    private static Port Item(Port port, int index) => port with { Key = port.Key.WithIndex(index), Access = Access.Item };

    internal static Func<Port, IParameter, Unit> Inputs(ModularInputAdder inputs)
        => Modular((port, parameter) => inputs.RegularAdder.Add(parameter, port.Requirement),
            (parameter, category, colour) => inputs.Add(parameter, category, colour),
            (parameter, category, colour) => inputs.AddHidden(parameter, category, colour));

    internal static Func<Port, IParameter, Unit> Outputs(ModularOutputAdder outputs) => Modular((_, parameter) => outputs.RegularAdder.Add(parameter), outputs.Add, outputs.AddHidden);

    private static Func<Port, IParameter, Unit> Modular(Action<Port, IParameter> regular, Action<IParameter, string, Eto.Drawing.Color> shown,
        Action<IParameter, string, Eto.Drawing.Color> hidden)
        => (port, parameter) => port.Placement is Placement.Optional option
            ? fun(option.Hidden ? hidden : shown)(parameter, option.Category, option.Colour.IfNone(OpenColor.Gray6))
            : fun(regular)(port, parameter);

    internal static Unit Added(Component owner, Seq<Port> ports, Func<Port, IParameter, Unit> add)
        => ports.Bind(static port => port.Placement is Placement.Repeated repeat
                ? toSeq(Enumerable.Range(0, repeat.Minimum)).Map(index => Item(port, index))
                : Seq(port))
            .Iter(port => ignore(port.Wire.Parameter(port).Map(parameter => add(port, parameter))
                .IfFail(error => Session.Failed(Fault.Of(RhinoReason.Declined, (owner.Nomen.Name, port.Key), inner: error)))));

    internal static Unit Matched(Component owner, PortSet ports) {
        ComponentParameters parameters = owner.Parameters;
        _ = Reconciled(ports.Parameters, toSeq(parameters.Inputs).Strict(),
            owner is ModularComponent ? Inputs(new ModularInputAdder(new InputAdder(owner))) : (_, parameter) => fun(() => parameters.AddInput(parameter, ActionList.Empty))(),
            parameter => parameters.RemoveInput(parameter, ActionList.Empty));
        return Reconciled(ports.Outputs, toSeq(parameters.Outputs).Strict(),
            owner is ModularComponent ? Outputs(new ModularOutputAdder(new OutputAdder(owner))) : (_, parameter) => fun(() => parameters.AddOutput(parameter, ActionList.Empty))(),
            parameter => parameters.RemoveOutput(parameter, ActionList.Empty));
    }

    private static Unit Reconciled(Seq<Port> ports, Seq<IParameter> held, Func<Port, IParameter, Unit> add, Action<IParameter> remove) {
        Seq<(IParameter Parameter, string Key)> existing = held.Map(static parameter => (parameter, Wire.Keyed(parameter))).Strict();
        ILookup<string, IParameter> keys = existing.ToLookup(static row => row.Key, static row => row.Parameter, StringComparer.Ordinal);
        ILookup<string, IParameter> names = held.ToLookup(static parameter => parameter.Nomen.Name, StringComparer.Ordinal);
        Seq<Port> fixedPorts = ports.Filter(static port => port.Placement is not Placement.Repeated).Strict();
        Seq<Port> repeated = ports.Filter(static port => port.Placement is Placement.Repeated).Strict();
        Seq<Guid> retained = existing.Filter(row => row.Key.Length > 0 && repeated.Exists(port => Wire.Repeats(row.Key, port.Key)))
            .Map(static row => row.Parameter.InstanceId).Strict();
        FrozenSet<string> current = fixedPorts.Select(static port => port.Key.ToString()).ToFrozenSet(StringComparer.Ordinal);
        (LanguageExt.HashSet<Guid> used, Seq<(Port Port, Option<IParameter> Match)> matches) = fixedPorts.Fold(
            (Used: toHashSet(retained), Matches: Seq<(Port Port, Option<IParameter> Match)>()),
            (state, port) => {
                string key = port.Key.ToString();
                Option<IParameter> match = Optional(keys[key]
                    .Concat(port.Formerly.SelectMany(former => keys[former.ToString()]))
                    .Concat(names[port.Nomen.Name])
                    .FirstOrDefault(parameter => !state.Used.Contains(parameter.InstanceId)
                        && (string.Equals(Wire.Keyed(parameter), key, StringComparison.Ordinal) || !current.Contains(Wire.Keyed(parameter)))));
                return (match.Fold(state.Used, static (taken, parameter) => taken.Add(parameter.InstanceId)), state.Matches.Add((port, match)));
            });
        _ = matches.Iter(row => ignore(row.Match.Match(
            Some: parameter => {
                parameter.ModifyNameAndInfo(row.Port.Nomen.Name, row.Port.Nomen.Info);
                parameter.FallbackName = row.Port.Code;
                parameter.CustomValues.Set(Wire.KeyName, row.Port.Key.ToString());
                return unit;
            },
            None: () => row.Port.Wire.Parameter(row.Port).Map(parameter => add(row.Port, parameter)).IfFail(static error => Session.Failed(error)))));
        return held.Filter(parameter => !used.Contains(parameter.InstanceId)).Iter(remove);
    }

    internal ComponentHost Shown(ModularComponent owner) {
        _ = Seq(owner.ModularInputs, owner.ModularOutputs).Iter(static list => {
            _ = toSeq(list.OptionalParameters)
                .Map(parameter => (Index: list.IndexOf(parameter), Parameter: parameter))
                .Iter(row => (row.Parameter.CustomValues.Get(ShownKey, list.IsVisible(row.Index)) ? (Action<int, ActionList?>)list.Show : list.Hide)(row.Index, null));
            list.Shown += static (_, args) => args.Parameter.CustomValues.Set(ShownKey, value: true);
            list.Hidden += static (_, args) => args.Parameter.CustomValues.Set(ShownKey, value: false);
        });
        return this;
    }

    private IO<Unit> Revealed
        => Owner switch {
            ModularComponent modular => LanguageExt.IO.lift(() => Chosen(modular)),
            _ => LanguageExt.IO.pure(unit),
        };

    internal Unit Assigned(ActionList actions) => Owner is ModularComponent owner ? Chosen(owner, actions) : unit;

    private Unit Chosen(ModularComponent owner, ActionList? group = null) {
        Seq<(Name Chooser, int Index)> picked = Ports.Inputs
            .Bind(static port => port.Cases.Map(static row => row.Chooser))
            .Distinct()
            .Choose(chooser => Wire.Found(owner, Side.Input, chooser)
                .Filter(static row => row.Parameter.Inputs.Count is 0)
                .Bind(static row => Optional(row.Parameter as IParameter<int>))
                .Bind(static typed => toSeq(typed.PersistentData.NonNullItems).Head)
                .Map(index => (chooser, index)))
            .Strict();
        HashMap<Name, int> choices = toHashMap(picked);
        HashMap<string, Port> options = toHashMap(Ports.Inputs.Filter(static port => !port.Cases.IsEmpty).Map(static port => (port.Key.ToString(), port)));
        ActionList actions = group ?? new();
        _ = toSeq(owner.ModularInputs.OptionalParameters)
            .Choose(parameter => options.Find(Wire.Keyed(parameter))
                .Bind(port => toSeq(port.Cases.GroupBy(static row => row.Chooser))
                    .Traverse(group => choices.Find(group.Key).Map(index => group.Any(held => held.Index == index)))
                    .As())
                .Map(matches => (Index: owner.ModularInputs.IndexOf(parameter), Shown: matches.ForAll(static held => held))))
            .Filter(row => row.Shown != owner.ModularInputs.IsVisible(row.Index))
            .Iter(row => (row.Shown ? (Action<int, ActionList?>)owner.ModularInputs.Show : owner.ModularInputs.Hide)(row.Index, actions));
        return Optional(actions)
            .Filter(held => group is null && held.Count > 0)
            .Map(held => held.ToRecord(new VerbNoun("Choose", string.Join(", ", picked.Choose(row => Ports.Inputs
                .Find(port => port.Key == row.Chooser)
                .Bind(port => port.Wire is Wire<int> { Presets: var presets } ? presets.At(row.Index).Map(static preset => preset.Name) : None))))))
            .Iter(owner.AddUndoRecord);
    }

    // --- [VARIABLE_INPUTS]

    internal Seq<(Port Port, Placement.Repeated Repeat, Seq<int> Indices, int Start)> Groups {
        get {
            Seq<(Name Key, int Index)> inputs = toSeq(Owner.Parameters.Inputs)
                .Map(static (parameter, index) => ((Name)Wire.Keyed(parameter), index)).Strict();
            ILookup<string, int> indices = inputs.Where(static row => row.Key.IsIndexed)
                .ToLookup(static row => row.Key.Label, static row => row.Index, StringComparer.Ordinal);
            Seq<int> starts = toSeq(Ports.Parameters.Map(port => port.Placement is Placement.Repeated ? indices[port.Key.Label].Count() : 1)
                .Scan(0, static (total, count) => total + count));
            return Ports.Parameters.Zip(starts).Choose(row => row.First.Placement is Placement.Repeated repeat
                ? Some((row.First, repeat, toSeq(indices[row.First.Key.Label]).Strict(), row.Second))
                : None).Strict();
        }
    }

    internal Option<Port> Insertion(int index)
        => Groups.Find(group => group.Indices.Count < group.Repeat.Maximum && (group.Indices.IsEmpty
                ? index == group.Start
                : group.Indices.Exists(at => index == at || index == at + 1)))
            .Map(group => {
                FrozenSet<Name> keys = group.Indices.Select(at => (Name)Wire.Keyed(Owner.Parameters.Input(at))).ToFrozenSet();
                return Item(group.Port, Enumerable.Range(0, keys.Count + 1).First(number => !keys.Contains(group.Port.Key.WithIndex(number))));
            });

    // --- [SOLVES]

    internal Unit Ran(IDataAccess access) {
        using EnvIO environment = EnvIO.New(token: access.Solution.Token);
        return Solved(new Solving(this, access, environment));
    }

    internal Unit Ran(IDataAccess[] iterations, Action<IDataAccess[], CancellationToken> process, CancellationToken token)
        => Ports.IsWhole ? Whole(iterations, token) : fun(process)(iterations, token);

    private Unit Whole(IDataAccess[] iterations, CancellationToken token) {
        Unit Gathered() {
            using EnvIO environment = EnvIO.New(token: token);
            Seq<Solving> peers = toSeq(iterations).Filter(static access => access.Index >= 0)
                .Map(access => new Solving(this, access, environment)).Strict();
            return peers.Head.Map(head => Solved(new Solving(this, head.Access, environment) { Iterations = peers })).IfNone(unit);
        }

        return Owner.Threading is ThreadingState.UiSingleThreaded ? Eto.Forms.Application.Instance.Invoke(Gathered) : Gathered();
    }

    private Unit Solved(Solving at)
        => Try.lift(() => Ports.Read(at)).Run().Match(
            Succ: arguments => Ports.Apply(at, arguments).IfFail(error => SolveNotice.Reported(at.Access, error)),
            Fail: error => SolveNotice.Reported(at.Access, error, absent: MessageLevel.Warning));

    // --- [PHASES]

    internal Unit Collecting(Solution solution) => ignore(Session.Run(Revealed.Bind(_ => _definition.Phases.Collecting(solution))));

    internal Unit Starting(Solution solution) {
        Seq<(Name Key, int Index)> inputs = toSeq(Owner.Parameters.Inputs)
            .Map(static (parameter, index) => ((Name)Wire.Keyed(parameter), index)).Strict();
        Indices = toHashMap(inputs.Map<((Side, Name), int)>(static row => ((Side.Input, row.Key), row.Index))
            + toSeq(Owner.Parameters.Outputs).Map<((Side, Name), int)>(static (parameter, index) => ((Side.Output, (Name)Wire.Keyed(parameter)), index)));
        Series = toHashMap(toSeq(inputs.Where(static row => row.Key.IsIndexed).GroupBy(static row => row.Key.Label, StringComparer.Ordinal))
            .Map(static group => (new Name(group.Key), toSeq(group.Select(static row => row.Index)).Strict())));
        Document = Optional(RhinoDoc.ActiveDoc);
        _ = Labels.Swap(static _ => []);
        _ = OutputPaths.Swap(static _ => []);
        return ignore(Session.Run(_definition.Phases.Starting(solution)));
    }

    internal string Finished(Solution solution, FleetingCustomData data) => Session.Run(_definition.Phases.Finished(solution, data)).Map(_ => string.Join(", ", Labels.Value)).IfFail("");

    internal ITree Tree(ITree tree, int index) {
        ITree output = OutputPaths.Value.Find(index).Map(tree.WithPaths).IfNone(tree);
        return Ports.Outputs.Find(port => Indices.Find((Side.Output, port.Key)).Exists(at => at == index))
            .Map(port => Session.Run(_definition.Phases.Tree(port, output)).IfFail(output)).IfNone(output);
    }

    // --- [DISPLAY]

    internal bool Displays(bool native) => native || _definition.Display.IsSome || !Widgets.IsEmpty;

    internal BoundingBox Bounds(BoundingBox shown) => toSeq(Widgets.Values).Fold(shown, static (box, widget) => BoundingBox.Union(box, widget.Bounds));

    internal Fin<StateSource<TState>> State<TState>() where TState : notnull
        => toSeq(Widgets.Values).Choose(static widget => Optional(widget as WidgetInstances<TState>)).Map(static widget => widget.State).Strict() switch {
            { IsEmpty: true } => Fault.Of(RhinoReason.Missing, (Owner.Nomen.Name, typeof(TState))),
            var sources => StateSource.Merged(sources),
        };

    internal Unit Displayed(SolutionData result, DisplayBag bag, Action<SolutionData, DisplayBag, CancellationToken> populate, CancellationToken token) {
        populate(result, bag, token);
        _ = _definition.Display.Iter(display => display(result, bag, token));
        return toSeq(Widgets.Values).Iter(widget => widget.Published(result, Optional(bag.Rules)));
    }

    // --- [ANIMATION]

    internal bool Animates => toSeq(Widgets.Values).Exists(static widget => widget.Animates);

    internal long Frames(IObjectState start, IObjectState end)
        => (from first in WidgetPose.Held(start)
            from last in WidgetPose.Held(end)
            select Session.Run(WidgetPose.Frames(toSeq(Widgets.Values), first, last)).IfFail(0L))
            .IfNone(0L);

    internal IObjectState Current(out IObjectState lowest, out IObjectState highest) {
        (WidgetPose Current, WidgetPose Lowest, WidgetPose Highest) poses = Session.Run(WidgetPose.Read(toSeq(Widgets.Values)))
            .IfFail(static _ => {
                WidgetPose empty = WidgetPose.Of([], static _ => 0d);
                return (empty, empty, empty);
            });
        (lowest, highest) = (poses.Lowest, poses.Highest);
        return poses.Current;
    }

    internal IObjectState Posed(IObjectState start, IObjectState end, long frame, long total)
        => (from first in WidgetPose.Held(start)
            from last in WidgetPose.Held(end)
            select (IObjectState)Session.Run(WidgetPose.Animate(toSeq(Widgets.Values), first, last, frame, total)).IfFail(first))
            .IfNone(start);

    // --- [BAKES]

    internal string[] Baked(BakeContext context, BakeUpdateMode mode)
        => Bake.Shapes(_definition.Bakes, context, mode, toSeq(Owner.Parameters.Outputs)
            .Choose(static parameter => Optional(parameter.State?.Data?.Tree()).Map(tree => (parameter.InstanceId, tree))).Strict());

    // --- [PANELS]

    internal Unit Panelled(InputPanel panel, Action<InputPanel> append) {
        append(panel);
        _ = toSeq(Ports.Inputs.Where(static port => port.Placement is Placement.Panel)
            .GroupBy(static port => ((Placement.Panel)port.Placement).Category, StringComparer.Ordinal)).Iter(group => {
                using IDisposable category = panel.BeginCategory(group.Key);
                _ = toSeq(group).Choose(port => port.Row(Owner)).Iter(row => panel.AddBar(drawCategoryLabels: false, row));
            });
        using IDisposable custom = panel.BeginCategory(Owner.Nomen.Name);
        return _definition.Panelled(Owner, panel, []);
    }
}
