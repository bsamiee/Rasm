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
        => Host.Cache(result, rules, token, base.UpdateDisplay);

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
            .Map(parameter => fun(() => Parameters.AddInput(parameter, index, undo))())
            .IfFail(static error => Session.Failed(error));

    public override void DoRemoveParameter(Side side, int index, ActionList undo)
        => _ = Fault.Unless(CanRemoveParameter(side, index), RhinoReason.OutOfRange, (side, index))
            .Map(_ => fun(() => base.DoRemoveParameter(side, index, undo))()).IfFail(static error => Session.Failed(error));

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
        => Host.Cache(result, rules, token, base.UpdateDisplay);

    protected override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) => _ = Host.Displayed(result, bag, base.PopulateDisplay, token);

    string[] IBakeAware.BakeShapes(BakeContext context, BakeUpdateMode mode) => Host.Baked(context, mode);

    public override void AppendToInputPanel(InputPanel panel) => _ = Host.Panelled(panel, base.AppendToInputPanel);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class ComponentHost {
    private const string ShownKey = "Port.Shown";

    private readonly Lock _visibility = new();
    private HashMap<Name, int> _selections;

    internal Component Owner { get; }
    internal PortSet Ports { get; }
    internal HashMap<string, WidgetInstances> Widgets => _widgets.Value;

    private readonly ComponentDefinition _definition;
    private readonly Lazy<HashMap<string, WidgetInstances>> _widgets;
    private readonly ConditionalWeakTable<Solution, ComponentRun> _runs = [];
    private readonly Atom<Option<PoseFrame>> _pose = Atom(Option<PoseFrame>.None);
    private readonly Atom<Option<(Document Document, SolutionData Result, DisplayRules Baseline, DisplayRules Rules)>> _widgetRules =
        Atom(Option<(Document, SolutionData, DisplayRules, DisplayRules)>.None);

    internal ComponentHost(Component owner, ComponentDefinition definition, PortSet ports) {
        (Owner, _definition, Ports) = (owner, definition, ports);
        _widgets = new(() => toHashMap(ports.Inputs
            .Choose(static port => port.Placement is Placement.Viewport { Widget: var widget } ? Some((Port: port, Widget: widget)) : None)
            .Map((row, display) => (row.Port.Key.ToString(), row.Widget.Shown(owner, row.Port, display, _pose)))));
        _ = (definition with {
            Attached = held => from attached in definition.Attached(held)
                               from cleared in Scopes.Released(_pose.SwapIO(static _ => None).Map(unit))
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
        => (port, parameter) => port.Placement is Placement.Optional option
            ? fun(option.Hidden ? hidden : shown)(parameter, option.Category, option.Colour.IfNone(OpenColor.Gray6))
            : fun(regular)(port, parameter);

    internal static Unit Added(Component owner, Seq<Port> ports, Func<Port, IParameter, Unit> add)
        => ports.Bind(static port => port.Placement is Placement.Repeated repeat
                ? toSeq(Enumerable.Range(0, repeat.Minimum)).Map(port.RepeatedItem)
                : Seq(port))
            .Iter(port => ignore(port.Wire.Parameter(port).Map(parameter => add(port, parameter))
                .IfFail(error => Session.Failed(Fault.Of(RhinoReason.Declined, (owner.Nomen.Name, port.Key), inner: error)))));

    internal static Unit Matched(Component owner, PortSet ports) {
        ComponentParameters parameters = owner.Parameters;
        _ = Reconciled(ports.Parameters, toSeq(parameters.Inputs).Strict(),
            (parameter, index) => parameters.AddInput(parameter, index, ActionList.Empty),
            parameter => parameters.RemoveInput(parameter, ActionList.Empty), parameters.IndexOfInput,
            resize: owner is not ModularComponent { ModularInputs: not null });
        return Reconciled(ports.Outputs, toSeq(parameters.Outputs).Strict(),
            (parameter, index) => parameters.AddOutput(parameter, index, ActionList.Empty),
            parameter => parameters.RemoveOutput(parameter, ActionList.Empty), parameters.IndexOfOutput,
            resize: owner is not ModularComponent { ModularOutputs: not null });
    }

    private static Unit Reconciled(Seq<Port> ports, Seq<IParameter> held, Action<IParameter, int> add, Action<IParameter> remove, Func<IParameter, int> locate, bool resize) {
        Seq<(IParameter Parameter, Name Key)> existing = held.Map(static parameter => (parameter, Wire.Keyed(parameter))).Strict();
        ILookup<Name, (IParameter Parameter, Name Key)> keys = existing.ToLookup(static row => row.Key);
        ILookup<string, (IParameter Parameter, Name Key)> names = existing.ToLookup(static row => row.Parameter.Nomen.Name, StringComparer.Ordinal);
        ILookup<string, (IParameter Parameter, Name Key)> indexed = existing.Where(static row => row.Key.IsIndexed)
            .ToLookup(static row => row.Key.Label, StringComparer.Ordinal);
        FrozenSet<Name> current = ports.Select(static port => port.Key).ToFrozenSet();
        (LanguageExt.HashSet<Guid> used, Seq<(Port Port, Option<IParameter> Match)> matches) = ports.Fold(
            (Used: LanguageExt.HashSet<Guid>.Empty, Matches: Seq<(Port Port, Option<IParameter> Match)>()),
            (state, port) => {
                bool Available((IParameter Parameter, Name Key) row) => !state.Used.Contains(row.Parameter.InstanceId) && port.Wire.Fits(row.Parameter)
                    && (row.Key == port.Key || !current.Contains(row.Key));
                Seq<(Port Port, Option<IParameter> Match)> rows = port.Placement is Placement.Repeated repeat
                    ? Repeated(port, repeat, toSeq(indexed[port.Key.Label].Concat(port.Formerly.SelectMany(former => indexed[former.Label]))
                        .Where(Available).DistinctBy(static row => row.Key.Index)).Strict())
                    : Seq((port, Optional(keys[port.Key].Concat(port.Formerly.SelectMany(key => keys[key]))
                        .Concat(names[port.Nomen.Name].Where(static row => row.Key == Name.Empty)).FirstOrDefault(Available).Parameter)));
                return (rows.Choose(static row => row.Match).Fold(state.Used, static (taken, parameter) => taken.Add(parameter.InstanceId)), state.Matches + rows);
            });
        return matches.Traverse(row => row.Match.Match(
            Some: parameter => Fin.Succ((row.Port, Parameter: (IParameter?)parameter, Insert: false)),
            None: () => resize ? row.Port.Wire.Parameter(row.Port).Map(parameter => (row.Port, Parameter: (IParameter?)parameter, Insert: true))
                : Fin.Succ((row.Port, Parameter: (IParameter?)null, Insert: false))))
            .As().Map(planned => {
                if (resize) _ = held.Filter(parameter => !used.Contains(parameter.InstanceId)).Iter(remove);
                return ignore(planned.Fold(0, (index, row) => row.Parameter switch {
                    null => index,
                    var parameter when row.Insert => fun(() => {
                        _ = Optional(row.Port.Placement as Placement.Optional).Iter(option => {
                            parameter.CustomValues.Set(ModularComponent.__Optional, true);
                            parameter.CustomValues.Set(ModularComponent.__HideByDefault, option.Hidden);
                            parameter.CustomValues.Set(ModularComponent.__Category, option.Category);
                            parameter.CustomValues.Set(ModularComponent.__Colour, option.Colour.IfNone(OpenColor.Gray6));
                            parameter.CustomValues.Set(ShownKey, !option.Hidden);
                        });
                        add(parameter, index);
                    })().Return(index + 1),
                    var parameter => fun(() => {
                        parameter.ModifyNameAndInfo(row.Port.Nomen.Name, row.Port.Nomen.Info);
                        parameter.FallbackName = row.Port.Code;
                        parameter.Requirement = row.Port.Requirement;
                        parameter.AccessVariability = row.Port.Variability;
                        parameter.CustomValues.Set(Wire.KeyName, row.Port.Key.ToString());
                        if (parameter is AbstractParameter typed && !AcceptsAccess(row.Port, typed.Access)) typed.OverrideAccess(row.Port.Access, expire: false);
                    })().Return(locate(parameter) + 1),
                }));
            }).IfFail(static error => Session.Failed(error));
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

    internal ComponentHost Shown(ModularComponent owner) {
        _ = Seq(owner.ModularInputs, owner.ModularOutputs).Iter(static list => {
            _ = toSeq(list.OptionalParameters)
                .Map(parameter => (Index: list.IndexOf(parameter), Parameter: parameter))
                .Iter(row => (row.Parameter.CustomValues.Get(ShownKey, list.IsVisible(row.Index)) ? (Action<int, ActionList?>)list.Show : list.Hide)(row.Index, null));
            list.Shown += static (_, args) => args.Parameter.CustomValues.Set(ShownKey, value: true);
            list.Hidden += static (_, args) => args.Parameter.CustomValues.Set(ShownKey, value: false);
        });
        if (!Ports.CaseInputs.IsEmpty) {
            _selections = Selections(owner);
            void Choose(object? sender, SolutionIdEventArgs args)
                => _ = Try.lift(() => Chosen(owner)).Run().IfFail(static error => Session.Failed(error));

            if (owner.Document is { } document) document.Solution.SolutionAboutToStart += Choose;
            owner.DocumentChanged += (_, args) => {
                if (args.OldDocument is { } prior) prior.Solution.SolutionAboutToStart -= Choose;
                if (args.NewDocument is { } current) current.Solution.SolutionAboutToStart += Choose;
            };
        }

        return this;
    }

    internal Unit Assigned(ActionList actions) => Owner is ModularComponent owner && !Ports.CaseInputs.IsEmpty ? Chosen(owner, actions) : unit;

    private HashMap<Name, int> Selections(ModularComponent owner)
        => Ports.CaseChoosers.IsEmpty ? default : toHashMap(toSeq(owner.Parameters.Inputs)
            .Choose(parameter => (Wire.Keyed(parameter), parameter) switch {
                (var key, IParameter<int> typed and AbstractParameter input) when Ports.CaseChoosers.Contains(key)
                    && !input.IsDriven() && typed.PersistentData.LeafCount == 1
                    => toSeq(typed.PersistentData.NonNullItems).Head.Filter(index => typed.Presets.FindByValue(index) is not null).Map(index => (key, index)),
                _ => None,
            }));

    private Unit Chosen(ModularComponent owner, ActionList? group = null) {
        lock (_visibility) {
            HashMap<Name, int> choices = Selections(owner);
            if (choices.Equals(_selections)) return unit;

            HashMap<Name, int> previous = _selections;
            _selections = choices;
            ModularList inputs = owner.ModularInputs;
            ActionList actions = group ?? new ActionList();
            _ = toSeq(inputs.AllParameters).Choose((index, parameter) => Ports.CaseInputs.Find(Wire.Keyed(parameter))
                .Filter(branches => branches.Exists(branch => branch.Exists(row => choices.Find(row.Chooser) != previous.Find(row.Chooser))))
                .Bind(branches => Visible(branches, choices))
                .Filter(shown => shown != inputs.IsVisible(index))
                .Map(shown => (Index: index, Shown: shown)))
                .Strict().Iter(row => (row.Shown ? (Action<int, ActionList?>)inputs.Show : inputs.Hide)(row.Index, actions));
            return group is null && actions.Count > 0
                ? fun(() => owner.AddUndoRecord(actions.ToRecord(new VerbNoun("Choose", owner.Nomen.Name))))()
                : unit;
        }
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
        DropDown<int> choice = new(input.Nomen, chosen => {
            if (input.Document is { } document && !input.IsDriven() && typed.PersistentData.LeafCount <= 1) {
                Tree<int> tree = typed.PersistentData;
                Tree<int> updated = toSeq(tree.EnumerateLeaves()).Head.Map(leaf => tree.WithSite(leaf.Site,
                    leaf.Pear?.WithItem(chosen) ?? Garden.Pear(chosen))).IfNone(() => Garden.TreeFromList([chosen]));
                _ = Session.Run(DocumentEdit.Apply(document, ("Choose", input.Nomen.Name), new DocumentEdit.Assign(input, updated)).Map(unit))
                    .IfFail(static error => Session.Failed(error));
            }
        });
        _ = toSeq(typed.Presets.AllPresets).Iter(preset => choice.AddOption(preset.Value,
            new Nomen(Conversions.Present(preset.Info).IfNone(preset.Name), input.Nomen.Info)));
        _ = toSeq(typed.PersistentData.NonNullItems).Head.Iter(value => ignore(choice.SetValue(value)));
        return choice;
    }

    // --- [VARIABLE_INPUTS]

    internal Seq<(Port Port, Placement.Repeated Repeat, Seq<int> Indices, int Start)> Groups {
        get {
            Seq<(Name Key, int Index)> inputs = toSeq(Owner.Parameters.Inputs)
                .Map(static (parameter, index) => (Wire.Keyed(parameter), index)).Strict();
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
                FrozenSet<Name> keys = group.Indices.Select(at => Wire.Keyed(Owner.Parameters.Input(at))).ToFrozenSet();
                return group.Port.RepeatedItem(Enumerable.Range(0, keys.Count + 1).First(number => !keys.Contains(group.Port.Key.WithIndex(number))));
            });

    // --- [SOLVES]

    internal SolutionData Compute(Solution solution, CallStack stack, Func<Solution, CallStack, SolutionData> compute, Action<string> label) {
        using EnvIO environment = EnvIO.New(token: solution.Token);
        Option<PoseFrame> pose = _pose.Value.Filter(sample => sample.Holds(solution.Document));
        bool bound = Solutions.TryContext(solution, out var context);
        Option<NativePlayback> native = bound ? None : Animations.NativeFrame(solution.Document);
        Option<AnimationFrame> frame = Optional(context.Frame) || native.Map(static sample => sample.Frame) || pose.Bind(static sample => Optional(sample.Frame));
        Option<RhinoDoc> model = Optional(context.Model) || native.Match(
            Some: static sample => sample.Model.Bind(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))),
            None: () => bound || solution.Mode is SolutionMode.Headless ? None : Optional(RhinoDoc.ActiveDoc));
        ComponentRun run = new(solution, environment, model) {
            Frame = pose,
            Animation = frame,
        };
        _runs.Add(solution, run);
        try {
            SolutionData result = compute(solution, stack);
            _ = _definition.Phases.Accepting.Iter(accept => ignore(run.Ready = run.Ready.Bind(_ => run.Run(() => accept(solution, result)))));
            solution.Token.ThrowIfCancellationRequested();
            _ = run.Ready.Match(
                Succ: _ => toSeq(run.Published.BagContents).Iter(result.CustomData.Add),
                Fail: _ => {
                    result.CustomData.Set(nameof(ComponentRun.Ready), false);
                    return toSeq(Owner.Parameters.Outputs).Iter(parameter => {
                        ITree empty = result.Tree(parameter.InstanceId) is { } tree ? tree.WithoutPaths(tree.Paths) : Garden.ITreeEmpty();
                        result.SetTree(parameter.InstanceId, empty);
                    });
                });
            _ = model.Iter(doc => result.CustomData.Set(nameof(ComponentRun), doc.RuntimeSerialNumber));
            _ = run.Notices.Iter(result.AddMessage);
            if (Owner.State.RelevantId == solution.Id)
                label(run.Ready.IsFail ? string.Empty : string.Join(", ", run.Labels.Value
                    .OrderBy(static entry => entry.Iteration).Select(static entry => entry.Text).Distinct(StringComparer.Ordinal)));
            return result;
        }
        finally {
            _ = _runs.Remove(solution);
        }
    }

    internal Unit Ran(IDataAccess access) => WithRun(access.Solution, run => {
        using EnvIO environment = EnvIO.New(token: access.Solution.Token);
        return Solved(new Solving(this, run, access, environment, new IterationWrites()));
    });

    internal Unit Ran(IDataAccess[] iterations, Action<IDataAccess[], CancellationToken> process, CancellationToken token) {
        if (iterations.Length is 0 || !_runs.TryGetValue(iterations[0].Solution, out ComponentRun? run) || run.Ready.IsFail)
            return unit;

        Unit Process() => Ports.IsWhole
            ? Whole(run, iterations)
            : fun(process)(iterations, token);

        return Owner.Threading is ThreadingState.UiSingleThreaded && (Ports.IsWhole || iterations.Length is 1)
            ? Eto.Forms.Application.Instance.Invoke(Process)
            : Process();
    }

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
        return peers.Head
            .Map(head => Solved(new Solving(this, run, head.Access, environment, writes) { Iterations = peers }))
            .IfNone(unit);
    }

    private Unit Solved(Solving at)
        => Try.lift(() => Ports.Read(at)).Run().Match(
            Succ: arguments => Ports.Apply(at, arguments).Match(Succ: _ => at.Commit(), Fail: error => Rejected(at, error, MessageLevel.Error)),
            Fail: error => Rejected(at, error, MessageLevel.Warning));

    private static Unit Rejected(Solving at, Error error, MessageLevel absent) {
        if (error.IsCancellation || error.Is(Errors.Cancelled)) at.Access.Solution.Cancel();
        return SolveNotice.Reported(at.Access, error, absent);
    }

    // --- [PHASES]

    internal Unit Collecting(Solution solution)
        => WithRun(solution, run => ignore(run.Ready = run.Run(() => _definition.Phases.Collecting(solution))));

    internal Unit Starting(Solution solution) => WithRun(solution, run => {
        Seq<(Name Key, int Index)> inputs = toSeq(Owner.Parameters.Inputs)
            .Map(static (parameter, index) => (Wire.Keyed(parameter), index)).Strict();
        Seq<(Name Key, int Index)> outputs = toSeq(Owner.Parameters.Outputs)
            .Map(static (parameter, index) => (Wire.Keyed(parameter), index)).Strict();
        run.Indices = toHashMap(inputs.Map<((Side, Name), int)>(static row => ((Side.Input, row.Key), row.Index))
            + outputs.Map<((Side, Name), int)>(static row => ((Side.Output, row.Key), row.Index)));
        run.Outputs = toHashMap(Ports.Outputs.Choose(port => run.Indices.Find((Side.Output, port.Key)).Map(index => (index, port))));
        run.Series = toHashMap(toSeq(inputs.Where(static row => row.Key.IsIndexed).GroupBy(static row => row.Key.Label, StringComparer.Ordinal))
            .Map(static group => (new Name(group.Key), toSeq(group.Select(static row => row.Index)).Strict())));
        return ignore(run.Ready = run.Ready.Bind(_ => run.Run(() => _definition.Phases.Starting(solution))));
    });

    internal Unit Finished(Solution solution, FleetingCustomData data)
        => WithRun(solution, run => ignore(run.Ready = run.Ready.Bind(_ => run.Run(() => _definition.Phases.Finished(solution, data)))));

    internal ITree Tree(ITree tree, int index, Solution solution) => WithRun(solution, run => {
        ITree output = run.OutputPaths.Value.Find(index).Map(tree.WithPaths).IfNone(tree);
        return run.Outputs.Find(index).Map(port => {
            Fin<ITree> changed = run.Ready.Bind(_ => run.Run(() => _definition.Phases.Tree(port, output)));
            run.Ready = changed.Map(unit);
            return changed.IfFail(output);
        }).IfNone(output);
    });

    private T WithRun<T>(Solution solution, Func<ComponentRun, T> apply)
        => apply(_runs.GetValue(solution, static _ => throw new InvalidOperationException(nameof(ComponentRun))));

    // --- [DISPLAY]

    internal bool Displays(bool native) => native || _definition.Display.IsSome || Ports.HasPreview || !Widgets.IsEmpty;

    internal BoundingBox Bounds(BoundingBox shown)
        => toSeq(Widgets.Values).Fold(BoundingBox.Union(shown, Owner.DisplayCache?.Clipping ?? BoundingBox.Empty),
            static (box, widget) => BoundingBox.Union(box, widget.Bounds));

    internal bool PreviewReady(Document document, SolutionData? result, uint model)
        => Widgets.IsEmpty || WidgetPreview.Of(Owner, document.Display, Rules(document, result)) is var preview
            && Widgets.Values.All(widget => widget.IsPresented(result, model, preview));

    internal void Cache(SolutionData result, DisplayRules rules, CancellationToken token, Action<SolutionData, DisplayRules, CancellationToken> update) {
        if (result is null || token.IsCancellationRequested)
            return;

        Document? document = Owner.Document;
        DisplayRules? baseline = document?.Display.CurrentRuleSet;
        update(result, rules, token);
        if (!Widgets.IsEmpty && document is not null && baseline is not null && !token.IsCancellationRequested
            && ReferenceEquals(document, Owner.Document) && ReferenceEquals(result, Owner.State.Data)) {
            DisplayRules applied = rules ?? DisplayRules.Empty;
            _ = _widgetRules.Swap(held => ReferenceEquals(applied, baseline) ? None : Some((document, result, baseline, applied)));
        }
    }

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

    internal Unit Displayed(SolutionData result, DisplayBag bag, Action<SolutionData, DisplayBag, CancellationToken> populate, CancellationToken token) {
        if (result is null || token.IsCancellationRequested || Owner.State.CurrentId != result.Id)
            return unit;

        populate(result, bag, token);
        _ = _definition.Display.Filter(_ => !result.CustomData.Get(nameof(ComponentRun.Ready), out bool accepted) || accepted)
            .Iter(display => display(result, bag, token));
        _ = Ports.HasPreview
            ? toSeq(result.CustomData.BagContents.OfType<IterationPreview>().OrderBy(static preview => preview.Index))
                .TakeWhile(_ => !token.IsCancellationRequested).Iter(preview => preview.Draw(bag, token))
            : unit;
        return unit;
    }

    // --- [ANIMATION]

    internal bool Animates => Owner.Activity is ObjectActivity.Enabled && toSeq(Widgets.Values).Exists(static widget => widget.Animates);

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

    internal IObjectState Posed(IObjectState start, IObjectState end, long frame, long total, AnimationFrame? sample = null) {
        IObjectState Restored() {
            _ = _pose.Swap(static _ => None);
            return start;
        }

        WidgetPose Applied(WidgetPose first, WidgetPose last, Document document) {
            _ = Fault.Unless(!toSeq(Widgets.Values).Exists(static widget => widget.Held), RhinoReason.Taken, Owner.InstanceId).ThrowIfFail();
            Animation? native = sample is null ? document.Animations.Running : null;
            AnimationFrame? timed = native is null ? sample : Animations.StageNative(native, frame);
            PoseFrame next = new(document, first, last, PoseFrame.At(frame, total), timed) { Native = native };
            WidgetPose applied = sample is not null ? first
                : Knobs(next).Map(static knobs => WidgetPose.Of(knobs, static knob => knob.Value)).ThrowIfFail();
            _ = _pose.Swap(_ => Some(next));
            return applied;
        }

        if (total <= 0L && Owner.Document?.Animations.Running is { } running)
            Animations.RestoreNative(running);

        return total <= 0L ? Restored()
            : (from document in Optional(Owner.Document)
               from first in WidgetPose.Held(start)
               from last in WidgetPose.Held(end)
               select (IObjectState)Applied(first, last, document)).IfNone(Restored);
    }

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
        return _definition.Panelled(Owner, panel, CaseRows);
    }
}
