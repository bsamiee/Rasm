using System.Runtime.CompilerServices;
using Eto.Forms;
using Grasshopper2.Animation;
using Grasshopper2.Bake;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Toolbar;
using Grasshopper2.Undo;
using Rasm.Editing;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ComponentHost {
    internal Component Owner { get; }
    internal PortSet Ports { get; }

    private readonly ComponentDefinition _definition;
    private readonly Option<KeptIterations> _kept;
    private readonly Lazy<HashMap<string, WidgetInstances>> _widgets;
    private readonly Atom<HashMap<GrasshopperIO.Name, int>> _selections;
    private readonly ConditionalWeakTable<Solution, ComponentRun> _runs = [];
    private readonly Atom<Option<PoseFrame>> _pose = Atom(Option<PoseFrame>.None);
    private readonly Lock _display = new();
    private readonly Atom<Option<(Document Document, SolutionData Result, DisplayRules Baseline, WidgetPreview Preview)>> _widgetRules =
        Atom(Option<(Document, SolutionData, DisplayRules, WidgetPreview)>.None);

    internal ComponentHost(Component owner, ComponentDefinition definition, PortSet ports, bool created) {
        (Owner, _definition, Ports) = (owner, definition, ports);
        _kept = definition.Keeps(ports) ? Some(new KeptIterations(owner)) : None;
        _selections = Atom(owner.Parameters is null ? HashMap<GrasshopperIO.Name, int>() : Selections);
        _widgets = new(() => toHashMap(ports.Inputs
            .Choose(static port => port.Placement is Placement.Viewport { Widget: var widget } ? Some((Port: port, Widget: widget)) : None)
            .Map(row => (row.Port.Key.ToString(), row.Widget.Shown(owner, row.Port, _pose)))
            + (ports.HasPreview || ports.Outputs.Exists(static port => TypeAssistantServer.FindByType(port.Wire.Item) is IModelParts { Shades: true })
                ? Seq<(string, WidgetInstances)>((GrasshopperIO.Name.Empty.ToString(), new SolvedPreview(owner))) : [])));
        _ = created && owner.Parameters is not null ? Initialized() : unit;
        _ = owner is ModularComponent { ModularInputs: not null } modular ? ParameterLayout.Remembered(modular) : unit;
        _ = owner.Parameters is null ? unit : definition.Attach(owner, () =>
            from cleared in Scopes.Released(_pose.SwapIO(static _ => None).Map(unit))
            from chosen in Choosing
            from shown in WidgetsAttached
            from refining in _kept.Filter(_ => Ports.Refines).Traverse(static kept => kept.Refining).As()
            select unit);
    }

    internal HashMap<string, WidgetInstances> Widgets => _widgets.Value;

    private Unit Initialized() {
        Owner.Threading = _definition.Threading;
        Owner.IconMode = _definition.IconMode;
        Seq<IParameter> parameters = [.. Owner.Parameters.Inputs, .. Owner.Parameters.Outputs];
        return _definition.Mixing.Applied(Owner, key => parameters.Find(parameter => Wire.Keyed(parameter) == key)
            .Map(static parameter => parameter.InstanceId).IfNone(Guid.Empty));
    }

    // --- [CHOICES]

    private IO<Unit> Choosing
        => Owner is ModularComponent owner && !Ports.CaseInputs.IsEmpty
            ? from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.Nomen.Name))
              from watched in HostEvent.Of<SolutionIdEventArgs>(handler => document.Solution.SolutionAboutToStart += handler,
                      handler => document.Solution.SolutionAboutToStart -= handler)
                  .Subscribe(_ => ignore(Session.Run(IO.lift(() => Choose(owner, None)))))
              select unit
            : unitIO;

    internal Unit Assigned(ActionList actions)
        => Owner is ModularComponent owner && !Ports.CaseInputs.IsEmpty ? Choose(owner, Some(actions)) : unit;

    internal Unit Restored() => Ports.CaseInputs.IsEmpty ? unit : UpdatedSelections(Selections);

    private Unit UpdatedSelections(HashMap<GrasshopperIO.Name, int> selections) => ignore(_selections.Swap(_ => selections));

    private Seq<(GrasshopperIO.Name Key, AbstractParameter Input, IParameter<int> Typed)> Choosers
        => Ports.CaseChoosers.IsEmpty ? [] : toSeq(Owner.Parameters.Inputs).Choose(parameter => (Wire.Keyed(parameter), parameter) switch {
            (var key, IParameter<int> typed and AbstractParameter input) when Ports.CaseChoosers.Contains(key) && Editable(typed)
                => Some((key, input, typed)),
            _ => None,
        });

    private HashMap<GrasshopperIO.Name, int> Selections
        => toHashMap(Choosers.Choose(row => toSeq(row.Typed.PersistentData.NonNullItems).Head
            .Filter(index => row.Typed.Presets.FindByValue(index) is not null).Map(index => (row.Key, index))));

    private Unit Choose(ModularComponent owner, Option<ActionList> actions) {
        HashMap<GrasshopperIO.Name, int> previous = _selections.Value;
        HashMap<GrasshopperIO.Name, int> choices = Selections;
        return choices.Equals(previous) ? unit : Revealed(owner, previous, choices, actions);
    }

    private Unit Revealed(ModularComponent owner, HashMap<GrasshopperIO.Name, int> previous, HashMap<GrasshopperIO.Name, int> choices, Option<ActionList> group) {
        ModularList inputs = owner.ModularInputs;
        ActionList actions = group.IfNone(static () => ActionList.Empty);
        _ = toSeq(inputs.AllParameters).Choose((index, parameter) => Ports.CaseInputs.Find(Wire.Keyed(parameter))
                .Filter(branches => branches.Exists(branch => branch.Exists(row => choices.Find(row.Chooser) != previous.Find(row.Chooser))))
                .Bind(branches => Visible(branches, choices))
                .Filter(shown => shown != inputs.IsVisible(index))
                .Map(shown => (Index: index, Shown: shown)))
            .Strict().Iter(row => ParameterLayout.Toggled(inputs, row.Index, row.Shown, actions));
        _ = group.IsNone && actions.Count > 0
            ? fun(() => owner.AddUndoRecord(actions.ToRecord(new VerbNoun(nameof(Choose), owner.Nomen.Name))))()
            : unit;
        return UpdatedSelections(choices);
    }

    private static Option<bool> Visible(Seq<Seq<(GrasshopperIO.Name Chooser, int Index)>> branches, HashMap<GrasshopperIO.Name, int> choices)
        => branches.Fold((bool?)false, (visible, branch) => visible | branch.Fold((bool?)true, (matches, row) => matches
                & choices.Find(row.Chooser).Match(Some: index => (bool?)(index == row.Index), None: static () => null))) is bool known
            ? Some(known) : None;

    private static DropDown<int> CaseRow(AbstractParameter input, IParameter<int> typed) {
        DropDown<int> choice = new(input.Nomen, chosen => ignore(Session.Run(Optional(input.Document)
            .Filter(_ => Editable(typed))
            .Match(
                Some: document => document.Edit((nameof(Choose), input.Nomen.Name), DocumentEdit.SetData(input,
                    typed.PersistentData.WithPear(typed.PersistentData.FirstSite(Access.Item), Garden.Pear(chosen), preserve: true), Some<ITree>(typed.PersistentData))).Map(unit),
                None: static () => unitIO))));
        _ = toSeq(typed.Presets.AllPresets).Iter(preset => choice.AddOption(preset.Value,
            new Nomen(Conversions.Present(preset.Info).IfNone(preset.Name), input.Nomen.Info)));
        _ = toSeq(typed.PersistentData.NonNullItems).Head.Iter(value => ignore(choice.SetValue(value)));
        return choice;
    }

    private static bool Editable(IParameter<int> chooser)
        => !chooser.IsDriven() && chooser.PersistentData.LeafCount <= 1 && !chooser.PersistentData.NonNullPears.Any(static pear => pear.Meta.HasReferenceId());

    // --- [SOLVES]

    internal SolutionData Compute(Solution solution, CallStack stack, Func<Solution, CallStack, SolutionData> compute, Action<string> label) {
        using EnvIO environment = EnvIO.New(token: solution.Token);
        ComponentRun run = Application.Instance.Invoke(() => Opened(solution, environment));
        _runs.Add(solution, run);
        try {
            SolutionData computed = compute(solution, stack);
            _ = _definition.Phases.Accepting.Iter(accept => ignore(run.Step(() => accept(solution, computed))));
            SolutionData published = run.Publish(computed, label);
            _ = _kept.Filter(_ => run.Ready).Iter(kept => kept.Accepted(run.Kept));
            return published;
        } finally {
            _ = _runs.Remove(solution);
        }
    }

    private ComponentRun Opened(Solution solution, EnvIO environment) {
        Option<PoseFrame> pose = _pose.Value.Filter(sample => sample.Holds(solution.Document));
        (Option<AnimationFrame> frame, Option<RhinoDoc> model) = DocumentSolutions.TryContext(solution, out (RhinoDoc? Model, AnimationFrame? Frame) context)
            ? (Optional(context.Frame), Optional(context.Model))
            : Animations.NativeFrame(solution.Document).Match(
                Some: static sample => (Some(sample.Frame), sample.Model.Bind(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)))),
                None: () => (Option<AnimationFrame>.None, solution.Mode is SolutionMode.Headless ? Option<RhinoDoc>.None : Optional(RhinoDoc.ActiveDoc)));
        return new(solution, environment, model, Owner, Ports) {
            Units = model.Map(static doc => (doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians)),
            Frame = pose,
            Animation = frame || pose.Bind(static sample => Optional(sample.Frame)),
        };
    }

    private Option<ComponentRun> Live(Solution solution) => _runs.TryGetValue(solution, out ComponentRun? run) ? Some(run) : None;

    internal Unit Ran(IDataAccess access)
        => Live(access.Solution).Filter(static run => run.Ready).Iter(run => {
            using EnvIO environment = EnvIO.New(token: access.Solution.Token);
            _ = Ports.Solve(new Solving(this, run, access, environment, new IterationWrites()));
        });

    internal Unit Ran(IDataAccess[] iterations, Action<IDataAccess[], CancellationToken> process, CancellationToken token)
        => toSeq(iterations).Head.Bind(first => Live(first.Solution)).Filter(static run => run.Ready).Iter(run => {
            _ = run.Prepare(iterations.Length, _kept.Map(kept => kept.Started(iterations.Length, SharedInputs(run, iterations[0]))));
            Unit Process() => Ports.IsWhole ? Whole(run, iterations) : fun(process)(iterations, token);
            _ = Owner.Threading is ThreadingState.UiSingleThreaded && (Ports.IsWhole || iterations.Length is 1)
                ? Application.Instance.Invoke(Process) : Process();
        });

    private IterationInputs SharedInputs(ComponentRun run, IDataAccess access)
        => new([
            run.Units, run.Document.Map(static model => model.RuntimeSerialNumber), run.Frame, Ports.Timed ? run.Animation : None,
            .. Ports.Inputs.Filter(static port => port.Placement is Placement.Panel or Placement.Pinned)
                .Map<object?>(port => port.Setting(Owner).IfFail(static error => error)),
            .. toSeq(Enumerable.Range(0, access.CountIn)).Filter(index => access.AccessIn(index) is Access.Tree)
                .Map<object?>(index => access.GetITree(index, out ITree tree) ? tree : null),
        ]);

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
        return peers.Head.Iter(head => Ports.Solve(new Solving(this, run, head.Access, environment, writes) { Iterations = peers }));
    }

    // --- [PHASES]

    internal Unit Collecting(Solution solution) => Live(solution).Iter(run => ignore(run.Step(() => _definition.Phases.Collecting(solution))));

    internal Unit Starting(Solution solution) => Live(solution).Iter(run => {
        _ = run.Layout;
        _ = run.Step(() => _definition.Phases.Starting(solution));
    });

    internal Unit Finished(Solution solution, FleetingCustomData data)
        => Live(solution).Iter(run => {
            _ = run.Commit();
            _ = run.Step(() => _definition.Phases.Finished(solution, data));
        });

    internal ITree Tree(ITree tree, int index, Solution solution)
        => Live(solution).Map(run => {
            ITree output = run.Shaped(index, tree);
            return run.Layout.Results.Find(index).Map(port => run.Step(() => _definition.Phases.Tree(port, output)).IfFail(output)).IfNone(output);
        }).IfNone(tree);

    // --- [DISPLAY]

    internal bool Displays(bool native) => native || _definition.Display.IsSome || !Widgets.IsEmpty;

    internal bool Shades => toSeq(Widgets.Values).Exists(static widget => widget is SolvedPreview);

    internal BoundingBox Bounds(BoundingBox shown)
        => toSeq(Widgets.Values).Fold(BoundingBox.Union(shown, Owner.DisplayCache?.Clipping ?? BoundingBox.Empty),
            static (box, widget) => BoundingBox.Union(box, widget.Bounds));

    internal IO<bool> PreviewReady(Document document, ObjectSolutionState state, uint model, Guid viewport)
        => Widgets.IsEmpty ? IO.pure(value: true)
            : from pose in _pose.ValueIO
              from preview in Prepared(document, state)
              from shown in Widgets.Values.ForAllM(widget => widget.IsPresented(state, model, viewport, preview))
              select shown && pose == _pose.Value && ReferenceEquals(Owner.Document, document) && ReferenceEquals(Owner.State, state)
                  && preview == Preview(document, state) && (!Owner.DisplayCapable || !state.CurrentId.IsValid
                      || preview.Cache.Exists(cache => ReferenceEquals(Owner, cache.Object) && cache.Solution == state.CurrentId));

    internal Unit Cache(SolutionData result, DisplayRules rules, Action<SolutionData, DisplayRules, CancellationToken> update, CancellationToken token)
        => Optional(result).Filter(_ => !token.IsCancellationRequested).Iter(held => Updated(held, rules, update, token));

    private Unit Updated(SolutionData result, DisplayRules rules, Action<SolutionData, DisplayRules, CancellationToken> update, CancellationToken token) {
        lock (_display) {
            return Conversions.Present(!token.IsCancellationRequested && ReferenceEquals(result, Owner.State.Data), result).Iter(held => {
                Document? document = Owner.Document;
                DisplayRules? baseline = document?.Display.CurrentRuleSet;
                Option<(Document Graph, WidgetPreview Preview)> preview = Optional(document).Filter(_ => !Widgets.IsEmpty)
                    .Map(graph => (Graph: graph, Preview: WidgetPreview.Of(Owner, graph.Display, rules ?? DisplayRules.Empty)));
                update(held, rules, token);
                _ = preview.Filter(_ => !token.IsCancellationRequested && ReferenceEquals(document, Owner.Document) && ReferenceEquals(held, Owner.State.Data))
                    .Iter(shown => ignore(_widgetRules.Swap(_ => Some((shown.Graph, held, baseline ?? DisplayRules.Empty,
                        shown.Preview with { Cache = Optional(Owner.DisplayCache) })))));
            });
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
                  from watching in (owner.Signal() + WidgetPreview.Changed(display) + HostEvent.Of(_widgetRules).Signal() + HostEvent.Of(_pose).Signal()
                          + document.Undo.Changed.Choose(_ => Conversions.Present(_widgetRules.Value.Exists(held =>
                              held.Preview.Overrides != WidgetPreview.ColoursOf(Owner)), unit))
                          + HostEvent.Of<ParameterEventArgs>(handler => Owner.Parameters.ParameterDisplayChanged += handler,
                              handler => Owner.Parameters.ParameterDisplayChanged -= handler).Signal()
                          + HostEvent.Of<DocumentStateEventArgs>(handler => document.StateChanged += handler, handler => document.StateChanged -= handler).Signal()
                          + HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler,
                              handler => document.Solution.SolutionStopped -= handler).Signal())
                      .Within(_ => post(unit, unit))
                  from closing in DocumentEvents.Closing.Marks().Within(serial => serialize(
                      Calls.Each(widgets.Map(widget => widget.Closing(serial))).Map(unit).OnMainThread))
                  from initial in post(unit, unit)
                  select (unit, Calls.Each(widgets.Map(static widget => widget.Detached)).Map(unit).OnMainThread
                      >> _widgetRules.SwapIO(static _ => None).Map(unit)))
              select unit;

    private IO<Unit> Reconciled(Document document, Seq<WidgetInstances> widgets)
        => from state in IO.lift(() => Owner.State)
           from preview in Prepared(document, state)
           from published in Calls.Each(widgets.Map(widget => widget.Published(state, preview)))
           select unit;

    private IO<WidgetPreview> Prepared(Document document, ObjectSolutionState state)
        => from scope in IO.env
           let preview = Preview(document, state)
           from ready in IO.lift(() => _widgetRules.Value.Filter(held => ReferenceEquals(held.Document, document) && ReferenceEquals(held.Result, state.Data)
               && ReferenceEquals(Owner.State, state) && held.Preview.Cache == preview.Cache
               && (held.Preview.Overrides != preview.Overrides || held.Preview.Guises != preview.Guises)).Match(
                   Some: held => {
                       Owner.UpdateDisplay(held.Result, preview.Rules, scope.Token);
                       return Preview(document, state);
                   },
                   None: () => preview))
           select ready;

    private WidgetPreview Preview(Document document, ObjectSolutionState state) {
        DisplayCache? cache = Owner.DisplayCache;
        DisplayRules baseline = document.Display.CurrentRuleSet;
        DisplayRules rules = _widgetRules.Value.Filter(held => ReferenceEquals(held.Document, document)
            && ReferenceEquals(held.Result, state.Data) && held.Preview.Cache == Optional(cache) && ReferenceEquals(held.Baseline, baseline))
            .Map(static held => held.Preview.Rules).IfNone(baseline);
        return WidgetPreview.Of(Owner, document.Display, rules) with { Cache = Optional(cache) };
    }

    internal Fin<StateSource<TState>> State<TState>() where TState : notnull
        => toSeq(Enumerable.OfType<WidgetInstances<TState>>(Widgets.Values)).Strict() switch {
            { IsEmpty: true } => Fault.Of(RhinoReason.Missing, (Owner.Nomen.Name, typeof(TState))),
            var widgets => WidgetInstances<TState>.Across(Owner, widgets),
        };

    internal Unit Displayed(SolutionData result, DisplayBag bag, Action<SolutionData, DisplayBag, CancellationToken> populate, CancellationToken token)
        => Optional(result).Filter(held => !token.IsCancellationRequested && ReferenceEquals(Owner.State.Data, held))
            .Iter(held => Drawn(held, bag, populate, token));

    private Unit Drawn(SolutionData result, DisplayBag bag, Action<SolutionData, DisplayBag, CancellationToken> populate, CancellationToken token) {
        populate(result, bag, token);
        return Conversions.Present(!token.IsCancellationRequested && (!result.CustomData.Get(nameof(ComponentRun.Ready), out bool accepted) || accepted), result)
            .Iter(held => {
                _ = _definition.Display.Iter(display => display(held, bag, token));
                _ = toSeq(Widgets.Values).Iter(widget => widget.Drawn(held, bag, token));
            });
    }

    // --- [ANIMATION]

    internal bool Animates => Owner.Activity is ObjectActivity.Enabled && (Ports.Timed || toSeq(Widgets.Values).Exists(static widget => widget.Animates));

    private Fin<Seq<Knob>> Knobs(Option<PoseFrame> frame = default)
        => toSeq(Enumerable.OrderBy(Widgets.AsIterable(), static row => row.Key, StringComparer.Ordinal))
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
               select Applied(document, first, last, frame, total, sample)).Match(Some: static pose => pose, None: () => Released(start))
            : Optional(Owner.Document?.Animations.Running).Iter(Animations.RestoreNative).Return(Released(start));

    private IObjectState Released(IObjectState start) => ignore(_pose.Swap(static _ => None)).Return(start);

    private WidgetPose Applied(Document document, WidgetPose first, WidgetPose last, long frame, long total, AnimationFrame? sample) {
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
        return _definition.Panelled(Owner, panel, Choosers.Map<BarItem>(static row => CaseRow(row.Input, row.Typed)).Strict());
    }

    private Unit Categorized(InputPanel panel, IGrouping<string, (Port Port, string Category)> group) {
        using IDisposable category = panel.BeginCategory(group.Key);
        return toSeq(group).Choose(row => row.Port.Row(Owner)).Iter(panel.Add);
    }
}
