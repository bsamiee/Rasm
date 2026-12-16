using System.Collections.Generic;
using System.Reflection;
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
using Rasm.UI.Editing.Properties;
using Rhino;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IDeclaredHost {
    public ComponentDefinition Definition { get; }
    public PortSet Ports { get; }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ModularHost<TDefinition> : ModularComponent, ICustomIoId, IPinCushion, IAnimatableObject, IBakeAware, IDeclaredHost, IStateHost
    where TDefinition : IDefined<ObjectDefinition> {
    private static readonly ComponentDefinition s_definition = (ComponentDefinition)TDefinition.Definition;
    private static readonly PortSet s_ports = s_definition.Ports(PortSet.Of(s_definition.Solve));
    private readonly ComponentHost _host;

    public ModularHost() : base(s_definition.Named(typeof(TDefinition))) => _host = ComponentHost.Opened(this, s_definition, s_ports).Shown(this);

    public ModularHost(IReader reader) : base(reader) => _host = ComponentHost.Opened(this, s_definition, s_ports).Shown(this);

    public ComponentDefinition Definition => s_definition;

    public PortSet Ports => s_ports;

    Fin<StateSource<TState>> IStateHost.State<TState>() => _host.State<TState>();

    public Guid CustomIoId => s_definition.Id;

    public IEnumerable<Guid> SupportedPins => s_ports.Pins;

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TDefinition), () => base.IconInternal);

    protected override IAttributes CreateAttributes() => s_definition.Bodied(base.CreateAttributes);

    protected override void AddInputs(ModularInputAdder inputs)
        => _ = ComponentHost.Added(this, s_ports.Inputs, (port, parameter) => port.Placement switch {
            Placement.Optional { Category: var category, Colour: var colour, Hidden: true } => () => inputs.AddHidden(parameter, category, colour.IfNone(OpenColor.Gray6), port.Requirement),
            Placement.Optional { Category: var category, Colour: var colour } => () => inputs.Add(parameter, category, colour.IfNone(OpenColor.Gray6), port.Requirement),
            Placement.Wired or Placement.Panel or Placement.Pinned or Placement.Repeated or Placement.Viewport => () => inputs.RegularAdder.Add(parameter, port.Requirement),
        });

    protected override void AddOutputs(ModularOutputAdder outputs)
        => _ = ComponentHost.Added(this, s_ports.Outputs, (port, parameter) => port.Placement switch {
            Placement.Optional { Category: var category, Colour: var colour, Hidden: true } => () => outputs.AddHidden(parameter, category, colour.IfNone(OpenColor.Gray6)),
            Placement.Optional { Category: var category, Colour: var colour } => () => outputs.Add(parameter, category, colour.IfNone(OpenColor.Gray6)),
            Placement.Wired or Placement.Panel or Placement.Pinned or Placement.Repeated or Placement.Viewport => () => outputs.RegularAdder.Add(parameter),
        });

    public override void VariableParameterMaintenance() => _ = ComponentHost.Matched(this, s_ports);

    protected override void Process(IDataAccess access) => _ = _host.Ran(access);

    protected override void Process(IDataAccess[] iterations, CancellationToken token)
        => _ = s_ports.Whole.Match(Some: _ => _host.Whole(toSeq(iterations)), None: fun(() => base.Process(iterations, token)));

    protected override void BeforeProcess(Solution solution) => _ = _host.Collecting(solution);

    protected override void PreProcess(Solution solution) => _ = _host.Starting(solution);

    protected override void PostProcess(Solution solution, FleetingCustomData customData) => Label = _host.Finished(solution, customData);

    protected override ITree PostProcessTree(ITree tree, int index, Solution solution) => _host.Tree(tree, index);

    public override bool DisplayCapable => base.DisplayCapable || _host.Displays;

    public override BoundingBox DisplayBounds() => _host.Bounds(base.DisplayBounds());

    protected override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) {
        base.PopulateDisplay(result, bag, token);
        _ = _host.Displayed(result, bag, token);
    }

    public bool CanAnimate => _host.Animates;

    public long SuggestedFrameCount(IObjectState start, IObjectState end) => _host.Frames(start, end);

    public IObjectState GetCurrentState(out IObjectState lowest, out IObjectState highest) => _host.Current(out lowest, out highest);

    public IObjectState Animate(IObjectState start, IObjectState end, long currentFrame, long totalFrames) => _host.Posed(start, end, currentFrame, totalFrames);

    bool IBakeAware.BakeCapable => BakeCapable;

    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode) => _host.Baked(context, mode);

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        _ = _host.Panelled(panel);
    }
}

