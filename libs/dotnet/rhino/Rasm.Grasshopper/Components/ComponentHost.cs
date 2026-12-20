using System.Runtime.CompilerServices;
using Grasshopper2.Animation;
using Grasshopper2.Bake;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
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
using Rasm.Skia.Editing;
using Rhino;

namespace Rasm.Grasshopper.Components;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class ComponentHost {
    internal Component Owner { get; }
    internal PortSet Ports { get; }
    internal HashMap<string, WidgetInstances> Widgets => _widgets.Value;

    private readonly ComponentDefinition _definition;
    private readonly Lazy<HashMap<string, WidgetInstances>> _widgets;
    private readonly Ref<HashMap<Name, int>> _selections;
    private readonly ConditionalWeakTable<Solution, ComponentRun> _runs = [];
    private readonly Atom<Option<PoseFrame>> _pose = Atom(Option<PoseFrame>.None);
    private readonly Atom<Option<(Document Document, SolutionData Result, DisplayRules Baseline, DisplayRules Rules)>> _widgetRules =
        Atom(Option<(Document, SolutionData, DisplayRules, DisplayRules)>.None);

    internal ComponentHost(Component owner, ComponentDefinition definition, PortSet ports, bool created) {
        (Owner, _definition, Ports) = (owner, definition, ports);
        _selections = Ref(Selections);
        _widgets = new(() => toHashMap(ports.Inputs
            .Choose(static port => port.Placement is Placement.Viewport { Widget: var widget } ? Some((Port: port, Widget: widget)) : None)
            .Map((row, display) => (row.Port.Key.ToString(), row.Widget.Shown(owner, row.Port, display, _pose)))));
        _ = created ? Initialized() : unit;
        _ = owner is ModularComponent modular ? ParameterLayout.Remembered(modular) : unit;
        _ = definition.Attach(owner, () =>
            from cleared in Scopes.Released(_pose.SwapIO(static _ => None).Map(unit))
            from chosen in Choosing
            from shown in WidgetsAttached
            select unit);
    }

    private Unit Initialized() {
        Owner.Threading = _definition.Threading;
        Owner.IconMode = _definition.IconMode;
        Seq<IParameter> parameters = [.. Owner.Parameters.Inputs, .. Owner.Parameters.Outputs];
        return _definition.Mixing.Applied(Owner, key => parameters.Find(parameter => Wire.Keyed(parameter) == key)
            .Map(static parameter => parameter.InstanceId).IfNone(Guid.Empty));
    }

    // --- [CASES]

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

    private Seq<(Name Key, AbstractParameter Input, IParameter<int> Typed)> Choosers
        => Ports.CaseChoosers.IsEmpty ? [] : toSeq(Owner.Parameters.Inputs).Choose(parameter => (Wire.Keyed(parameter), parameter) switch {
            (var key, IParameter<int> typed and AbstractParameter input) when Ports.CaseChoosers.Contains(key) && !input.IsDriven() && typed.PersistentData.LeafCount <= 1
                => Some((key, input, typed)),
            _ => None,
        });

    private HashMap<Name, int> Selections
        => toHashMap(Choosers.Choose(row => toSeq(row.Typed.PersistentData.NonNullItems).Head
            .Filter(index => row.Typed.Presets.FindByValue(index) is not null).Map(index => (row.Key, index))));

    private IO<Unit> Choose(ModularComponent owner, Option<ActionList> actions)
        => from choices in IO.lift(() => Selections)
           from previous in _selections.Exchange(_ => choices)
           from revealed in when(!choices.Equals(previous), IO.lift(() => Revealed(owner, previous, choices, actions))).As()
           select unit;

    private Unit Revealed(ModularComponent owner, HashMap<Name, int> previous, HashMap<Name, int> choices, Option<ActionList> group) {
        ModularList inputs = owner.ModularInputs;
        ActionList actions = group.IfNone(static () => new ActionList());
        _ = toSeq(inputs.AllParameters).Choose((index, parameter) => Ports.CaseInputs.Find(Wire.Keyed(parameter))
                .Filter(branches => branches.Exists(branch => branch.Exists(row => choices.Find(row.Chooser) != previous.Find(row.Chooser))))
                .Bind(branches => Visible(branches, choices))
                .Filter(shown => shown != inputs.IsVisible(index))
                .Map(shown => (Index: index, Shown: shown)))
            .Strict().Iter(row => ParameterLayout.Toggled(inputs, row.Index, row.Shown, actions));
        return group.IsNone && actions.Count > 0
            ? fun(() => owner.AddUndoRecord(actions.ToRecord(new VerbNoun(nameof(Choose), owner.Nomen.Name))))()
            : unit;
    }

