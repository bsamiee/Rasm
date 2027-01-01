using System.Collections.Generic;
using Grasshopper2.Animation;
using Grasshopper2.Bake;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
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

internal interface IDeclaredHost : IAnimatableObject, IStateHost, IBakeAware {
    public ComponentHost Host { get; }
    public BoundingBox ParameterBounds { get; }

    bool IAnimatableObject.CanAnimate => Host.Animates;

    Fin<StateSource<TState>> IStateHost.State<TState>() => Host.State<TState>();
    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode) => Host.Baked(context, mode);
    long IAnimatableObject.SuggestedFrameCount(IObjectState start, IObjectState end) => Host.Frames(start, end);
    IObjectState IAnimatableObject.GetCurrentState(out IObjectState lowest, out IObjectState highest) => Host.Current(out lowest, out highest);
    IObjectState IAnimatableObject.Animate(IObjectState start, IObjectState end, long currentFrame, long totalFrames) => Host.Posed(start, end, currentFrame, totalFrames);
}

internal interface IDeclaredHost<TDefinition> : IDeclaredHost, ICustomIoId, IPinCushion where TDefinition : IDefined<ObjectDefinition> {
    private static readonly ComponentDefinition s_definition = (ComponentDefinition)ObjectDeclaration<TDefinition>.Definition;
    private static readonly PortSet s_ports = s_definition.Layout.ThrowIfFail();
    private static readonly Nomen s_label = ObjectDeclaration<TDefinition>.Label;
    private static readonly Version? s_version = typeof(TDefinition).Assembly.GetName().Version;

    Guid ICustomIoId.CustomIoId => s_definition.Id;
    IEnumerable<Guid> IPinCushion.SupportedPins => s_ports.Pins;

    internal sealed class Modular : ModularComponent, IDeclaredHost<TDefinition> {
        public ComponentHost Host { get; }

        public Modular() : base(s_label) => Host = new(this, s_definition, s_ports);

        public Modular(IReader reader) : base(ParameterLayout.Readable(reader, s_version)) => Host = new(this, s_definition, s_ports, s_label);

        protected override IIcon IconInternal => ObjectDeclaration<TDefinition>.Icon(() => base.IconInternal);
        public override bool DisplayCapable => Host.Displays(base.DisplayCapable);

        public override void Store(IWriter writer) {
            base.Store(writer);
            _ = ParameterLayout.Stamped(writer, s_version);
        }

        // --- [PARAMETERS]

        protected override void AddInputs(ModularInputAdder inputs) => _ = ParameterLayout.Added(this, s_ports.Parameters, parameter => inputs.RegularAdder.Add(parameter, parameter.Requirement));
        protected override void AddOutputs(ModularOutputAdder outputs) => _ = ParameterLayout.Added(this, s_ports.Outputs, parameter => outputs.RegularAdder.Add(parameter));
        public override void VariableParameterMaintenance() => _ = ParameterLayout.Matched(this, s_ports);

        // --- [SOLVES]

        protected override SolutionData ComputeInternal(Solution solution, CallStack stack) => Host.Compute(solution, stack, base.ComputeInternal, label => Label = label);
        protected override void Process(IDataAccess access) => _ = Host.Ran(access);
        protected override void Process(IDataAccess[] iterations, CancellationToken token) => _ = Host.Ran(iterations, base.Process, token);
        protected override void BeforeProcess(Solution solution) => _ = Host.Collecting(solution);
        protected override void PreProcess(Solution solution) => _ = Host.Starting(solution);
        protected override void PostProcess(Solution solution, FleetingCustomData customData) => _ = Host.Finished(solution, customData);
        protected override ITree PostProcessTree(ITree tree, int index, Solution solution) => Host.Tree(tree, index, solution);

        // --- [DISPLAY]

        protected override IAttributes CreateAttributes() => s_definition.Bodied(base.CreateAttributes, ViewportWidget.Bodies(s_ports));
        public BoundingBox ParameterBounds => base.DisplayBounds();
        public override BoundingBox DisplayBounds() => Host.Bounds(ParameterBounds);

        public override void UpdateDisplay(SolutionData data, DisplayRules rules, CancellationToken token)
            => _ = Host.Cache(data, rules, base.UpdateDisplay, token);

