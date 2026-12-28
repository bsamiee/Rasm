using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.HostViews;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Interactions;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.UI;

namespace Rasm.RhinoCommon.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PanelDefinition<TState>(Interface<TState> Interface, Func<RhinoDoc, StateSource<TState>> State) where TState : notnull {
    public Type Identity { get; init; } = typeof(TState);
    public PanelType Kind { get; init; } = PanelType.PerDoc;
    public Func<WidgetState<TState>, Widget> Model { get; init; } = static _ => Widget.Empty;

    [Description("What each view shows beside the model, drawn again when its camera moves")]
    public Option<Func<WidgetState<TState>, ViewportRef, Widget>> InViewport { get; init; }

    public Func<RhinoDoc, Option<(Option<HashSet<Key>> Selection, TState Value)>, IO<Unit>> Drafted { get; init; } = static (_, _) => unitIO;
    public Func<RhinoDoc, StateReading<Option<SessionView>>, IO<Unit>> Observe { get; init; } = static (_, _) => unitIO;
    public Func<RhinoView, bool> Viewports { get; init; } = static _ => true;
    public Func<TState, Seq<BoundingBox>> Subjects { get; init; } = static _ => [];
    [Description("Places a drop from a pane or another application at the pointer in a view or detail. Return None for a transfer the model does not take")]
    public Option<Func<TState, DataTransfer, ViewportRef, Point2d, Option<IO<Unit>>>> Placed { get; init; }

    public bool PointerDepth { get; init; }
    public DockPlacement Placement { get; init; } = new DockPlacement.Last();
    public required TimeProvider Clock { get; init; }

    public CommandPresentation Presentation {
        get => field ?? new(Interface.Tools.Head.Map(static tool => tool.Name).IfNone(Identity.Name));
        init;
    }

    public HostView.Panel Panel
        => new() {
            Identity = Identity,
            Kind = Kind,
            Placement = Placement,
            Presentation = Presentation with { Icon = Presentation.Icon | IconResource.PlugIn(Identity.Assembly) },
            Children = [scope => scope.DocumentIO.Bind(doc => Show(doc)).Map(static shown => new Mounted(shown.Control) { Fills = true })],
            Closing = (doc, documentClosing) => unless(documentClosing, Present(doc).Bind(static present => present.Traverse(static shown => shown.Dock.Closed).As().Map(unit))).As(),
        };

    public CommandDefinition Open
        => new(Presentation.Name, run => Show(run.Document, expand: true).Map(unit)) { Presentation = Panel.Presentation };

    [Description("""
        Opens the panel, and in a script goes down through what it shows: a tool, a group of it, then the rows of that group as options.
        Each has the name, the choices and the rules it has in the panel, and Enter goes back up
        """)]
    public CommandDefinition Editing(
        [Description("What a person gets who runs the command. Omit to dock the panel")] Func<RhinoDoc, IO<Unit>>? opened = null,
        [Description("How the panel shows the tool a script goes into. Omit to show it where the panel is")] Func<RhinoDoc, Key, IO<Unit>>? shown = null)
        => new(Presentation.Name, run => run.Mode switch {
            RunMode.Interactive => opened is null ? Show(run.Document, expand: true).Map(unit) : opened(run.Document),
            RunMode.Scripted => IO.lift(() => State(run.Document)).Bind(source => Stepped(run, source, Panel.Presentation.Text,
                _ => Interface.Tools.Map(static Row<TState> (tool) => new Group<TState>([.. tool.Groups, .. tool.Actions]) { Key = tool.Key, Name = tool.Name, Shown = tool.Shown }) + Interface.Commands,
                group => Interface.Tools.Find(tool => tool.Key == group).Traverse(tool => shown is null
                    ? Show(run.Document).Bind(present => present.Arrange(layout => Interface.Opened(layout, tool.Key))) : shown(run.Document, tool.Key)).As().Map(unit))),
        }) { Presentation = Panel.Presentation };

