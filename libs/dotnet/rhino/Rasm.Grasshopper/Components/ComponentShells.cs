using System.Collections.Generic;
using Grasshopper2.Animation;
using Grasshopper2.Bake;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.Undo;
using GrasshopperIO;
using Rasm.Editing;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IDeclaredHost : IAnimatableObject, IStateHost {
    public ComponentHost Host { get; }

    Fin<StateSource<TState>> IStateHost.State<TState>() => Host.State<TState>();

    bool IAnimatableObject.CanAnimate => Host.Animates;

    long IAnimatableObject.SuggestedFrameCount(IObjectState start, IObjectState end) => Host.Frames(start, end);

    IObjectState IAnimatableObject.GetCurrentState(out IObjectState lowest, out IObjectState highest) => Host.Current(out lowest, out highest);

    IObjectState IAnimatableObject.Animate(IObjectState start, IObjectState end, long currentFrame, long totalFrames) => Host.Posed(start, end, currentFrame, totalFrames);
}

internal sealed class ModularHost<TDefinition> : ModularComponent, ICustomIoId, IPinCushion, IBakeAware, IDeclaredHost
    where TDefinition : IDefined<ObjectDefinition> {
    private static readonly ComponentDefinition s_definition = (ComponentDefinition)ObjectDeclaration<TDefinition>.Definition;
    private static readonly PortSet s_ports = s_definition.Layout.ThrowIfFail();
    public ComponentHost Host { get; }

    public ModularHost() : base(s_definition.Named(typeof(TDefinition))) => Host = new ComponentHost(this, typeof(TDefinition), s_definition, s_ports, created: true);

    public ModularHost(IReader reader) : base(ParameterLayout.Readable(reader, typeof(TDefinition).Assembly)) => Host = new ComponentHost(this, typeof(TDefinition), s_definition, s_ports, created: false);

    public override void Store(IWriter writer) {
        base.Store(writer);
        _ = ParameterLayout.Stamped(writer, typeof(TDefinition).Assembly);
    }

    public Guid CustomIoId => s_definition.Id;

    public IEnumerable<Guid> SupportedPins => s_ports.Pins;

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TDefinition), () => base.IconInternal);

    protected override IAttributes CreateAttributes() => s_definition.Bodied(base.CreateAttributes, ViewportWidget.Bodies(s_ports));

    protected override void AddInputs(ModularInputAdder inputs) => _ = ParameterLayout.Added(this, s_ports.Parameters, parameter => inputs.RegularAdder.Add(parameter, parameter.Requirement));

    protected override void AddOutputs(ModularOutputAdder outputs) => _ = ParameterLayout.Added(this, s_ports.Outputs, parameter => outputs.RegularAdder.Add(parameter));

    public override void VariableParameterMaintenance() => _ = ParameterLayout.Matched(this, s_ports);

    protected override SolutionData ComputeInternal(Solution solution, CallStack stack) => Host.Compute(solution, stack, base.ComputeInternal, label => Label = label);

    protected override void Process(IDataAccess access) => _ = Host.Ran(access);

    protected override void Process(IDataAccess[] iterations, CancellationToken token) => _ = Host.Ran(iterations, base.Process, token);

    protected override void BeforeProcess(Solution solution) => _ = Host.Collecting(solution);

    protected override void PreProcess(Solution solution) => _ = Host.Starting(solution);

    protected override void PostProcess(Solution solution, FleetingCustomData customData) => _ = Host.Finished(solution, customData);

    protected override ITree PostProcessTree(ITree tree, int index, Solution solution) => Host.Tree(tree, index, solution);

    public override bool DisplayCapable => Host.Displays(base.DisplayCapable);

    public override BoundingBox DisplayBounds() => Host.Bounds(base.DisplayBounds());

    public override void UpdateDisplay(SolutionData data, DisplayRules rules, CancellationToken token)
        => _ = Host.Cache(data, rules, base.UpdateDisplay, token);

    protected override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) => _ = Host.Displayed(result, bag, base.PopulateDisplay, token);

    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode) => Host.Baked(context, mode);

    public override void AppendToInputPanel(InputPanel panel) => _ = Host.Panelled(panel, base.AppendToInputPanel);
}

