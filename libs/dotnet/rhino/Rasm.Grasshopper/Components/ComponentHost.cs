using System.Collections.Generic;
using System.Reflection;
using Eto.Drawing;
using Grasshopper2.Animation;
using Grasshopper2.Bake;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using GrasshopperIO;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Ports;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IDeclaredHost {
    public ComponentDefinition Definition { get; }
    public PortSet Ports { get; }
    public Option<SolutionData> Solved { get; }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ModularHost<TDefinition> : ModularComponent, ICustomIoId, IPinCushion, IAnimatableObject, IBakeAware, IDeclaredHost
    where TDefinition : IDefined<ObjectDefinition> {
    private static readonly ComponentDefinition s_definition = (ComponentDefinition)TDefinition.Definition;
    private static readonly PortSet s_ports = s_definition.Ports(PortSet.Of(s_definition.Solve));
    private readonly ComponentHost _host;

    public ModularHost() : base(s_definition.Named(typeof(TDefinition))) => _host = ComponentHost.Opened(this, s_definition, s_ports);

    public ModularHost(IReader reader) : base(reader) {
        _host = ComponentHost.Opened(this, s_definition, s_ports);
        _ = ComponentHost.Shown(this, s_ports);
    }

    public ComponentDefinition Definition => s_definition;

    public PortSet Ports => s_ports;

    public Option<SolutionData> Solved => Optional(State.Data);

    public Guid CustomIoId => s_definition.Id;

    public IEnumerable<Guid> SupportedPins => s_ports.Pins;

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TDefinition), () => base.IconInternal);

    protected override IAttributes CreateAttributes() => s_definition.Body.Map(body => (IAttributes)new BodyAttributes(base.CreateAttributes(), body)).IfNone(base.CreateAttributes);

    protected override void AddInputs(ModularInputAdder inputs) => _ = ComponentHost.Added(this, s_ports.Inputs, (port, parameter) => {
        switch (port.Placement) {
            case Placement.Optional { Category: var category, Colour: var colour, Hidden: var hidden }:
                (hidden ? (Action<IParameter, string, Color, Requirement?>)inputs.AddHidden : inputs.Add)(parameter, category, colour.IfNone(OpenColor.Gray6), port.Requirement);
                break;
            default:
                inputs.RegularAdder.Add(parameter, port.Requirement);
                break;
        }
    });

    protected override void AddOutputs(ModularOutputAdder outputs) => _ = ComponentHost.Added(this, s_ports.Outputs, (port, parameter) => {
        switch (port.Placement) {
            case Placement.Optional { Category: var category, Colour: var colour, Hidden: var hidden }:
                (hidden ? (Action<IParameter, string, Color>)outputs.AddHidden : outputs.Add)(parameter, category, colour.IfNone(OpenColor.Gray6));
                break;
            default:
                outputs.RegularAdder.Add(parameter);
                break;
        }
    });

    public override void VariableParameterMaintenance() => _ = ComponentHost.Matched(this, s_ports);

    public override void Store(IWriter writer) {
        _ = ComponentHost.Stored(this, s_ports);
        base.Store(writer);
    }

    protected override void Process(IDataAccess access) => _ = _host.Ran(access);

    protected override void Process(IDataAccess[] iterations, CancellationToken token)
        => _ = s_ports.Whole.Match(Some: _ => _host.Whole(toSeq(iterations)), None: () => toSeq(iterations).Iter(access => _host.Ran(access)));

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

