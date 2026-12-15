using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Interfaces;
using Rasm.UI.Mounting;
using Rhino;
using Rhino.Display;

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
            Presentation = new Presentation(Interface.Tools.Head.Map(tool => Interface.Messages.Write(LocalText.Culture, tool.Name)).IfNone(Identity.Name)) {
                Icon = IconResource.PlugIn(Identity.Assembly),
            },
            Children = [new Child.Hosted(scope => scope.DocumentIO.Bind(Shown).Map(static shown => (Eto.Forms.Control)shown.Control))],
            Closing = (doc, close) =>
                from present in Present(doc)
                from detached in IO.lift(() => present.Iter(static shown => shown.Control.Detach()))
                from written in when(close == PanelClose.Panel, Paneled(PanelState.Collapsed)).As()
                select unit,
        };

    public IO<Unit> Follow => DocumentEvents.Each(doc => use(Shown(doc)).Map(static _ => unit), HeadlessSources.None);

    internal IO<StateSource<SessionLayout>> Layout
        => IO.lift(() => SettingsNode.Current.Map(node => Preference.Of(
            node,
            new Key.Named(Optional(Identity.FullName).IfNone(Identity.Name)),
            new SessionLayout(Interface.Tools.Head.Map(static tool => (Key)new Key.Named(tool.Name)).IfNone(() => new Key.Named(Identity.Name)))).State));

    // --- [SESSIONS]

    public IO<ShownInterface<TState>> Show(RhinoDoc doc)
        => from shown in Shown(doc)
           from docked in Paneled(PanelState.Docked)
           from opened in Panel.Show(doc)
           select shown;

    public IO<Unit> Switch(RhinoDoc doc)
        => Present(doc).Bind(present => present
            .Map(shown => IO.lift(shown.Dispose).Bind(_ => Panel.Host.Change(doc, new PanelChange.Closed())))
            .IfNone(() => Show(doc).Map(static _ => unit)));

    public IO<Option<TState>> Edit(RhinoDoc doc, TState initial)
        => from present in Present(doc)
           from hidden in Hidden(present, true)
           from answer in Asked(doc, StateSource.Held(initial), initial).Finally(Hidden(present, false))
           select answer;

    private IO<Option<TState>> Asked(RhinoDoc doc, StateSource<TState> held, TState initial)
        => use(ShownInterface<TState>.Opened(this, doc, held))
            .Bind(_ => new WidgetRequest<TState>(new WidgetDefinition<TState>(Model), initial) { Source = held }.Asked(doc).Map(static answer => Some(answer)))
            .Catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<TState>.None))
            .Bracket();

    private IO<ShownInterface<TState>> Shown(RhinoDoc doc)
        => Present(doc).Bind(present => present.Map(static shown => IO.pure(shown)).IfNone(() =>
            from opened in ShownInterface<TState>.Opened(this, doc, State(doc))
            from held in ShownInterface<TState>.Held.SwapIO(shown => shown.AddOrUpdate((Identity, doc.RuntimeSerialNumber), opened))
            select opened));

    private IO<Option<ShownInterface<TState>>> Present(RhinoDoc doc) => ShownInterface<TState>.Held.ValueIO.Map(held => held.Find((Identity, doc.RuntimeSerialNumber)));

    private IO<Unit> Paneled(PanelState state) => Layout.Bind(layout => layout.Write(new Commit<SessionLayout>(nameof(SessionLayout.Panel), held => held with { Panel = state })));

    private static IO<Unit> Hidden(Option<ShownInterface<TState>> present, bool hidden)
        => present.Traverse(shown => shown.Session.Show(state => state with { Hidden = hidden })).As().Map(static _ => unit);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DockedPane {
    internal static IO<Unit> Joined(HostPanel panel, RhinoDoc doc, StateSource<SessionLayout> layout)
        => from followed in HostEvent.Of(layout.Changed).Within(_ => Placed(panel, doc, layout))
           from closed in panel.Changed.In(doc).Within(_ => layout.Write(new Commit<SessionLayout>(nameof(SessionLayout.Panel), static held => held with { Panel = PanelState.Collapsed })))
           select unit;

    private static IO<Unit> Placed(HostPanel panel, RhinoDoc doc, StateSource<SessionLayout> layout)
        => layout.Read.Bind(read => read.Head
            .Map(held => panel.Change(doc, held.Panel.Map<PanelChange>(
                docked: new PanelChange.Placed(new DockPlacement.Last()),
                undocked: new PanelChange.Closed(),
                collapsed: new PanelChange.Closed())))
            .IfNone(unitIO));
}