internal sealed class VariableHost<TDefinition> : Component, ICustomIoId, IPinCushion, IBakeAware, IDeclaredHost
    where TDefinition : IDefined<ObjectDefinition> {
    private static readonly ComponentDefinition s_definition = (ComponentDefinition)ObjectDeclaration<TDefinition>.Definition;
    private static readonly PortSet s_ports = s_definition.Layout.ThrowIfFail();
    public ComponentHost Host { get; }

    public VariableHost() : base(s_definition.Named(typeof(TDefinition))) => Host = new ComponentHost(this, typeof(TDefinition), s_definition, s_ports, created: true);

    public VariableHost(IReader reader) : base(ParameterLayout.Readable(reader, typeof(TDefinition).Assembly)) => Host = new ComponentHost(this, typeof(TDefinition), s_definition, s_ports, created: false);

    public override void Store(IWriter writer) {
        base.Store(writer);
        _ = ParameterLayout.Stamped(writer, typeof(TDefinition).Assembly);
    }

    public Guid CustomIoId => s_definition.Id;

    public IEnumerable<Guid> SupportedPins => s_ports.Pins;

    protected override IIcon IconInternal => s_definition.Iconed(typeof(TDefinition), () => base.IconInternal);

    protected override IAttributes CreateAttributes()
        => (s_definition.Body + ViewportWidget.Bodies(s_ports)) switch {
            { IsEmpty: true } => base.CreateAttributes(),
            var bodies => new VariableBodyAttributes(this, bodies),
        };

    protected override void AddInputs(InputAdder inputs) => _ = ParameterLayout.Added(this, s_ports.Parameters, parameter => inputs.Add(parameter, parameter.Requirement));

    protected override void AddOutputs(OutputAdder outputs) => _ = ParameterLayout.Added(this, s_ports.Outputs, parameter => outputs.Add(parameter));

    public override bool CanCreateParameter(Side side, int index) => side is Side.Input && Insertion(index).IsSome;

    public override bool CanRemoveParameter(Side side, int index)
        => side is Side.Input && Groups.Exists(group => group.Indices.Count > group.Repeat.Minimum && group.Indices.Exists(at => at == index));

    public override void DoCreateParameter(Side side, int index, ActionList undo)
        => _ = (side switch {
            Side.Input => Insertion(index),
            Side.Output => None,
        })
            .ToFin(Fault.Of(RhinoReason.OutOfRange, (side, index)))
            .Bind(ParameterLayout.Created)
            .Match(Succ: parameter => fun(() => Parameters.AddInput(parameter, index, undo))(), Fail: static error => Session.Failed(error));

    public override void DoRemoveParameter(Side side, int index, ActionList undo)
        => _ = Fault.Unless(CanRemoveParameter(side, index), RhinoReason.OutOfRange, (side, index))
            .Match(Succ: _ => fun(() => base.DoRemoveParameter(side, index, undo))(), Fail: static error => Session.Failed(error));

    public override void VariableParameterMaintenance() => _ = ParameterLayout.Matched(this, s_ports);

    protected override SolutionData ComputeInternal(Solution solution, CallStack stack) => Host.Compute(solution, stack, base.ComputeInternal, label => Label = label);

    protected override void Process(IDataAccess access) => _ = Host.Ran(access);

    protected override void Process(IDataAccess[] iterations, CancellationToken token) => _ = Host.Ran(iterations, base.Process, token);

    protected override void BeforeProcess(Solution solution) => _ = Host.Collecting(solution);

    protected override void PreProcess(Solution solution) => _ = Host.Starting(solution);

    protected override void PostProcess(Solution solution, FleetingCustomData customData) => _ = Host.Finished(solution, customData);

    protected override ITree PostProcessTree(ITree tree, int index, Solution solution) => Host.Tree(tree, index, solution);

    public override bool DisplayCapable => Host.Displays(base.DisplayCapable);

    public override BoundingBox DisplayBounds() => Host.Bounds(base.DisplayBounds());

    public override void UpdateDisplay(SolutionData data, DisplayRules rules, CancellationToken token)
        => _ = Host.Cache(data, rules, base.UpdateDisplay, token);

    protected override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) => _ = Host.Displayed(result, bag, base.PopulateDisplay, token);

    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode) => Host.Baked(context, mode);

    public override void AppendToInputPanel(InputPanel panel) => _ = Host.Panelled(panel, base.AppendToInputPanel);

    private Seq<(Port Port, Placement.Repeated Repeat, Seq<int> Indices, int Start)> Groups {
        get {
            ILookup<string, int> indices = toSeq(Parameters.Inputs)
                .Map(static (parameter, index) => (Key: PortCodec.Keyed(parameter), Index: index))
                .Where(static row => row.Key.IsIndexed)
                .ToLookup(static row => row.Key.Label, static row => row.Index, StringComparer.Ordinal);
            Seq<int> starts = toSeq(s_ports.Parameters.Map(port => port.Placement is Placement.Repeated ? indices[port.Key.Label].Count() : 1)
                .Scan(0, static (total, count) => total + count));
            return s_ports.Parameters.Zip(starts).Choose(row => row.First.Placement is Placement.Repeated repeat
                ? Some((row.First, repeat, toSeq(indices[row.First.Key.Label]).Strict(), row.Second))
                : None).Strict();
        }
    }

    private Option<Port> Insertion(int index)
        => Groups.Find(group => group.Indices.Count < group.Repeat.Maximum && (group.Indices.IsEmpty
                ? index == group.Start
                : group.Indices.Exists(at => index == at || index == at + 1)))
            .Map(group => Vacant(group.Port, group.Indices.Select(at => PortCodec.Keyed(Parameters.Input(at))).ToFrozenSet()));

    private static Port Vacant(Port port, FrozenSet<Name> keys)
        => port.RepeatedItem(Enumerable.Range(0, keys.Count + 1).First(number => !keys.Contains(port.Key.WithIndex(number))));
}