    private static IO<Unit> Stepped(CommandRun run, StateSource<TState> source, string prompt, Func<TState, Seq<Row<TState>>> rows, Func<Key, IO<Unit>> entered) {
        IO<TState> read = source.Read.Bind(static targets => IO.lift(Conversions.Required(targets.Head, subject: typeof(TState))));
        IO<Next<TState, Unit>> resumed = read.Map(Next.Loop<TState, Unit>);
        return read.Bind(first => run.Ask(new Stages<TState, Unit>(first, state => {
            (Seq<Row<TState>> groups, Seq<Row<TState>> own) = rows(state).Bind(row => Level(row, state)).Partition(static row => row is Group<TState>);
            return Prompt.Choose(prompt, IO.pure(Next.Done<TState, Unit>(unit)))
                .Offering([], state, commit => run.Commit(commit.Name, source.Write(commit)) >> Notice.Tell(commit.Name) >> resumed, own.Strict(), Some(() => resumed))
                .Offering(groups.Choose(row => (row.Name, row.Key).Apply(Down).As()).Strict());
        })));

        (string Name, Func<RhinoDoc, IO<Next<TState, Unit>>> Chosen) Down(string name, Key key)
            => (name, _ => entered(key) >> Stepped(run, source, name, state => rows(state).Bind(row => Level(row, state)).Find(row => row.Key == Some(key)).ToSeq()
                .Bind(row => row is Group<TState> group ? Inside(group, state) : []), static _ => unitIO) >> resumed);

        Seq<Row<TState>> Level(Row<TState> row, TState state)
            => row switch {
                Group<TState> group when !group.Shown(state) => [],
                Group<TState> { Name.IsSome: false } group => Inside(group, state).Bind(inner => Level(inner, state)),
                Field<TState> { Folded.IsSome: true } field => [field with { Folded = None }, .. field.Folded.Map(folded => folded with {
                    Name = field.Name.Map(static name => $"{name} settings"), Key = field.Key.Map(static key => new Key.Named(nameof(Field<>.Folded)).Under(key)),
                    Shown = held => field.Shown(held) && folded.Shown(held),
                }).ToSeq()],
                Command<TState> or Field<TState> or Group<TState> or Display<TState> => [row],
            };

        Seq<Row<TState>> Inside(Group<TState> group, TState state)
            => group.Children + group.Content(new Snapshot<TState>(Seq(state), static (_, _) => unitIO) { Format = RhinoQuantities.Of(run.Document) },
                new Bound<string>(new Key.Named(nameof(Tool<>.Search)), nameof(Tool<>.Search), None, static _ => unitIO));
    }

    public IO<Unit> Follow(Func<RhinoDoc, ShownInterface<TState>, IO<Unit>>? observe = null)
        => DocumentEvents.Each(doc => Show(doc).Bind(shown => shown.Followed >> (observe is null ? unitIO : observe(doc, shown))).OnMainThread,
            HeadlessSources.None);

    internal Preference<SessionLayout> Layout
        => Preference.Current(new SessionLayout(Interface.Start.IfNone(() => new Key.Named(Identity.Name))), Some<Key>(new Key.Named(Panel.Id.ToString("D", CultureInfo.InvariantCulture))));

    // --- [SESSIONS]

    public IO<ShownInterface<TState>> Show(RhinoDoc doc, bool expand = false)
        => (from shown in Shown.GetOrAdd(doc, ShownInterface<TState>.Opened(this, doc, State(doc), Some(Panel.Host)))
            from placed in when(expand, shown.Arrange(static layout => layout with { Panel = PanelState.Docked })).As()
            select shown).OnMainThread;

    public IO<Unit> Ask<TAnswer>(RhinoDoc doc, Question<TAnswer> question, Func<TAnswer, IO<Unit>> accepted) where TAnswer : notnull
        => IO.lift(() => ignore(Session.StartAsync(Show(doc)
            .Bind(shown => shown.Session.Ask(question).OnMainThread)
            .Bind(answer => answer.Match(Some: accepted, None: static () => unitIO)).Bracket(), question.Title)));

    [Description("Prompts a button of the panel opens, once its click has ended and Rhino's window has the keyboard. A person who worked the panel by keys goes on there once they end")]
    public IO<T> Prompted<T>(RhinoDoc doc, IO<T> asked) {
        IO<T> prompted = MainLoop.Turn >> IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread >> asked.OnMainThread;
        return Present(doc).OnMainThread.Bind(present => present.Match(Some: shown => shown.Session.Lending(prompted), None: () => prompted));
    }

    public IO<Unit> Toggle(RhinoDoc doc, PanelState hidden) => Show(doc).Bind(shown => shown.Arrange(layout => layout with { Panel = layout.Panel == PanelState.Docked ? hidden : PanelState.Docked })).OnMainThread;