internal sealed class VariableHost<TDefinition> : Component, ICustomIoId, IPinCushion, IAnimatableObject, IBakeAware, IDeclaredHost
    where TDefinition : IDefined<ObjectDefinition> {
    private static readonly ComponentDefinition s_definition = (ComponentDefinition)TDefinition.Definition;
    private static readonly PortSet s_ports = s_definition.Ports(PortSet.Of(s_definition.Solve));
    private readonly ComponentHost _host;

    public VariableHost() : base(s_definition.Named(typeof(TDefinition))) => _host = ComponentHost.Opened(this, s_definition, s_ports);

    public VariableHost(IReader reader) : base(reader) => _host = ComponentHost.Opened(this, s_definition, s_ports);

    public ComponentDefinition Definition => s_definition;

    public PortSet Ports => s_ports;

    public Option<SolutionData> Solved => Optional(State.Data);

    public Guid CustomIoId => s_definition.Id;

    public IEnumerable<Guid> SupportedPins => s_ports.Pins;

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TDefinition), () => base.IconInternal);

    protected override IAttributes CreateAttributes() => s_definition.Body.Map(body => (IAttributes)new VariableBodyAttributes(this, body)).IfNone(base.CreateAttributes);

    protected override void AddInputs(InputAdder inputs) => _ = ComponentHost.Added(this, ComponentHost.Repeated(s_ports.Inputs), (port, parameter) => inputs.Add(parameter, port.Requirement));

    protected override void AddOutputs(OutputAdder outputs) => _ = ComponentHost.Added(this, s_ports.Outputs, (_, parameter) => outputs.Add(parameter));

    public override bool CanCreateParameter(Side side, int index) => ComponentHost.Creatable(this, s_ports, side, index);

    public override bool CanRemoveParameter(Side side, int index) => ComponentHost.Removable(this, s_ports, side, index);

    public override void DoCreateParameter(Side side, int index, Grasshopper2.Undo.ActionList undo) => _ = ComponentHost.Created(this, s_ports, index, undo);

    public override void DoRemoveParameter(Side side, int index, Grasshopper2.Undo.ActionList undo) => Parameters.RemoveInput(index, undo);

    public override void VariableParameterMaintenance() => _ = ComponentHost.Matched(this, s_ports);

    public override void Store(IWriter writer) => base.Store(writer);

    protected override void Process(IDataAccess access) => _ = _host.Ran(access);

    protected override void Process(IDataAccess[] iterations, CancellationToken token)
        => _ = s_ports.Whole.Match(Some: _ => _host.Whole(toSeq(iterations)), None: () => toSeq(iterations).Iter(access => _host.Ran(access)));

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
    private const char Repeat = '#';

    private readonly Component _owner;
    private readonly ComponentDefinition _definition;
    private readonly PortSet _ports;
    private readonly Atom<Seq<string>> _labels = Atom(Seq<string>());
    private readonly Atom<Option<RhinoDoc>> _document = Atom(Option<RhinoDoc>.None);
    private readonly Lazy<HashMap<string, WidgetInstances>> _widgets;

    private ComponentHost(Component owner, ComponentDefinition definition, PortSet ports) {
        (_owner, _definition, _ports) = (owner, definition, ports);
        _widgets = new(() => toHashMap(ports.Inputs
            .Choose(static port => port.Placement is Placement.Viewport { Widget: var widget } ? Some((port, widget)) : None)
            .Map((row, display) => (row.port.Key.ToString(), row.widget.Shown(owner, display, row.widget.Ports.Choose(link => Parameter(owner, link, Side.Input))))))
            .Strict());
    }

    internal static ComponentHost Opened(Component owner, ComponentDefinition definition, PortSet ports) {
        ComponentHost host = new(owner, definition, ports);
        owner.Threading = definition.Threading;
        owner.IconMode = definition.IconMode;
        _ = definition.Mixing.Applied(owner, key => Located(owner, key).Map(static parameter => parameter.InstanceId).IfNone(Guid.Empty));
        _ = (definition with { Attached = held => definition.Attached(held).Bind(_ => toSeq(host._widgets.Value.Values).MapM(static widget => widget.Attached)).Map(static _ => unit) }).Attach(owner);
        return host;
    }

    // --- [PORTS]

    internal static Seq<Port> Repeated(Seq<Port> ports)
        => ports.Bind(port => port.Placement switch {
            Placement.Repeated { Minimum: var minimum } => toSeq(Enumerable.Range(0, minimum)).Map(index => (Port)(port with { Key = Indexed(port.Key, index) })),
            _ => [port],
        }).Strict();

    private static Name Indexed(Name key, int index) => new(string.Create(System.Globalization.CultureInfo.InvariantCulture, $"{key}{Repeat}{index}"));

    internal static Unit Added(Component owner, Seq<Port> ports, Action<Port, IParameter> add)
        => ports
            .Filter(static port => port.Placement is not (Placement.Panel or Placement.Pinned))
            .Bind(port => port.Placement is Placement.Viewport { Widget: var widget } ? Seq(port) + widget.Ports.Map(static held => (Port)(held with { Placement = new Placement.Optional("Values") })) : Seq(port))
            .Iter(port => port.Wire.Parameter(port).Match(Succ: parameter => fun(() => add(port, parameter))(), Fail: error => Session.Failed(Fault.Of(RhinoReason.Declined, (owner.Nomen.Name, port.Key), inner: error))));

    internal static Unit Matched(Component owner, PortSet ports)
        => Seq((Side.Input, Ports: ports.Inputs), (Side.Output, Ports: ports.Outputs)).Iter(side => {
            Seq<IParameter> held = toSeq(side.Item1 is Side.Input ? owner.Parameters.Inputs : owner.Parameters.Outputs).Strict();
            Seq<(Port Port, Option<IParameter> Parameter)> matched = side.Ports
                .Filter(static port => port.Placement is not (Placement.Panel or Placement.Pinned or Placement.Repeated))
                .Map(port => (port, held.Find(parameter => Keyed(parameter) == port.Key.ToString())
                    || held.Find(parameter => port.Formerly.Exists(former => former.ToString() == Keyed(parameter)))
                    || held.Find(parameter => string.Equals(parameter.Nomen.Name, port.Nomen.Name, StringComparison.Ordinal))))
                .Strict();
            _ = matched.Iter(row => row.Parameter.Match(
                Some: parameter => Renamed(parameter, row.Port),
                None: () => row.Port.Wire.Parameter(row.Port).Iter(parameter => {
                    if (side.Item1 is Side.Input) {
                        owner.Parameters.AddInput(parameter);
                    } else {
                        owner.Parameters.AddOutput(parameter);
                    }
                })));
            _ = held
                .Filter(parameter => !matched.Exists(row => row.Parameter.Exists(kept => ReferenceEquals(kept, parameter)))
                    && !side.Ports.Exists(port => port.Placement is Placement.Repeated && Keyed(parameter).StartsWith(port.Key.ToString() + Repeat, StringComparison.Ordinal)))
                .Iter(parameter => {
                    if (side.Item1 is Side.Input) {
                        owner.Parameters.RemoveInput(parameter);
                    } else {
                        owner.Parameters.RemoveOutput(parameter);
                    }
                });
        });

    private static Unit Renamed(IParameter parameter, Port port) {
        parameter.ModifyNameAndInfo(port.Nomen.Name, port.Nomen.Info);
        parameter.CustomValues.Set(Wire.KeyName, port.Key.ToString());
        return unit;
    }

    private static string Keyed(IDocumentObject parameter) => parameter.CustomValues.Get(Wire.KeyName, string.Empty);

    private static Option<AbstractParameter> Located(Component owner, Name key)
        => toSeq(owner.Parameters.Inputs).Concat(owner.Parameters.Outputs).OfType<AbstractParameter>().Find(parameter => Keyed(parameter) == key.ToString());

    private static Option<AbstractParameter> Parameter(Component owner, Port port, Side side)
        => toSeq(side is Side.Input ? owner.Parameters.Inputs : owner.Parameters.Outputs).OfType<AbstractParameter>().Find(parameter => Keyed(parameter) == port.Key.ToString());

    internal static Unit Stored(ModularComponent owner, PortSet ports) {
        owner.CustomValues.Set(ShownKey, string.Join('\n', toSeq(owner.ModularInputs.VisibleParameters).Map(Keyed)));
        return unit;
    }

    internal static Unit Shown(ModularComponent owner, PortSet ports)
        => Optional(owner.CustomValues.Get(ShownKey, string.Empty)).Filter(static held => held.Length > 0).Map(static held => toHashSet(held.Split('\n'))).Iter(shown => ports.Inputs
            .Filter(static port => port.Placement is Placement.Optional)
            .Choose(port => Parameter(owner, port, Side.Input).Map(parameter => (Shown: shown.Contains(port.Key.ToString()), Index: owner.ModularInputs.IndexOf(parameter))))
            .Filter(static row => row.Index >= 0)
            .Iter(row => (row.Shown ? (Action<int, Grasshopper2.Undo.ActionList?>)owner.ModularInputs.Show : owner.ModularInputs.Hide)(row.Index, null)));

    internal static bool Creatable(Component owner, PortSet ports, Side side, int index)
        => side is Side.Input && Growing(owner, ports).Exists(row => row.Count < row.Maximum && Fits(owner, row.Port, index));

    internal static bool Removable(Component owner, PortSet ports, Side side, int index)
        => side is Side.Input && Growing(owner, ports).Exists(row => row.Count > row.Minimum && Keyed(owner.Parameters.Input(index)).StartsWith(row.Port.Key.ToString() + Repeat, StringComparison.Ordinal));

    internal static Unit Created(Component owner, PortSet ports, int index, Grasshopper2.Undo.ActionList undo)
        => Growing(owner, ports).Find(row => Fits(owner, row.Port, index))
            .Iter(row => (row.Port with { Key = Indexed(row.Port.Key, row.Count) }).Wire.Parameter(row.Port with { Key = Indexed(row.Port.Key, row.Count) })
                .Iter(parameter => owner.Parameters.AddInput(parameter, index, undo)));

    private static Seq<(Port Port, int Count, int Minimum, int Maximum)> Growing(Component owner, PortSet ports)
        => ports.Inputs.Choose(port => port.Placement is Placement.Repeated { Minimum: var minimum, Maximum: var maximum }
            ? Some((port, toSeq(owner.Parameters.Inputs).Count(parameter => Keyed(parameter).StartsWith(port.Key.ToString() + Repeat, StringComparison.Ordinal)), minimum, maximum))
            : None).Strict();

    private static bool Fits(Component owner, Port port, int index)
        => toSeq(owner.Parameters.Inputs).Map(static (parameter, at) => (Parameter: parameter, At: at))
            .Filter(row => Keyed(row.Parameter).StartsWith(port.Key.ToString() + Repeat, StringComparison.Ordinal))
            .Exists(row => row.At == index || row.At + 1 == index);

    // --- [SOLVES]

    private Solving At(IDataAccess access)
        => new(access, _owner, _ports, _document.Value, _labels, access.Solution.Token) { Widgets = _widgets.Value };

    internal Unit Ran(IDataAccess access) {
        using EnvIO environment = EnvIO.New(token: access.Solution.Token);
        Solving at = At(access);
        return _ports.Read(at).Bind(arguments => Invoked(arguments, environment)).Bind(value => _ports.Write(at, value)).Match(Succ: static _ => unit, Fail: error => SolveNotice.Reported(access, error));
    }

    internal Unit Whole(Seq<IDataAccess> iterations) {
        Seq<Solving> peers = iterations.Map(At).Strict();
        return peers.Head.Iter(lead => {
            using EnvIO environment = EnvIO.New(token: lead.Token);
            _ = _ports.Read(new Solving(lead.Access, _owner, _ports, _document.Value, _labels, lead.Token) { Widgets = _widgets.Value, Iterations = peers })
                .Bind(arguments => Invoked(arguments, environment))
                .Bind(value => value is System.Collections.IEnumerable rows && toSeq(rows.Cast<object?>()) is var results && results.Count == peers.Count
                    ? peers.Zip(results).Traverse(row => _ports.Write(row.First, row.Second)).As().Map(static _ => unit)
                    : Fault.Of(RhinoReason.Mismatched, (_owner.Nomen.Name, peers.Count)))
                .IfFail(error => SolveNotice.Reported(lead.Access, error));
        });
    }

    private Fin<object?> Invoked(object?[] arguments, EnvIO environment)
        => Try.lift(() => _definition.Solve.Method.Invoke(_definition.Solve.Target, BindingFlags.DoNotWrapExceptions, binder: null, arguments, culture: null)).Run()
            .Bind(result => Settled(result, environment));

    private static Fin<object?> Settled(object? result, EnvIO environment)
        => (Lifted(result?.GetType(), typeof(IO<>)).Map(item => Generic(nameof(Executed), item, result, environment))
            || Lifted(result?.GetType(), typeof(Fin<>)).Map(item => Generic(nameof(Unwrapped), item, result)))
            .IfNone(Fin.Succ(result));

    private static Option<Type> Lifted(Type? type, Type definition)
        => Optional(type).Bind(held => held is { IsConstructedGenericType: true } && held.GetGenericTypeDefinition() == definition ? Some(held.GenericTypeArguments[0]) : Lifted(held.BaseType, definition));

    private static Fin<object?> Generic(string method, Type item, params object?[] values)
        => from declared in Conversions.Required(typeof(ComponentHost).GetMethod(method, BindingFlags.NonPublic | BindingFlags.Static), subject: method)
           from made in Try.lift(() => declared.MakeGenericMethod(item).Invoke(obj: null, BindingFlags.DoNotWrapExceptions, binder: null, values, culture: null)).Run()
           from settled in Conversions.Cast<Fin<object?>>(made, (method, item))
           select settled;

    private static Fin<object?> Executed<T>(IO<T> effect, EnvIO environment) => effect.Map(static object? (held) => held).RunSafe(environment);

    private static Fin<object?> Unwrapped<T>(Fin<T> outcome) => outcome.Map(static object? (held) => held);

    // --- [PHASES]

    internal Unit Collecting(Solution solution) => ignore(Session.Run(_definition.Phases.Collecting(solution)));

    internal Unit Starting(Solution solution)
        => ignore(Session.Run(
            from labels in _labels.SwapIO(static _ => [])
            from document in _document.SwapIO(static _ => Optional(RhinoDoc.ActiveDoc))
            from started in _definition.Phases.Starting(solution)
            select unit));

    internal string Finished(Solution solution, FleetingCustomData data)
        => Session.Run(_definition.Phases.Finished(solution, data)).Map(_ => string.Join(", ", _labels.Value)).IfFail(string.Empty);

    internal ITree Tree(ITree tree, int index)
        => _ports.Outputs.At(index).Map(port => Session.Run(_definition.Phases.Tree(port, tree)).IfFail(tree)).IfNone(tree);

    // --- [DISPLAY]

    internal bool Displays => _definition.Display.IsSome || !_widgets.Value.IsEmpty;

    internal BoundingBox Bounds(BoundingBox shown) => toSeq(_widgets.Value.Values).Fold(shown, static (box, widget) => BoundingBox.Union(box, widget.Bounds));

    internal Unit Displayed(SolutionData result, DisplayBag bag, CancellationToken token) {
        _ = _definition.Display.Iter(display => display(result, bag, token));
        return toSeq(_widgets.Value.Values).Iter(widget => widget.Published(result, Optional(bag.Rules)));
    }

    // --- [ANIMATION]

    internal bool Animates => toSeq(_widgets.Value.Values).Exists(static widget => widget.Animates);

    internal long Frames(IObjectState start, IObjectState end)
        => (start, end) is (WidgetPose first, WidgetPose last) ? Session.Run(WidgetPose.Frames(toSeq(_widgets.Value.Values), first, last)).IfFail(0L) : 0L;

    internal IObjectState Current(out IObjectState lowest, out IObjectState highest) {
        (WidgetPose Current, WidgetPose Lowest, WidgetPose Highest) poses = Session.Run(WidgetPose.Read(toSeq(_widgets.Value.Values))).IfFail(static () => (WidgetPose.Of([], static _ => 0d), WidgetPose.Of([], static _ => 0d), WidgetPose.Of([], static _ => 0d)));
        (lowest, highest) = (poses.Lowest, poses.Highest);
        return poses.Current;
    }

    internal IObjectState Posed(IObjectState start, IObjectState end, long frame, long total)
        => (start, end) is (WidgetPose first, WidgetPose last)
            ? Session.Run(WidgetPose.Animate(toSeq(_widgets.Value.Values), first, last, frame, total)).IfFail(first)
            : start;

    // --- [BAKES]

    internal string[] Baked(BakeContext context, BakeUpdateMode mode)
        => [.. toSeq(_owner.Parameters.Outputs)
            .Choose(static parameter => Optional(parameter.State?.Data?.Tree()))
            .Choose(tree => _definition.Bakes(new Bake(context.ProcessName, context.ProcessGuid, tree) {
                Mode = mode,
                Pattern = context.UserPattern,
                Meta = context.MetaPattern,
                Fallback = Optional(context.FallbackAttributes),
            }))
            .Bind(bake => Session.Run(bake.Into(Optional(context.TargetDocument).Match(Some: static doc => (BakeTarget)doc, None: () => (BakeTarget)context.TargetFile3dm))).IfFail([]))
            .Map(static id => id.ToString())];

    // --- [PANELS]

    internal Unit Panelled(InputPanel panel) {
        using IDisposable category = panel.BeginCategory(_owner.Nomen.Name);
        return (_ports.Inputs.Choose(port => port.Row(_owner)) + _definition.Rows(_owner)).Iter(row => panel.AddBar(drawCategoryLabels: false, row));
    }
}
