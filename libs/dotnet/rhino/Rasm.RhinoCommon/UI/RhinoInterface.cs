using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Interfaces;
using Rasm.UI.Mounting;
using Rhino;
using Rhino.Display;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RhinoInterface<TState>(Type Identity, Interface<TState> Interface, Func<RhinoDoc, StateSource<TState>> State) where TState : notnull {
    public Func<WidgetState<TState>, Widget> Model { get; init; } = static _ => Widget.Empty;
    public Func<RhinoView, bool> Viewports { get; init; } = static _ => true;
    public bool PointerDepth { get; init; }
    public TimeProvider Clock { get; init; } = TimeProvider.System;

    // --- [VIEWS]

    public HostView.Panel Panel
        => new() {
            Identity = Identity,
            Presentation = new Presentation(Named) {
                Caption = Interface.Messages.Write(LocalText.Culture, Named),
                Icon = IconResource.PlugIn(Identity.Assembly),
            },
            Children = [new Child.Hosted(scope => scope.DocumentIO.Bind(Shown).Map(static Eto.Forms.Control (shown) => shown.Control))],
            Closing = (doc, close) =>
                from present in Present(doc)
                from detached in IO.lift(() => present.Iter(static shown => shown.Control.Detach()))
                from collapsed in when(close == PanelClose.Panel, Paneled(static state => state.Map(
                    docked: PanelState.Collapsed,
                    undocked: PanelState.Undocked,
                    collapsed: PanelState.Collapsed))).As()
                select unit,
        };

    public IO<Unit> Follow => DocumentEvents.Each(doc => use(Shown(doc)).Map(static _ => unit), HeadlessSources.None);

    private string Named => Interface.Tools.Head.Map(static tool => tool.Name).IfNone(Identity.Name);

    internal IO<StateSource<SessionLayout>> Layout
        => IO.lift(() => SettingsNode.Current.Map(node => Preference.Of(
            node,
            new Key.Named(Optional(Identity.FullName).IfNone(Identity.Name)),
            new SessionLayout(new Key.Named(Named))).State));

    // --- [SESSIONS]

    public IO<ShownInterface<TState>> Show(RhinoDoc doc)
        => from shown in Shown(doc)
           from docked in Paneled(static _ => PanelState.Docked)
           from placed in Panel.Show(doc)
           select shown;

    public IO<Unit> Switch(RhinoDoc doc)
        => Present(doc).Bind(present => present
            .Map(shown => Panel.Host.Change(doc, new PanelChange.Closed()).Bind(_ => IO.lift(shown.Dispose)))
            .IfNone(() => Show(doc).Map(static _ => unit)));

    public IO<Option<TState>> Edit(RhinoDoc doc, TState initial)
        => from present in Present(doc)
           from hidden in Hidden(present, hidden: true)
           from answer in Asked(doc, StateSource.Held(initial), initial).Ensuring(Hidden(present, hidden: false))
           select answer;

    private IO<ShownInterface<TState>> Shown(RhinoDoc doc)
        => Present(doc).Bind(present => present.Map(static shown => IO.pure(shown)).IfNone(() =>
            from opened in ShownInterface<TState>.Opened(this, doc, State(doc), Some(Panel.Host))
            from held in ShownInterface<TState>.Held.SwapIO(shown => shown.AddOrUpdate((Identity, doc.RuntimeSerialNumber), opened))
            select opened));

    private IO<Option<TState>> Asked(RhinoDoc doc, StateSource<TState> held, TState initial)
        => use(ShownInterface<TState>.Opened(this, doc, held, None))
            .Bind(_ => new WidgetRequest<TState>(new WidgetDefinition<TState>(static _ => Widget.Empty), initial) { Source = held }.Asked(doc).Map(static answer => Some(answer)))
            .Catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<TState>.None))
            .Bracket();

    private IO<Option<ShownInterface<TState>>> Present(RhinoDoc doc) => ShownInterface<TState>.Held.ValueIO.Map(held => held.Find((Identity, doc.RuntimeSerialNumber)));

    private IO<Unit> Paneled(Func<PanelState, PanelState> state)
        => Layout.Bind(layout => layout.Write(new Commit<SessionLayout>(nameof(SessionLayout.Panel), held => held with { Panel = state(held.Panel) })));

    private static IO<Unit> Hidden(Option<ShownInterface<TState>> present, bool hidden)
        => present.Traverse(shown => shown.Session.Show(state => state with { Hidden = hidden })).As().Map(static _ => unit);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DockedPane {
    internal static IO<Unit> Joined<TState>(HostPanel panel, RhinoDoc doc, InterfaceSession<TState> session, StateSource<SessionLayout> layout) where TState : notnull
        => from placed in HostEvent.Of(session.Changed).Choose(static state => Some(state.Layout.Panel)).Distinct(static _ => unit, static state => state)
               .Within(state => panel.Change(doc, state.Map<PanelChange>(
                   docked: new PanelChange.Placed(new DockPlacement.Last()),
                   undocked: new PanelChange.Closed(),
                   collapsed: new PanelChange.Closed())))
           from shown in panel.Changed.In(doc).Choose(static args => Conversions.Present(args is ShowPanelEventArgs { Show: true }, unit))
               .Within(_ => layout.Write(new Commit<SessionLayout>(nameof(SessionLayout.Panel), static held => held with { Panel = PanelState.Docked })))
           select unit;
}