    private DocumentSlot<ShownInterface<TState>> Shown => new(Identity.GUID);

    private IO<Option<ShownInterface<TState>>> Present(RhinoDoc doc) => Shown.Read(doc);

    internal IO<Unit> Register(RhinoDoc doc) => Scopes.Released(Shown.Remove(doc).Map(unit));

    // --- [EDITING]

    public IO<Option<TState>> Edit(RhinoDoc doc, TState initial)
        => (from present in Present(doc)
            from prior in present.Traverse(static shown => shown.Session.Shown).As()
            let visible = present.Filter(_ => prior.Exists(static state => !state.Hidden))
            from answer in visible.Traverse(static shown => shown.Session.Show(static state => state with { Hidden = true })).As()
                .Bind(_ => Asked(doc, StateSource.Held(initial), initial))
                .Ensuring(visible.Traverse(static shown => shown.Session.Show(static state => state with { Hidden = false })).As().Map(unit))
            select answer).OnMainThread;

    private IO<Option<TState>> Asked(RhinoDoc doc, StateSource<TState> held, TState initial)
        => (use(ShownInterface<TState>.Opened(this, doc, held, None))
                .Bind(_ => Prompt.Of("Press Enter when done", new WidgetRequest<TState>(
                    new WidgetDefinition<TState>(static _ => Widget.Empty) { Clock = Clock }, held)).Ask(doc).Map(static answer => Some(answer)))
            | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<TState>.None)))
            .Bracket();
}

internal sealed class DockedPane(
    RhinoDoc doc, Option<HostPanel> panel, Preference<SessionLayout> stored, Atom<(PanelState Current, Option<PanelState> Prior)> presence) {
    internal StateSource<SessionLayout> Layout
        => Preference.Of(
            stored.Read.Map(layout => layout with { Panel = presence.Value.Current }),
            next => stored.Swap(next).Bind(restore => Preference.Exchange(Apply(next.Panel), restore)).Map(unit),
            Some(stored.Signal + HostEvent.Of(presence).Choose(static state => state.Prior).Signal())).State;

    internal static IO<DockedPane> Joined(RhinoDoc doc, Option<HostPanel> panel, Preference<SessionLayout> stored)
        => from saved in stored.Read
           from visible in panel.Traverse(host => host.Visible(doc)).As()
           let initial = visible.Match(
               Some: shown => (shown, saved.Panel) switch {
                   (true, _) => PanelState.Docked,
                   (false, var state) when state == PanelState.Docked => PanelState.Closed,
                   (false, var state) => state,
               },
               None: () => saved.Panel)
           from presence in atomIO((Current: initial, Prior: Option<PanelState>.None))
           let dock = new DockedPane(doc, panel, stored, presence)
           let opened = dock.Transition(static current => Conversions.Present(current != PanelState.Docked, PanelState.Docked)).Map(unit)
           from watched in panel.Traverse(host => host.Shown(doc).Within(selected => selected ? opened : dock.Closed)).As()
           select dock;

    internal IO<Unit> Closed => Transition(static current => Conversions.Present(current == PanelState.Docked, PanelState.Closed)).Map(unit);

    internal IO<Unit> Change(Func<SessionLayout, SessionLayout> change) => Layout.Write(new Commit<SessionLayout>(nameof(SessionLayout), layout => change(layout)));

    internal IO<Unit> Apply(PanelState next)
        => Transition(current => Conversions.Present(current != next, next)).Bind(changed => changed.Match(
            Some: prior => Preference.Exchange(
                panel.Match(Some: host => (prior == PanelState.Docked, next == PanelState.Docked) switch {
                    (false, true) => host.Present(Rhino.UI.Panels.FloatPanelMode.Show, Some(doc)),
                    (true, false) => host.Close(doc),
                    _ => unitIO,
                }, None: static () => unitIO),
                Transition(current => Conversions.Present(current == next, prior)).Map(unit)).Map(unit),
            None: static () => unitIO))
            .OnMainThread;

    private IO<Option<PanelState>> Transition(Func<PanelState, Option<PanelState>> change)
        => presence.SwapIO(held => change(held.Current).Match(
            Some: next => (next, Some(held.Current)),
            None: () => (held.Current, Option<PanelState>.None))).Map(static state => state.Prior);
}