internal sealed class VariableHost<TDefinition> : Component, ICustomIoId, IPinCushion, IAnimatableObject, IBakeAware, IDeclaredHost, IStateHost
    where TDefinition : IDefined<ObjectDefinition> {
    private static readonly ComponentDefinition s_definition = (ComponentDefinition)TDefinition.Definition;
    private static readonly PortSet s_ports = s_definition.Ports(PortSet.Of(s_definition.Solve));
    private readonly ComponentHost _host;

    public VariableHost() : base(s_definition.Named(typeof(TDefinition))) => _host = ComponentHost.Opened(this, s_definition, s_ports);

    public VariableHost(IReader reader) : base(reader) => _host = ComponentHost.Opened(this, s_definition, s_ports);

    public ComponentDefinition Definition => s_definition;

    public PortSet Ports => s_ports;

    Fin<StateSource<TState>> IStateHost.State<TState>() => _host.State<TState>();

    public Guid CustomIoId => s_definition.Id;

    public IEnumerable<Guid> SupportedPins => s_ports.Pins;

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TDefinition), () => base.IconInternal);

    protected override IAttributes CreateAttributes() => s_definition.Body.Map(body => (IAttributes)new VariableBodyAttributes(this, body)).IfNone(base.CreateAttributes);

    protected override void AddInputs(InputAdder inputs)
        => _ = ComponentHost.Added(this, ComponentHost.Repeated(s_ports.Inputs), (port, parameter) => () => inputs.Add(parameter, port.Requirement));

    protected override void AddOutputs(OutputAdder outputs) => _ = ComponentHost.Added(this, s_ports.Outputs, (_, parameter) => () => outputs.Add(parameter));

    public override bool CanCreateParameter(Side side, int index) => ComponentHost.Creatable(this, s_ports, side, index);

    public override bool CanRemoveParameter(Side side, int index) => ComponentHost.Removable(this, s_ports, side, index);

    public override void DoCreateParameter(Side side, int index, ActionList undo) => _ = ComponentHost.Created(this, s_ports, index, undo);

    public override void DoRemoveParameter(Side side, int index, ActionList undo) => Parameters.RemoveInput(index, undo);

    public override void VariableParameterMaintenance() => _ = ComponentHost.Matched(this, s_ports);

    protected override void Process(IDataAccess access) => _ = _host.Ran(access);

    protected override void Process(IDataAccess[] iterations, CancellationToken token)
        => _ = s_ports.Whole.Match(Some: _ => _host.Whole(toSeq(iterations)), None: fun(() => base.Process(iterations, token)));

    protected override void BeforeProcess(Solution solution) => _ = _host.Collecting(solution);

    protected override void PreProcess(Solution solution) => _ = _host.Starting(solution);

    protected override void PostProcess(Solution solution, FleetingCustomData customData) => Label = _host.Finished(solution, customData);

    protected override ITree PostProcessTree(ITree tree, int index, Solution solution) => _host.Tree(tree, index);

    public override bool DisplayCapable => base.DisplayCapable || _host.Displays;

    public override BoundingBox DisplayBounds() => _host.Bounds(base.DisplayBounds());

    protected override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) {
        base.PopulateDisplay(result, bag, token);
        _ = _host.Displayed(result, bag, token);
    }

    public bool CanAnimate => _host.Animates;

    public long SuggestedFrameCount(IObjectState start, IObjectState end) => _host.Frames(start, end);

    public IObjectState GetCurrentState(out IObjectState lowest, out IObjectState highest) => _host.Current(out lowest, out highest);

    public IObjectState Animate(IObjectState start, IObjectState end, long currentFrame, long totalFrames) => _host.Posed(start, end, currentFrame, totalFrames);

    bool IBakeAware.BakeCapable => BakeCapable;

    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode) => _host.Baked(context, mode);

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        _ = _host.Panelled(panel);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class ComponentHost {
    private const string ShownKey = "Port.Shown";

    private readonly Component _owner;
    private readonly ComponentDefinition _definition;
    private readonly PortSet _ports;
    private readonly Atom<Seq<string>> _labels = Atom(Seq<string>());
    private readonly Atom<Option<RhinoDoc>> _document = Atom(Option<RhinoDoc>.None);
    private readonly Lazy<HashMap<string, WidgetInstances>> _widgets;

    private ComponentHost(Component owner, ComponentDefinition definition, PortSet ports) {
        (_owner, _definition, _ports) = (owner, definition, ports);
        _widgets = new(() => toHashMap(ports.Inputs
            .Choose(static port => port.Placement is Placement.Viewport { Widget: var widget } ? Some((Port: port, Widget: widget)) : None)
            .Map((row, display) => (row.Port.Key.ToString(), row.Widget.Shown(owner, display, toSeq(owner.Parameters.Inputs.OfType<AbstractParameter>()).Strict())))));
    }

    internal static ComponentHost Opened(Component owner, ComponentDefinition definition, PortSet ports) {
        ComponentHost host = new(owner, definition, ports);
        owner.Threading = definition.Threading;
        owner.IconMode = definition.IconMode;
        _ = definition.Mixing.Applied(owner, key => (Wire.Found(owner, Side.Input, key) || Wire.Found(owner, Side.Output, key)).Map(static row => row.Parameter.InstanceId).IfNone(Guid.Empty));
        _ = (definition with { Attached = held => definition.Attached(held).Bind(_ => toSeq(host._widgets.Value.Values).MapM(static widget => widget.Attached)).Map(static _ => unit) }).Attach(owner);
        return host;
    }

    // --- [PORTS]

    internal static Seq<Port> Repeated(Seq<Port> ports)
        => ports.Bind(port => port.Placement switch {
            Placement.Repeated { Minimum: var minimum } => toSeq(Enumerable.Range(0, minimum)).Map(index => (port with { Key = Wire.Repeated(port.Key, index) })),
            Placement.Wired or Placement.Optional or Placement.Panel or Placement.Pinned or Placement.Viewport => [port],
        }).Strict();

    private static Seq<Port> Held(Seq<Port> ports)
        => ports
            .Filter(static port => port.Placement is not (Placement.Panel or Placement.Pinned))
            .Bind(static port => port.Placement is Placement.Viewport { Widget: var widget }
                ? Seq(port) + widget.Ports.Map(static held => (held with { Placement = new Placement.Optional(nameof(ViewportWidget.Ports)) }))
                : Seq(port))
            .Strict();

    internal static Unit Added(Component owner, Seq<Port> ports, Func<Port, IParameter, System.Action> add)
        => Held(ports)
            .Iter(port => ignore(port.Wire.Parameter(port).Match(
                Succ: parameter => fun(add(port, parameter))(),
                Fail: error => Session.Failed(Fault.Of(RhinoReason.Declined, (owner.Nomen.Name, port.Key), inner: error)))));

    internal static Unit Matched(Component owner, PortSet ports)
        => Seq(
                (Ports: Held(ports.Inputs), Held: toSeq(owner.Parameters.Inputs).Strict(), Add: parameter => owner.Parameters.AddInput(parameter, ActionList.Empty), Remove: parameter => owner.Parameters.RemoveInput(parameter, ActionList.Empty)),
                (Ports: Held(ports.Outputs), Held: toSeq(owner.Parameters.Outputs).Strict(), Add: (Action<IParameter>)(parameter => owner.Parameters.AddOutput(parameter, ActionList.Empty)), Remove: (Action<IParameter>)(parameter => owner.Parameters.RemoveOutput(parameter, ActionList.Empty))))
            .Iter(static side => Reconciled(side.Ports, side.Held, side.Add, side.Remove));

    private static Unit Reconciled(Seq<Port> ports, Seq<IParameter> held, Action<IParameter> add, Action<IParameter> remove) {
        Seq<(Port Port, Option<IParameter> Parameter)> matched = ports
            .Filter(static port => port.Placement is not Placement.Repeated)
            .Map(port => (Port: port, Parameter: held.Find(parameter => string.Equals(Wire.Keyed(parameter), port.Key.ToString(), StringComparison.Ordinal))
                || held.Find(parameter => port.Formerly.Exists(former => string.Equals(former.ToString(), Wire.Keyed(parameter), StringComparison.Ordinal)))
                || held.Find(parameter => string.Equals(parameter.Nomen.Name, port.Nomen.Name, StringComparison.Ordinal))))
            .Strict();
        _ = matched.Iter(row => ignore(row.Parameter.Match(Some: parameter => Renamed(parameter, row.Port), None: () => row.Port.Wire.Parameter(row.Port).Iter(add))));
        return held
            .Filter(parameter => !matched.Exists(row => row.Parameter.Exists(kept => ReferenceEquals(kept, parameter)))
                && !ports.Exists(port => port.Placement is Placement.Repeated && Wire.Repeats(parameter, port.Key)))
            .Iter(remove);
    }

    private static Unit Renamed(IParameter parameter, Port port) {
        parameter.ModifyNameAndInfo(port.Nomen.Name, port.Nomen.Info);
        parameter.CustomValues.Set(Wire.KeyName, port.Key.ToString());
        return unit;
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
        => _owner switch {
            ModularComponent modular => LanguageExt.IO.lift(() => Chosen(modular)),
            _ => LanguageExt.IO.pure(unit),
        };

    private Unit Chosen(ModularComponent owner) {
        Seq<(Name Chooser, int Index)> picked = _ports.Inputs
            .Bind(static port => port.Cases.Map(static row => row.Chooser))
            .Distinct()
            .Choose(chooser => Wire.Found(owner, Side.Input, chooser)
                .Filter(static row => row.Parameter.Inputs.Count == 0)
                .Bind(static row => Optional(row.Parameter as IParameter<int>))
                .Bind(static typed => toSeq(typed.PersistentData.NonNullItems).Head)
                .Map(index => (chooser, index)))
            .Strict();
        ActionList actions = new();
        _ = toSeq(owner.ModularInputs.OptionalParameters)
            .Choose(parameter => _ports.Inputs
                .Find(port => !port.Cases.IsEmpty && string.Equals(port.Key.ToString(), Wire.Keyed(parameter), StringComparison.Ordinal))
                .Bind(port => toSeq(port.Cases.GroupBy(static row => row.Chooser))
                    .Traverse(group => picked.Find(row => row.Chooser == group.Key).Map(row => group.Any(held => held.Index == row.Index)))
                    .As())
                .Map(matches => (Index: owner.ModularInputs.IndexOf(parameter), Shown: matches.ForAll(static held => held))))
            .Filter(row => row.Shown != owner.ModularInputs.IsVisible(row.Index))
            .Iter(row => (row.Shown ? (Action<int, ActionList?>)owner.ModularInputs.Show : owner.ModularInputs.Hide)(row.Index, actions));
        return Optional(actions)
            .Filter(static held => held.Count > 0)
            .Map(held => held.ToRecord(new VerbNoun("Choose", string.Join(", ", picked.Choose(row => _ports.Inputs
                .Find(port => port.Key == row.Chooser)
                .Bind(port => port.Wire is Wire<int> { Presets: var presets } ? presets.At(row.Index).Map(static preset => preset.Name) : None))))))
            .Iter(owner.AddUndoRecord);
    }

    internal static bool Creatable(Component owner, PortSet ports, Side side, int index)
        => side is Side.Input && Growing(owner, ports).Exists(row => row.Count < row.Maximum && Fits(owner, row.Port, index));

    internal static bool Removable(Component owner, PortSet ports, Side side, int index)
        => side is Side.Input && Growing(owner, ports).Exists(row => row.Count > row.Minimum && Wire.Repeats(owner.Parameters.Input(index), row.Port.Key));

    internal static Unit Created(Component owner, PortSet ports, int index, ActionList undo)
        => Growing(owner, ports).Find(row => Fits(owner, row.Port, index))
            .Map(static row => row.Port with { Key = Wire.Repeated(row.Port.Key, row.Count) })
            .Iter(port => port.Wire.Parameter(port).Iter(parameter => owner.Parameters.AddInput(parameter, index, undo)));

    private static Seq<(Port Port, int Count, int Minimum, int Maximum)> Growing(Component owner, PortSet ports)
        => ports.Inputs.Choose(port => port.Placement is Placement.Repeated { Minimum: var minimum, Maximum: var maximum }
            ? Some((port, toSeq(owner.Parameters.Inputs).Count(parameter => Wire.Repeats(parameter, port.Key)), minimum, maximum))
            : None).Strict();

    private static bool Fits(Component owner, Port port, int index)
        => toSeq(owner.Parameters.Inputs).Map(static (parameter, at) => (Parameter: parameter, At: at))
            .Filter(row => Wire.Repeats(row.Parameter, port.Key))
            .Exists(row => row.At == index || row.At + 1 == index);

    // --- [SOLVES]

    private Solving At(IDataAccess access, Seq<Solving> peers)
        => new(access, _owner, _ports, _document.Value, _labels, access.Solution.Token) { Widgets = _widgets.Value, Iterations = peers };

    internal Unit Ran(IDataAccess access) {
        using EnvIO environment = EnvIO.New(token: access.Solution.Token);
        Solving at = At(access, []);
        return _ports.Read(at).Match(
            Succ: arguments => Invoked(arguments, environment).Bind(value => _ports.Write(at, value)).IfFail(error => SolveNotice.Reported(access, error)),
            Fail: error => SolveNotice.Reported(access, error, absent: MessageLevel.Warning));
    }

    internal Unit Whole(Seq<IDataAccess> iterations)
        => _owner.Threading switch {
            ThreadingState.UiSingleThreaded => Eto.Forms.Application.Instance.Invoke(() => Gathered(iterations)),
            _ => Gathered(iterations),
        };

    private Unit Gathered(Seq<IDataAccess> iterations) {
        Seq<Solving> peers = iterations.Filter(static access => access.Index >= 0).Map(access => At(access, [])).Strict();
        return peers.Head.Map(head => At(head.Access, peers)).Map(lead => {
            using EnvIO environment = EnvIO.New(token: lead.Token);
            return _ports.Read(lead).Match(
                Succ: arguments => Invoked(arguments, environment)
                    .Bind(value => Conversions.Cast<System.Collections.IEnumerable>(value, _owner.Nomen.Name).Map(static rows => toSeq(rows.Cast<object?>()).Strict()))
                    .Bind(results => Fault.Unless(results.Count == peers.Count, RhinoReason.Mismatched, (_owner.Nomen.Name, peers.Count)).Map(_ => results))
                    .Bind(results => peers.Zip(results).Traverse(row => _ports.Write(row.First, row.Second)).As())
                    .Map(static _ => unit)
                    .IfFail(error => SolveNotice.Reported(lead.Access, error)),
                Fail: error => SolveNotice.Reported(lead.Access, error, absent: MessageLevel.Warning));
        }).IfNone(unit);
    }

    private Fin<object?> Invoked(object?[] arguments, EnvIO environment)
        => Try.lift(() => _definition.Solve.Method.Invoke(_definition.Solve.Target, BindingFlags.DoNotWrapExceptions, binder: null, arguments, culture: null)).Run()
            .Bind(result => (Lifted(result?.GetType(), typeof(IO<>)).Map(item => StateShape.Of(item).Read(new Settled(result, Some(environment))))
                || Lifted(result?.GetType(), typeof(Fin<>)).Map(item => StateShape.Of(item).Read(new Settled(result, None))))
                .IfNone(result));

    private static Option<Type> Lifted(Type? type, Type definition)
        => Optional(type).Bind(held => held is { IsConstructedGenericType: true } && held.GetGenericTypeDefinition() == definition ? Some(held.GenericTypeArguments[0]) : Lifted(held.BaseType, definition));

    private sealed record Settled(object? Result, Option<EnvIO> Environment) : IShapeReader<Fin<object?>> {
        public Fin<object?> Read<T>() where T : notnull
            => Environment.Match(
                Some: environment => Conversions.Cast<IO<T>>(Result, typeof(T)).Bind(effect => effect.Map(static object? (held) => held).RunSafe(environment)),
                None: () => Conversions.Cast<Fin<T>>(Result, typeof(T)).Bind(static outcome => outcome.Map(static object? (held) => held)));
    }

    // --- [PHASES]

    internal Unit Collecting(Solution solution) => ignore(Session.Run(Revealed.Bind(_ => _definition.Phases.Collecting(solution))));

    internal Unit Starting(Solution solution)
        => ignore(Session.Run(
            from labels in _labels.SwapIO(static _ => [])
            from document in _document.SwapIO(static _ => Optional(RhinoDoc.ActiveDoc))
            from started in _definition.Phases.Starting(solution)
            select unit));

    internal string Finished(Solution solution, FleetingCustomData data)
        => Session.Run(_definition.Phases.Finished(solution, data)).Map(_ => string.Join(", ", _labels.Value)).IfFail("");

    internal ITree Tree(ITree tree, int index) => _ports.Outputs.At(index).Map(port => Session.Run(_definition.Phases.Tree(port, tree)).IfFail(tree)).IfNone(tree);

    // --- [DISPLAY]

    internal bool Displays => _definition.Display.IsSome || !_widgets.Value.IsEmpty;

    internal BoundingBox Bounds(BoundingBox shown) => toSeq(_widgets.Value.Values).Fold(shown, static (box, widget) => BoundingBox.Union(box, widget.Bounds));

    internal Fin<StateSource<TState>> State<TState>() where TState : notnull
        => toSeq(_widgets.Value.Values).Choose(static widget => Optional(widget as WidgetInstances<TState>)).Map(static widget => widget.State).Strict() switch {
            { IsEmpty: true } => Fault.Of(RhinoReason.Missing, (_owner.Nomen.Name, typeof(TState))),
            var sources => StateSource.Merged(sources),
        };

    internal Unit Displayed(SolutionData result, DisplayBag bag, CancellationToken token) {
        _ = _definition.Display.Iter(display => display(result, bag, token));
        return toSeq(_widgets.Value.Values).Iter(widget => widget.Published(result, Optional(bag.Rules)));
    }

    // --- [ANIMATION]

    internal bool Animates => toSeq(_widgets.Value.Values).Exists(static widget => widget.Animates);

    internal long Frames(IObjectState start, IObjectState end)
        => (from first in WidgetPose.Held(start)
            from last in WidgetPose.Held(end)
            select Session.Run(WidgetPose.Frames(toSeq(_widgets.Value.Values), first, last)).IfFail(0L))
            .IfNone(0L);

    internal IObjectState Current(out IObjectState lowest, out IObjectState highest) {
        (WidgetPose Current, WidgetPose Lowest, WidgetPose Highest) poses = Session.Run(WidgetPose.Read(toSeq(_widgets.Value.Values)))
            .IfFail(static _ => (WidgetPose.Of([], static _ => 0d), WidgetPose.Of([], static _ => 0d), WidgetPose.Of([], static _ => 0d)));
        (lowest, highest) = (poses.Lowest, poses.Highest);
        return poses.Current;
    }

    internal IObjectState Posed(IObjectState start, IObjectState end, long frame, long total)
        => (from first in WidgetPose.Held(start)
            from last in WidgetPose.Held(end)
            select (IObjectState)Session.Run(WidgetPose.Animate(toSeq(_widgets.Value.Values), first, last, frame, total)).IfFail(first))
            .IfNone(start);

    // --- [BAKES]

    internal string[] Baked(BakeContext context, BakeUpdateMode mode)
        => Bake.Shapes(_definition.Bakes, context, mode, toSeq(_owner.Parameters.Outputs).Choose(static parameter => Optional(parameter.State?.Data?.Tree()).Map(tree => (parameter.InstanceId, tree))).Strict());

    // --- [PANELS]

    internal Unit Panelled(InputPanel panel) {
        using IDisposable category = panel.BeginCategory(_owner.Nomen.Name);
        return _definition.Panelled(_owner, panel, _ports.Inputs.Choose(port => port.Row(_owner)));
    }
}