        protected override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) => _ = Host.Displayed(result, bag, base.PopulateDisplay, token);
        public override void AppendToInputPanel(InputPanel panel) => _ = Host.Panelled(panel, base.AppendToInputPanel);
    }

    internal sealed class Variable : Component, IDeclaredHost<TDefinition> {
        public ComponentHost Host { get; }

        public Variable() : base(s_label) => Host = new(this, s_definition, s_ports);

        public Variable(IReader reader) : base(ParameterLayout.Readable(reader, s_version)) => Host = new(this, s_definition, s_ports, s_label);

        protected override IIcon IconInternal => ObjectDeclaration<TDefinition>.Icon(() => base.IconInternal);
        public override bool DisplayCapable => Host.Displays(base.DisplayCapable);

        public override void Store(IWriter writer) {
            base.Store(writer);
            _ = ParameterLayout.Stamped(writer, s_version);
        }

        // --- [PARAMETERS]

        protected override void AddInputs(InputAdder inputs) => _ = ParameterLayout.Added(this, s_ports.Parameters, parameter => inputs.Add(parameter, parameter.Requirement));
        protected override void AddOutputs(OutputAdder outputs) => _ = ParameterLayout.Added(this, s_ports.Outputs, parameter => outputs.Add(parameter));
        public override bool CanCreateParameter(Side side, int index) => Insertion(side, index).IsSome;

        public override bool CanRemoveParameter(Side side, int index)
            => side is Side.Input && Host.Layout.Groups.Exists(group => group.Items.Count > group.Repeat.Minimum && group.Items.Exists(at => at == index));

        public override void DoCreateParameter(Side side, int index, ActionList undo)
            => _ = Insertion(side, index)
                .Bind(group => ParameterLayout.Vacancies(group.Port, group.Items.Map(at => PortCodec.Keyed(Parameters.Input(at)).Index), 1).Head)
                .ToFin(Fault.Of(RhinoReason.OutOfRange, (side, index)))
                .Bind(ParameterLayout.Created)
                .Match(Succ: parameter => fun(() => Parameters.AddInput(parameter, index, undo))(), Fail: static error => Session.Failed(error));

        public override void DoRemoveParameter(Side side, int index, ActionList undo)
            => _ = Fault.Unless(CanRemoveParameter(side, index), RhinoReason.OutOfRange, (side, index))
                .Match(Succ: _ => fun(() => base.DoRemoveParameter(side, index, undo))(), Fail: static error => Session.Failed(error));

        public override void VariableParameterMaintenance() => _ = ParameterLayout.Matched(this, s_ports);

        private Option<(Port Port, Seq<int> Items)> Insertion(Side side, int index)
            => side is Side.Input ? Host.Layout.Groups.Find(group => group.Items.Count < group.Repeat.Maximum
                    && (group.Items.IsEmpty ? index == group.Start : group.Items.Exists(at => index == at || index == at + 1)))
                .Map(static group => (group.Port, group.Items)) : None;

        // --- [SOLVES]

        protected override SolutionData ComputeInternal(Solution solution, CallStack stack) => Host.Compute(solution, stack, base.ComputeInternal, label => Label = label);
        protected override void Process(IDataAccess access) => _ = Host.Ran(access);
        protected override void Process(IDataAccess[] iterations, CancellationToken token) => _ = Host.Ran(iterations, base.Process, token);
        protected override void BeforeProcess(Solution solution) => _ = Host.Collecting(solution);
        protected override void PreProcess(Solution solution) => _ = Host.Starting(solution);
        protected override void PostProcess(Solution solution, FleetingCustomData customData) => _ = Host.Finished(solution, customData);
        protected override ITree PostProcessTree(ITree tree, int index, Solution solution) => Host.Tree(tree, index, solution);

        // --- [DISPLAY]

        protected override IAttributes CreateAttributes()
            => (s_definition.Body + ViewportWidget.Bodies(s_ports)) switch {
                { IsEmpty: true } => base.CreateAttributes(),
                var bodies => new VariableBodyAttributes(this, bodies),
            };

        public BoundingBox ParameterBounds => base.DisplayBounds();
        public override BoundingBox DisplayBounds() => Host.Bounds(ParameterBounds);

        public override void UpdateDisplay(SolutionData data, DisplayRules rules, CancellationToken token)
            => _ = Host.Cache(data, rules, base.UpdateDisplay, token);

        protected override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) => _ = Host.Displayed(result, bag, base.PopulateDisplay, token);
        public override void AppendToInputPanel(InputPanel panel) => _ = Host.Panelled(panel, base.AppendToInputPanel);
    }
}
