using System.Collections.Generic;
using System.Runtime.CompilerServices;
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
using Grasshopper2.UI.Toolbar;
using Grasshopper2.Undo;
using GrasshopperIO;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Ports;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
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
        => Body.Compose(s_definition.Body, ViewportWidget.Body(s_ports.Inputs))
            .Map(body => (IAttributes)new BodyAttributes(base.CreateAttributes(), body)).IfNone(base.CreateAttributes);

    protected override void AddInputs(ModularInputAdder inputs) => _ = ComponentHost.Added(this, s_ports.Parameters, ComponentHost.Inputs(inputs));

    protected override void AddOutputs(ModularOutputAdder outputs) => _ = ComponentHost.Added(this, s_ports.Outputs, ComponentHost.Outputs(outputs));

    public override void VariableParameterMaintenance() => _ = ComponentHost.Matched(this, s_ports);

    protected override SolutionData ComputeInternal(Solution solution, CallStack stack) => Host.Compute(solution, stack, base.ComputeInternal, label => Label = label);

    protected override void Process(IDataAccess access) => _ = Host.Ran(access);

    protected override void Process(IDataAccess[] iterations, CancellationToken token) => _ = Host.Ran(iterations, base.Process, token);

    protected override void BeforeProcess(Solution solution) => _ = Host.Collecting(solution);

    protected override void PreProcess(Solution solution) => _ = Host.Starting(solution);

    protected override void PostProcess(Solution solution, FleetingCustomData customData) => _ = Host.Finished(solution, customData);

    protected override ITree PostProcessTree(ITree tree, int index, Solution solution) => Host.Tree(tree, index, solution);

    public override bool DisplayCapable => Host.Displays(base.DisplayCapable);

    public override BoundingBox DisplayBounds() => Host.Bounds(base.DisplayBounds());

    public override void UpdateDisplay(SolutionData result, DisplayRules rules, CancellationToken token)
        => _ = Host.Cache(result, rules, token, base.UpdateDisplay);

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
        => Body.Compose(s_definition.Body, ViewportWidget.Body(s_ports.Inputs))
            .Map(body => (IAttributes)new VariableBodyAttributes(this, body)).IfNone(base.CreateAttributes);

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
            .Match(Succ: parameter => fun(() => Parameters.AddInput(parameter, index, undo))(), Fail: static error => Session.Failed(error));

    public override void DoRemoveParameter(Side side, int index, ActionList undo)
        => _ = Fault.Unless(CanRemoveParameter(side, index), RhinoReason.OutOfRange, (side, index))
            .Match(Succ: _ => fun(() => base.DoRemoveParameter(side, index, undo))(), Fail: static error => Session.Failed(error));

    public override void VariableParameterMaintenance() => _ = ComponentHost.Matched(this, s_ports);

    protected override SolutionData ComputeInternal(Solution solution, CallStack stack) => Host.Compute(solution, stack, base.ComputeInternal, label => Label = label);

    protected override void Process(IDataAccess access) => _ = Host.Ran(access);

    protected override void Process(IDataAccess[] iterations, CancellationToken token) => _ = Host.Ran(iterations, base.Process, token);

    protected override void BeforeProcess(Solution solution) => _ = Host.Collecting(solution);

    protected override void PreProcess(Solution solution) => _ = Host.Starting(solution);

    protected override void PostProcess(Solution solution, FleetingCustomData customData) => _ = Host.Finished(solution, customData);

    protected override ITree PostProcessTree(ITree tree, int index, Solution solution) => Host.Tree(tree, index, solution);

    public override bool DisplayCapable => Host.Displays(base.DisplayCapable);

    public override BoundingBox DisplayBounds() => Host.Bounds(base.DisplayBounds());

    public override void UpdateDisplay(SolutionData result, DisplayRules rules, CancellationToken token)
        => _ = Host.Cache(result, rules, token, base.UpdateDisplay);

    protected override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) => _ = Host.Displayed(result, bag, base.PopulateDisplay, token);

    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode) => Host.Baked(context, mode);

    public override void AppendToInputPanel(InputPanel panel) => _ = Host.Panelled(panel, base.AppendToInputPanel);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class ComponentHost {
    private const string ShownKey = "Port.Shown";

    internal Component Owner { get; }
    internal PortSet Ports { get; }
    internal HashMap<string, WidgetInstances> Widgets => _widgets.Value;

    private readonly ComponentDefinition _definition;
    private readonly bool _timed;
    private readonly Lazy<HashMap<string, WidgetInstances>> _widgets;
    private readonly Ref<HashMap<Name, int>> _selections;
    private readonly ConditionalWeakTable<Solution, ComponentRun> _runs = [];
    private readonly Atom<Option<PoseFrame>> _pose = Atom(Option<PoseFrame>.None);
    private readonly Atom<Option<(Document Document, SolutionData Result, DisplayRules Baseline, DisplayRules Rules)>> _widgetRules =
        Atom(Option<(Document, SolutionData, DisplayRules, DisplayRules)>.None);

    internal ComponentHost(Component owner, ComponentDefinition definition, PortSet ports) {
        (Owner, _definition, Ports, _timed) = (owner, definition, ports, definition.Timed);
        _selections = Ref(Selections(owner));
        _widgets = new(() => toHashMap(ports.Inputs
            .Choose(static port => port.Placement is Placement.Viewport { Widget: var widget } ? Some((Port: port, Widget: widget)) : None)
            .Map((row, display) => (row.Port.Key.ToString(), row.Widget.Shown(owner, row.Port, display, _pose)))));
        _ = (definition with {
            Attached = held => from attached in definition.Attached(held)
                               from cleared in Scopes.Released(_pose.SwapIO(static _ => None).Map(unit))
                               from chosen in Choosing
                               from shown in WidgetsAttached
                               select unit,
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

    internal static Func<Port, IParameter, Unit> Inputs(ModularInputAdder inputs)
        => Modular((port, parameter) => inputs.RegularAdder.Add(parameter, port.Requirement),
            (parameter, category, colour) => inputs.Add(parameter, category, colour),
            (parameter, category, colour) => inputs.AddHidden(parameter, category, colour));

    internal static Func<Port, IParameter, Unit> Outputs(ModularOutputAdder outputs) => Modular((_, parameter) => outputs.RegularAdder.Add(parameter), outputs.Add, outputs.AddHidden);

    private static Func<Port, IParameter, Unit> Modular(Action<Port, IParameter> regular, Action<IParameter, string, Eto.Drawing.Color> shown,
        Action<IParameter, string, Eto.Drawing.Color> hidden)
        => (port, parameter) => port.Placement switch {
            Placement.Optional option => fun(option.Hidden ? hidden : shown)(parameter, option.Category, option.Colour.IfNone(OpenColor.Gray6)),
            _ => fun(regular)(port, parameter),
        };

    internal static Unit Added(Component owner, Seq<Port> ports, Func<Port, IParameter, Unit> add)
        => ports.Bind(static port => port.Placement is Placement.Repeated repeat
                ? toSeq(Enumerable.Range(0, repeat.Minimum)).Map(port.RepeatedItem)
                : Seq(port))
            .Iter(port => port.Wire.Parameter(port).Match(
                Succ: parameter => add(port, parameter),
                Fail: error => Session.Failed(Fault.Of(RhinoReason.Declined, (owner.Nomen.Name, port.Key), inner: error))));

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
        => from planned in IO.lift(() => Planned(ports, held, resize))
           from removed in IO.lift(() => (resize ? held.Filter(parameter => !planned.Used.Contains(parameter.InstanceId)) : []).Iter(remove))
           from placed in planned.Plan.Fold(IO.pure(0), (next, row) => next.Bind(index => Placed(row, index, add, locate)))
           select unit;

    private static Fin<(Set<Guid> Used, Seq<Placing> Plan)> Planned(Seq<Port> ports, Seq<IParameter> held, bool resize) {
        Seq<(IParameter Parameter, Name Key)> existing = held.Map(static parameter => (parameter, Wire.Keyed(parameter))).Strict();
        ILookup<Name, (IParameter Parameter, Name Key)> keys = existing.ToLookup(static row => row.Key);
        ILookup<string, (IParameter Parameter, Name Key)> names = existing.ToLookup(static row => row.Parameter.Nomen.Name, StringComparer.Ordinal);
        ILookup<string, (IParameter Parameter, Name Key)> indexed = existing.Where(static row => row.Key.IsIndexed)
            .ToLookup(static row => row.Key.Label, StringComparer.Ordinal);
        FrozenSet<Name> current = ports.Select(static port => port.Key).ToFrozenSet();

        Seq<(Port Port, Option<IParameter> Match)> Candidates(Port port, Func<(IParameter Parameter, Name Key), bool> free)
            => port.Placement is Placement.Repeated repeat
                ? Repeated(port, repeat, toSeq(indexed[port.Key.Label].Concat(port.Formerly.SelectMany(former => indexed[former.Label]))
                    .Where(free).DistinctBy(static row => row.Key.Index)).Strict())
                : Seq((port, Optional(keys[port.Key].Concat(port.Formerly.SelectMany(key => keys[key]))
                    .Concat(names[port.Nomen.Name].Where(static row => row.Key == Name.Empty)).FirstOrDefault(free).Parameter)));

        (Set<Guid> Used, Seq<(Port Port, Option<IParameter> Match)> Matches) matched = ports.Fold(
            (Used: Set<Guid>(), Matches: Seq<(Port Port, Option<IParameter> Match)>()),
            (state, port) => Claimed(state, Candidates(port, row => !state.Used.Contains(row.Parameter.InstanceId) && port.Wire.Fits(row.Parameter)
                && (row.Key == port.Key || !current.Contains(row.Key)))));
        return matched.Matches.Traverse(row => row.Match.Match(
                Some: parameter => Fin.Succ<Placing>(new Placing.Kept(row.Port, parameter)),
                None: () => resize
                    ? row.Port.Wire.Parameter(row.Port).Map(Placing (parameter) => new Placing.Added(row.Port, parameter))
                    : Fin.Succ<Placing>(new Placing.Absent())))
            .As().Map(plan => (matched.Used, plan));
    }

    private static (Set<Guid> Used, Seq<(Port Port, Option<IParameter> Match)> Matches) Claimed(
        (Set<Guid> Used, Seq<(Port Port, Option<IParameter> Match)> Matches) state, Seq<(Port Port, Option<IParameter> Match)> rows)
        => (rows.Choose(static row => row.Match).Fold(state.Used, static (taken, parameter) => taken.Add(parameter.InstanceId)), state.Matches + rows);

    private static IO<int> Placed(Placing row, int index, Action<IParameter, int> add, Func<IParameter, int> locate)
        => row switch {
            Placing.Absent => IO.pure(index),
            Placing.Added { Port: var port, Parameter: var parameter } => IO.lift(() => {
                _ = port.Placement switch {
                    Placement.Optional option => Optioned(parameter, option),
                    _ => unit,
                };
                add(parameter, index);
                return index + 1;
            }),
            Placing.Kept { Port: var port, Parameter: var parameter } => IO.lift(() => Refreshed(port, parameter).Return(locate(parameter) + 1)),
        };

    private static Unit Optioned(IParameter parameter, Placement.Optional option) {
        parameter.CustomValues.Set(ModularComponent.__Optional, true);
        parameter.CustomValues.Set(ModularComponent.__HideByDefault, option.Hidden);
        parameter.CustomValues.Set(ModularComponent.__Category, option.Category);
        parameter.CustomValues.Set(ModularComponent.__Colour, option.Colour.IfNone(OpenColor.Gray6));
        parameter.CustomValues.Set(ShownKey, !option.Hidden);
        return unit;
    }

    private static Unit Refreshed(Port port, IParameter parameter) {
        parameter.ModifyNameAndInfo(port.Nomen.Name, port.Nomen.Info);
        parameter.FallbackName = port.Code;
        parameter.Requirement = port.Requirement;
        parameter.AccessVariability = port.Variability;
        parameter.CustomValues.Set(Wire.KeyName, port.Key.ToString());
        return parameter switch {
            AbstractParameter typed when !AcceptsAccess(port, typed.Access) => fun(() => typed.OverrideAccess(port.Access, expire: false))(),
            _ => unit,
        };
    }

    private static Seq<(Port, Option<IParameter>)> Repeated(Port port, Placement.Repeated repeat, Seq<(IParameter Parameter, Name Key)> existing) {
        FrozenSet<int> keys = existing.Select(static row => row.Key.Index).ToFrozenSet();
        int missing = Math.Max(0, repeat.Minimum - existing.Count);
        return existing.Map(row => (port.RepeatedItem(row.Key.Index), Optional(row.Parameter)))
            + toSeq(Enumerable.Range(0, keys.Count + missing)).Filter(index => !keys.Contains(index)).Take(missing)
                .Map(index => (port.RepeatedItem(index), Option<IParameter>.None));
    }

    private static bool AcceptsAccess(Port port, Access access)
        => access == port.Access || (access, port.Variability) is
            (Access.Item, AccessVariability.ItemsAndTwigs or AccessVariability.ItemsAndTrees or AccessVariability.ItemsAndTwigsAndTrees)
            or (Access.Twig, AccessVariability.ItemsAndTwigs or AccessVariability.TwigsAndTrees or AccessVariability.ItemsAndTwigsAndTrees)
            or (Access.Tree, AccessVariability.ItemsAndTrees or AccessVariability.TwigsAndTrees or AccessVariability.ItemsAndTwigsAndTrees);

    // --- [CASES]

    internal ComponentHost Shown(ModularComponent owner) => Seq(owner.ModularInputs, owner.ModularOutputs).Iter(static list => Remembered(list)).Return(this);

    private static Unit Remembered(ModularList list) {
        _ = toSeq(list.OptionalParameters)
            .Map(parameter => (Index: list.IndexOf(parameter), Parameter: parameter))
            .Iter(row => Toggled(row.Parameter.CustomValues.Get(ShownKey, list.IsVisible(row.Index)) ? list.Show : list.Hide, row.Index, actions: null));
        list.Shown += static (_, args) => args.Parameter.CustomValues.Set(ShownKey, value: true);
        list.Hidden += static (_, args) => args.Parameter.CustomValues.Set(ShownKey, value: false);
        return unit;
    }

    private static Unit Toggled(Action<int, ActionList?> toggle, int index, ActionList? actions) => fun(toggle)(index, actions);

    private IO<Unit> Choosing
        => Owner is ModularComponent owner && !Ports.CaseInputs.IsEmpty
            ? from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.Nomen.Name))
              from watched in HostEvent.Of<SolutionIdEventArgs>(handler => document.Solution.SolutionAboutToStart += handler,
                      handler => document.Solution.SolutionAboutToStart -= handler)
                  .Subscribe(_ => ignore(Session.Run(Choose(owner, None))))
              select unit
            : unitIO;

    internal Unit Assigned(ActionList actions)
        => Owner is ModularComponent owner && !Ports.CaseInputs.IsEmpty ? ignore(Session.Run(Choose(owner, Some(actions)))) : unit;

    private HashMap<Name, int> Selections(Component owner)
        => Ports.CaseChoosers.IsEmpty ? default : toHashMap(toSeq(owner.Parameters.Inputs)
            .Choose(parameter => (Wire.Keyed(parameter), parameter) switch {
                (var key, IParameter<int> typed and AbstractParameter input) when Ports.CaseChoosers.Contains(key)
                    && !input.IsDriven() && typed.PersistentData.LeafCount == 1
                    => toSeq(typed.PersistentData.NonNullItems).Head.Filter(index => typed.Presets.FindByValue(index) is not null).Map(index => (key, index)),
                _ => None,
            }));

    private IO<Unit> Choose(ModularComponent owner, Option<ActionList> group)
        => from choices in IO.lift(() => Selections(owner))
           from previous in _selections.Exchange(_ => choices)
           from revealed in when(!choices.Equals(previous), IO.lift(() => Revealed(owner, previous, choices, group))).As()
           select unit;

    private Unit Revealed(ModularComponent owner, HashMap<Name, int> previous, HashMap<Name, int> choices, Option<ActionList> group) {
        ModularList inputs = owner.ModularInputs;
        ActionList actions = group.IfNone(static () => new ActionList());
        _ = toSeq(inputs.AllParameters).Choose((index, parameter) => Ports.CaseInputs.Find(Wire.Keyed(parameter))
                .Filter(branches => branches.Exists(branch => branch.Exists(row => choices.Find(row.Chooser) != previous.Find(row.Chooser))))
                .Bind(branches => Visible(branches, choices))
                .Filter(shown => shown != inputs.IsVisible(index))
                .Map(shown => (Index: index, Shown: shown)))
            .Strict().Iter(row => Toggled(row.Shown ? inputs.Show : inputs.Hide, row.Index, actions));
        return group.IsNone && actions.Count > 0
            ? fun(() => owner.AddUndoRecord(actions.ToRecord(new VerbNoun(nameof(Choose), owner.Nomen.Name))))()
            : unit;
    }

    private static Option<bool> Visible(Seq<Seq<(Name Chooser, int Index)>> branches, HashMap<Name, int> choices)
        => branches.Fold((bool?)false, (visible, branch) => visible | branch.Fold((bool?)true, (matches, row) => matches
                & choices.Find(row.Chooser).Match(Some: index => (bool?)(index == row.Index), None: static () => null))) is bool known
            ? Some(known) : None;

    private Seq<BarItem> CaseRows => Ports.CaseInputs.IsEmpty ? [] : toSeq(Owner.Parameters.Inputs)
        .Choose(parameter => parameter is IParameter<int> typed and AbstractParameter input
                && Ports.CaseChoosers.Contains(Wire.Keyed(parameter)) && !input.IsDriven() && typed.PersistentData.LeafCount <= 1
            ? Some<BarItem>(CaseRow(input, typed)) : None).Strict();

    private static DropDown<int> CaseRow(AbstractParameter input, IParameter<int> typed) {
        DropDown<int> choice = new(input.Nomen, chosen => ignore(Session.Run(Optional(input.Document)
            .Filter(_ => !input.IsDriven() && typed.PersistentData.LeafCount <= 1)
            .Match(
                Some: document => DocumentEdit.Apply(document, (nameof(Choose), input.Nomen.Name),
                    new DocumentEdit.Assign(input, Picked(typed.PersistentData, chosen))).Map(unit),
                None: static () => unitIO))));
        _ = toSeq(typed.Presets.AllPresets).Iter(preset => choice.AddOption(preset.Value,
            new Nomen(Conversions.Present(preset.Info).IfNone(preset.Name), input.Nomen.Info)));
        _ = toSeq(typed.PersistentData.NonNullItems).Head.Iter(value => ignore(choice.SetValue(value)));
        return choice;
    }

    private static Tree<int> Picked(Tree<int> tree, int chosen)
        => toSeq(tree.EnumerateLeaves()).Head
            .Map(leaf => tree.WithSite(leaf.Site, leaf.Pear?.WithItem(chosen) ?? Garden.Pear(chosen)))
            .IfNone(() => Garden.TreeFromList([chosen]));

    // --- [VARIABLE_INPUTS]

    internal Seq<(Port Port, Placement.Repeated Repeat, Seq<int> Indices, int Start)> Groups {
        get {
            ILookup<string, int> indices = toSeq(Owner.Parameters.Inputs)
                .Map(static (parameter, index) => (Key: Wire.Keyed(parameter), Index: index))
                .Where(static row => row.Key.IsIndexed)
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
            .Map(group => Vacant(group.Port, group.Indices.Select(at => Wire.Keyed(Owner.Parameters.Input(at))).ToFrozenSet()));

    private static Port Vacant(Port port, FrozenSet<Name> keys)
        => port.RepeatedItem(Enumerable.Range(0, keys.Count + 1).First(number => !keys.Contains(port.Key.WithIndex(number))));

    // --- [SOLVES]

    internal SolutionData Compute(Solution solution, CallStack stack, Func<Solution, CallStack, SolutionData> compute, Action<string> label) {
        using EnvIO environment = EnvIO.New(token: solution.Token);
        ComponentRun run = Opened(solution, environment);
        _runs.AddOrUpdate(solution, run);
        try {
            return Settled(solution, run, compute(solution, stack), label);
        }
        finally {
            _ = _runs.Remove(solution);
        }
    }

    private ComponentRun Opened(Solution solution, EnvIO environment) {
        Option<PoseFrame> pose = _pose.Value.Filter(sample => sample.Holds(solution.Document));
        (Option<AnimationFrame> Frame, Option<RhinoDoc> Model) source = Solutions.TryContext(solution, out var context)
            ? (Optional(context.Frame), Optional(context.Model))
            : Animations.NativeFrame(solution.Document).Match(
                Some: static sample => (Some(sample.Frame), sample.Model.Bind(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)))),
                None: () => (Option<AnimationFrame>.None, solution.Mode is SolutionMode.Headless ? Option<RhinoDoc>.None : Optional(RhinoDoc.ActiveDoc)));
        return new(solution, environment, source.Model, Owner, Ports) {
            Frame = pose,
            Animation = source.Frame || pose.Bind(static sample => Optional(sample.Frame)),
        };
    }

    private SolutionData Settled(Solution solution, ComponentRun run, SolutionData result, Action<string> label) {
        _ = _definition.Phases.Accepting.Iter(accept => ignore(run.Step(() => accept(solution, result))));
        solution.Token.ThrowIfCancellationRequested();
        _ = run.Ready.Match(Succ: _ => toSeq(run.Published.BagContents).Iter(result.CustomData.Add), Fail: _ => Suppressed(result));
        _ = run.Document.Iter(model => result.CustomData.Set(nameof(ComponentRun), model.RuntimeSerialNumber));
        _ = run.Notices.Iter(result.AddMessage);
        return Owner.State.RelevantId == solution.Id ? fun(label)(run.Caption).Return(result) : result;
    }

    private Unit Suppressed(SolutionData result) {
        result.CustomData.Set(nameof(ComponentRun.Ready), false);
        return toSeq(Owner.Parameters.Outputs).Iter(parameter => result.SetTree(parameter.InstanceId,
            result.Tree(parameter.InstanceId) is { } tree ? tree.WithoutPaths(tree.Paths) : Garden.ITreeEmpty()));
    }

    private Option<ComponentRun> Live(Solution solution) => _runs.TryGetValue(solution, out ComponentRun? run) ? Some(run) : None;

    internal Unit Ran(IDataAccess access) => Live(access.Solution).Filter(static run => run.Ready.IsSucc).Iter(run => Single(run, access));

    internal Unit Ran(IDataAccess[] iterations, Action<IDataAccess[], CancellationToken> process, CancellationToken token)
        => toSeq(iterations).Head.Bind(first => Live(first.Solution)).Filter(static run => run.Ready.IsSucc)
            .Iter(run => Dispatched(run, iterations, process, token));

    private Unit Single(ComponentRun run, IDataAccess access) {
        using EnvIO environment = EnvIO.New(token: access.Solution.Token);
        return Solved(new Solving(this, run, access, environment, new IterationWrites()));
    }

    private Unit Dispatched(ComponentRun run, IDataAccess[] iterations, Action<IDataAccess[], CancellationToken> process, CancellationToken token)
        => Owner.Threading is ThreadingState.UiSingleThreaded && (Ports.IsWhole || iterations.Length is 1)
            ? Eto.Forms.Application.Instance.Invoke(() => Processed(run, iterations, process, token))
            : Processed(run, iterations, process, token);

    private Unit Processed(ComponentRun run, IDataAccess[] iterations, Action<IDataAccess[], CancellationToken> process, CancellationToken token)
        => Ports.IsWhole ? Whole(run, iterations) : fun(process)(iterations, token);

    private Unit Whole(ComponentRun run, IDataAccess[] iterations) {
        using EnvIO environment = EnvIO.New(token: iterations[0].Solution.Token);
        IterationWrites writes = new();
        Seq<(int Index, ITree? NullableItems)> required = toSeq(Owner.Parameters.Inputs)
            .Choose(static (index, parameter) => Conversions.Present(parameter.Requirement is not Requirement.MayBeMissing,
                (Index: index, NullableItems: parameter.Requirement is Requirement.MayBeNull ? parameter.State?.Data?.Tree() : null)))
            .Strict();
        Seq<Solving> peers = toSeq(iterations).Filter(access => access.Index >= 0 && required.ForAll(input =>
                (access.AccessIn(input.Index), input.NullableItems) switch {
                    (Access.Tree, _) => true,
                    (Access.Twig, _) => access.CoverageIn(input.Index).TwigIndex >= 0 && access.GetITwig(input.Index, out _),
                    (Access.Item, var tree) => access.GetIPear(input.Index, out _)
                        || (tree is not null && Coverage.IsValidCoverage(access.CoverageIn(input.Index), tree)),
                    _ => false,
                }))
            .Map(access => new Solving(this, run, access, environment, writes)).Strict();
        return peers.Head.Iter(head => Solved(new Solving(this, run, head.Access, environment, writes) { Iterations = peers }));
    }

    private Unit Solved(Solving at)
        => Try.lift(() => Ports.Read(at)).Run().Match(
            Succ: arguments => Ports.Apply(at, arguments).Match(
                Succ: _ => at.Commit(),
                Fail: error => SolveNotice.Reported(at.Access, error, MessageLevel.Error)),
            Fail: error => SolveNotice.Reported(at.Access, error, MessageLevel.Warning));

    // --- [PHASES]

    internal Unit Collecting(Solution solution) => Live(solution).Iter(run => ignore(run.Step(() => _definition.Phases.Collecting(solution))));

    internal Unit Starting(Solution solution) => Live(solution).Iter(run => ignore(run.Step(() => _definition.Phases.Starting(solution))));

    internal Unit Finished(Solution solution, FleetingCustomData data) => Live(solution).Iter(run => ignore(run.Step(() => _definition.Phases.Finished(solution, data))));

    internal ITree Tree(ITree tree, int index, Solution solution) => Live(solution).Map(run => Reshaped(run, run.Shaped(index, tree), index)).IfNone(tree);

    private ITree Reshaped(ComponentRun run, ITree output, int index)
        => run.Outputs.Find(index).Map(port => run.Step(() => _definition.Phases.Tree(port, output)).IfFail(output)).IfNone(output);

    // --- [DISPLAY]

    internal bool Displays(bool native) => native || _definition.Display.IsSome || Ports.HasPreview || !Widgets.IsEmpty;

    internal BoundingBox Bounds(BoundingBox shown)
        => toSeq(Widgets.Values).Fold(BoundingBox.Union(shown, Owner.DisplayCache?.Clipping ?? BoundingBox.Empty),
            static (box, widget) => BoundingBox.Union(box, widget.Bounds));

    internal bool PreviewReady(Document document, SolutionData? result, uint model)
        => Widgets.IsEmpty || WidgetPreview.Of(Owner, document.Display, Rules(document, result)) is var preview
            && Widgets.Values.All(widget => widget.IsPresented(result, model, preview));

    internal Unit Cache(SolutionData result, DisplayRules rules, CancellationToken token, Action<SolutionData, DisplayRules, CancellationToken> update)
        => Optional(result).Filter(_ => !token.IsCancellationRequested).Iter(held => Updated(held, rules, token, update));

    private Unit Updated(SolutionData result, DisplayRules rules, CancellationToken token, Action<SolutionData, DisplayRules, CancellationToken> update) {
        Option<(Document Document, DisplayRules Baseline)> prior = Optional(Owner.Document)
            .Bind(static document => Optional(document.Display.CurrentRuleSet).Map(baseline => (document, baseline)));
        update(result, rules, token);
        return prior.Filter(held => !Widgets.IsEmpty && !token.IsCancellationRequested
                && ReferenceEquals(held.Document, Owner.Document) && ReferenceEquals(result, Owner.State.Data))
            .Iter(held => ignore(_widgetRules.Swap(_ => Ruled(held.Document, result, held.Baseline, rules ?? DisplayRules.Empty))));
    }

    private static Option<(Document Document, SolutionData Result, DisplayRules Baseline, DisplayRules Rules)> Ruled(
        Document document, SolutionData result, DisplayRules baseline, DisplayRules applied)
        => Conversions.Present(!ReferenceEquals(applied, baseline), (document, result, baseline, applied));

    private IO<Unit> WidgetsAttached
        => Widgets.IsEmpty ? unitIO
            : from document in IO.lift(() => Conversions.Required(Owner.Document, subject: Owner.Nomen.Name))
              let widgets = toSeq(Widgets.Values).Strict()
              from attached in Scopes.Serialized(serialize =>
                  from post in MainLoop.Mailbox<Unit, Unit>(_ => serialize(
                      when(IO.lift(() => ReferenceEquals(Owner.Document, document)), Reconciled(document, widgets)).As().OnMainThread))
                  let display = document.Display
                  let owner = HostEvent.Of<ObjectEventArgs>(handler => Owner.DisplayChanged += handler, handler => Owner.DisplayChanged -= handler)
                      + HostEvent.Of<ObjectEventArgs>(handler => Owner.SelectedChanged += handler, handler => Owner.SelectedChanged -= handler)
                      + HostEvent.Of<ObjectEventArgs>(handler => Owner.ActivityChanged += handler, handler => Owner.ActivityChanged -= handler)
                      + HostEvent.Of<ObjectEventArgs>(handler => Owner.Expired += handler, handler => Owner.Expired -= handler)
                  from watching in (owner.Signal() + WidgetPreview.Changed(display) + HostEvent.Of(_widgetRules).Signal()
                          + HostEvent.Of<ParameterEventArgs>(handler => Owner.Parameters.ParameterDisplayChanged += handler,
                              handler => Owner.Parameters.ParameterDisplayChanged -= handler).Signal()
                          + HostEvent.Of<DocumentStateEventArgs>(handler => document.StateChanged += handler, handler => document.StateChanged -= handler).Signal()
                          + HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler,
                              handler => document.Solution.SolutionStopped -= handler).Signal())
                      .Within(_ => post(unit, unit))
                  from closing in DocumentEvents.Closing.Marks().Within(serial => serialize(
                      Calls.Each(widgets.Map(widget => widget.Closing(serial))).OnMainThread))
                  from initial in post(unit, unit)
                  select (unit, Calls.Each(widgets.Map(static widget => widget.Detached)).OnMainThread
                      >> _widgetRules.SwapIO(static _ => None).Map(unit)))
              select unit;

    private IO<Unit> Reconciled(Document document, Seq<WidgetInstances> widgets)
        => from state in IO.lift(() => Owner.State)
           let preview = WidgetPreview.Of(Owner, document.Display, Rules(document, state.Data))
           from published in Calls.Each(widgets.Map(widget => widget.Published(state.Data, preview)))
           select unit;

    private DisplayRules Rules(Document document, SolutionData? result) {
        DisplayRules baseline = document.Display.CurrentRuleSet;
        return _widgetRules.Value.Filter(held => ReferenceEquals(held.Document, document)
            && ReferenceEquals(held.Result, result) && ReferenceEquals(held.Baseline, baseline)).Map(static held => held.Rules).IfNone(baseline);
    }

    internal Fin<StateSource<TState>> State<TState>() where TState : notnull
        => toSeq(Widgets.Values).Choose(static widget => Optional(widget as WidgetInstances<TState>)).Map(static widget => widget.State).Strict() switch {
            { IsEmpty: true } => Fault.Of(RhinoReason.Missing, (Owner.Nomen.Name, typeof(TState))),
            var sources => StateSource.Merged(sources),
        };

    internal Unit Displayed(SolutionData result, DisplayBag bag, Action<SolutionData, DisplayBag, CancellationToken> populate, CancellationToken token)
        => Optional(result).Filter(held => !token.IsCancellationRequested && Owner.State.CurrentId == held.Id)
            .Iter(held => Drawn(held, bag, populate, token));

    private Unit Drawn(SolutionData result, DisplayBag bag, Action<SolutionData, DisplayBag, CancellationToken> populate, CancellationToken token) {
        populate(result, bag, token);
        _ = _definition.Display.Filter(_ => !result.CustomData.Get(nameof(ComponentRun.Ready), out bool accepted) || accepted)
            .Iter(display => display(result, bag, token));
        return (Ports.HasPreview ? toSeq(result.CustomData.BagContents.OfType<IterationPreview>().OrderBy(static preview => preview.Index)) : [])
            .TakeWhile(_ => !token.IsCancellationRequested).Iter(preview => preview.Draw(bag, token));
    }

    // --- [ANIMATION]

    internal bool Animates => Owner.Activity is ObjectActivity.Enabled && (_timed || toSeq(Widgets.Values).Exists(static widget => widget.Animates));

    private Fin<Seq<Knob>> Knobs(Option<PoseFrame> frame = default)
        => toSeq(Widgets.AsIterable().OrderBy(static row => row.Key, StringComparer.Ordinal))
            .TraverseM(row => row.Value.Knobs(frame)).As().Map(static series => series.Flatten().Strict());

    internal long Frames(IObjectState start, IObjectState end)
        => (from first in WidgetPose.Held(start)
            from last in WidgetPose.Held(end)
            select Knobs().Map(knobs => WidgetPose.Frames(knobs, first, last)).IfFail(static _ => 0L))
            .IfNone(0L);

    internal IObjectState Current(out IObjectState lowest, out IObjectState highest) {
        (WidgetPose Current, WidgetPose Lowest, WidgetPose Highest) poses = Knobs().Map(WidgetPose.Read)
            .IfFail(static _ => (WidgetPose.Empty, WidgetPose.Empty, WidgetPose.Empty));
        (lowest, highest) = (poses.Lowest, poses.Highest);
        return poses.Current;
    }

    internal IObjectState Posed(IObjectState start, IObjectState end, long frame, long total, AnimationFrame? sample = null)
        => total > 0L && !ReferenceEquals(start, end)
            ? (from document in Optional(Owner.Document)
               from first in WidgetPose.Held(start)
               from last in WidgetPose.Held(end)
               select Applied(document, first, last, frame, total, sample)).IfNone(() => Released(start))
            : Restored(start);

    private IObjectState Restored(IObjectState start)
        => Optional(Owner.Document?.Animations.Running).Iter(Animations.RestoreNative).Return(Released(start));

    private IObjectState Released(IObjectState start) => ignore(_pose.Swap(static _ => None)).Return(start);

    private IObjectState Applied(Document document, WidgetPose first, WidgetPose last, long frame, long total, AnimationFrame? sample) {
        _ = Fault.Unless(!toSeq(Widgets.Values).Exists(static widget => widget.Held), RhinoReason.Taken, Owner.InstanceId).ThrowIfFail();
        Animation? native = sample is null ? document.Animations.Running : null;
        PoseFrame next = new(document, first, last, PoseFrame.At(frame, total), native is null ? sample : Animations.StageNative(native, frame)) { Native = native };
        WidgetPose applied = sample is null ? Knobs(next).Map(static knobs => WidgetPose.Of(knobs, static knob => knob.Value)).ThrowIfFail() : first;
        _ = _pose.Swap(_ => Some(next));
        return applied;
    }

    // --- [BAKES]

    internal string[] Baked(BakeContext context, BakeUpdateMode mode)
        => Bake.Shapes(_definition.Bakes, context, mode, toSeq(Owner.Parameters.Outputs)
            .Choose(static parameter => Optional(parameter.State?.Data?.Tree()).Map(tree => (parameter.InstanceId, tree))).Strict());

    // --- [PANELS]

    internal Unit Panelled(InputPanel panel, Action<InputPanel> append) {
        append(panel);
        _ = toSeq(Ports.Inputs.Choose(static port => port.Placement is Placement.Panel { Category: var category } ? Some((Port: port, Category: category)) : None)
            .GroupBy(static row => row.Category, StringComparer.Ordinal)).Iter(group => Categorized(panel, group));
        using IDisposable custom = panel.BeginCategory(Owner.Nomen.Name);
        return _definition.Panelled(Owner, panel, CaseRows);
    }

    private Unit Categorized(InputPanel panel, IGrouping<string, (Port Port, string Category)> group) {
        using IDisposable category = panel.BeginCategory(group.Key);
        return toSeq(group).Choose(row => row.Port.Row(Owner)).Iter(row => panel.AddBar(drawCategoryLabels: false, row));
    }

    // --- [PLANS]

    private closed record Placing {
        internal sealed record Kept(Port Port, IParameter Parameter) : Placing;

        internal sealed record Added(Port Port, IParameter Parameter) : Placing;

        internal sealed record Absent : Placing;
    }
}