    private static Option<bool> Visible(Seq<Seq<(Name Chooser, int Index)>> branches, HashMap<Name, int> choices)
        => branches.Fold((bool?)false, (visible, branch) => visible | branch.Fold((bool?)true, (matches, row) => matches
                & choices.Find(row.Chooser).Match(Some: index => (bool?)(index == row.Index), None: static () => null))) is bool known
            ? Some(known) : None;

    private Seq<BarItem> CaseRows => Choosers.Map<BarItem>(static row => CaseRow(row.Input, row.Typed)).Strict();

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

    // --- [SOLVES]

    internal SolutionData Compute(Solution solution, CallStack stack, Func<Solution, CallStack, SolutionData> compute, Action<string> label) {
        using EnvIO environment = EnvIO.New(token: solution.Token);
        ComponentRun run = Opened(solution, environment);
        _runs.Add(solution, run);
        try {
            return Settled(solution, run, compute(solution, stack), label);
        } finally {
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
        _ = run.Ready.Match(Succ: _ => run.Publish(result.CustomData), Fail: _ => Suppressed(result, run.Layout));
        _ = run.Document.Iter(model => result.CustomData.Set(nameof(ComponentRun), model.RuntimeSerialNumber));
        _ = run.Notices.Iter(result.AddMessage);
        return Owner.State.RelevantId == solution.Id ? fun(label)(run.Caption).Return(result) : result;
    }

    private static Unit Suppressed(SolutionData result, ParameterLayout layout) {
        result.CustomData.Set(nameof(ComponentRun.Ready), false);
        return layout.Outputs.Iter(parameter => result.SetTree(parameter.InstanceId,
            result.Tree(parameter.InstanceId) is { } tree ? tree.WithoutPaths(tree.Paths) : Garden.ITreeEmpty()));
    }

    private Option<ComponentRun> Live(Solution solution) => _runs.TryGetValue(solution, out ComponentRun? run) ? Some(run) : None;

    internal Unit Ran(IDataAccess access)
        => Live(access.Solution).Filter(static run => run.Ready.IsSucc).Iter(run => {
            using EnvIO environment = EnvIO.New(token: access.Solution.Token);
            _ = Solved(new Solving(this, run, access, environment, new IterationWrites()));
        });

    internal Unit Ran(IDataAccess[] iterations, Action<IDataAccess[], CancellationToken> process, CancellationToken token)
        => toSeq(iterations).Head.Bind(first => Live(first.Solution)).Filter(static run => run.Ready.IsSucc).Iter(run => {
            Unit Process() => Ports.IsWhole ? Whole(run, iterations) : fun(process)(iterations, token);
            _ = Owner.Threading is ThreadingState.UiSingleThreaded && (Ports.IsWhole || iterations.Length is 1)
                ? Eto.Forms.Application.Instance.Invoke(Process) : Process();
        });

    private Unit Whole(ComponentRun run, IDataAccess[] iterations) {
        using EnvIO environment = EnvIO.New(token: iterations[0].Solution.Token);
        IterationWrites writes = new();
        Seq<(int Index, ITree? NullableItems)> required = run.Layout.Inputs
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

    internal ITree Tree(ITree tree, int index, Solution solution)
        => Live(solution).Map(run => {
            ITree output = run.Shaped(index, tree);
            return run.Layout.Results.Find(index).Map(port => run.Step(() => _definition.Phases.Tree(port, output)).IfFail(output)).IfNone(output);
        }).IfNone(tree);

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
            .Iter(held => ignore(_widgetRules.Swap(_ => Conversions.Present(!ReferenceEquals(rules, held.Baseline), (held.Document, result, held.Baseline, rules ?? DisplayRules.Empty)))));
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

    internal Unit Displayed(SolutionData result, DisplayBag bag, Action<SolutionData, DisplayBag, CancellationToken> populate, CancellationToken token)
        => Optional(result).Filter(held => !token.IsCancellationRequested && Owner.State.CurrentId == held.Id)
            .Iter(held => Drawn(held, bag, populate, token));

    private Unit Drawn(SolutionData result, DisplayBag bag, Action<SolutionData, DisplayBag, CancellationToken> populate, CancellationToken token) {
        populate(result, bag, token);
        _ = _definition.Display.Filter(_ => !result.CustomData.Get(nameof(ComponentRun.Ready), out bool accepted) || accepted)
            .Iter(display => display(result, bag, token));
        return result.CustomData.Get(nameof(IterationPreview), out Seq<IterationPreview> previews)
            ? previews.TakeWhile(_ => !token.IsCancellationRequested).Iter(preview => preview.Draw(bag, token)) : unit;
    }

    // --- [ANIMATION]

    internal bool Animates => Owner.Activity is ObjectActivity.Enabled && (Ports.Timed || toSeq(Widgets.Values).Exists(static widget => widget.Animates));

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
        return toSeq(group).Choose(row => row.Port.Row(Owner)).Iter(panel.Add);
    }
}
