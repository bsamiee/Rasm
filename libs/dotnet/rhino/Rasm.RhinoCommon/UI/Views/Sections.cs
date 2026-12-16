using System.Globalization;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Views;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Views;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HostedSection : IDisposable {

    // --- [STATE]

    private readonly EtoCollapsibleSection _section;
    private readonly Seq<CommandItem<IO<Unit>>.Run> _actions;
    private readonly Option<Guid> _data;
    private readonly Func<bool> _excluded;
    private readonly HostedView _hosted;
    private readonly Atom<bool> _visible;

    internal HostedSection(EtoCollapsibleSection section, Seq<CommandItem<IO<Unit>>.Run> actions, Option<Guid> data, Func<bool> excluded, bool visible, IO<Mounted> mount) {
        (_section, _actions, _data, _excluded, _visible) = (section, actions, data, excluded, Atom(visible));
        _hosted = new HostedView(section, () => mount);
        ignore(Session.Run(HostedView.Loaded(section, Listening).Scoped(_hosted.Scope)));
    }

    internal int Height
        => _hosted.Current.Filter(static mounted => mounted.Content.Visible).Map(static mounted => (int)double.Ceiling(mounted.Content.GetPreferredSize().Height)).IfNone(0);

    internal bool Hidden => _hosted.Current.Exists(static mounted => !mounted.Content.Visible);

    // --- [CALLBACKS]

    internal Option<IHeaderButtonHandler> Header => _actions.IsEmpty ? None : Some<IHeaderButtonHandler>(new HeaderButtons(_section, _actions));

    internal Unit Reread() => _hosted.Reread();

    internal Unit Visible(bool shown) => ignore(Session.Run(_visible.SwapIO(_ => shown).Bind(held => when(_hosted.Current.IsSome, _hosted.Showing(held)).As())));

    private IO<Unit> Listening
        => from expander in IO.lift(() => Optional(_section.Parent as Eto.Forms.Expander))
           let evaluated = IO.lift(() => expander.ForAll(static held => held.Expanded) && !_excluded())
               .Bind(shows => iff(shows, _hosted.Mounting.Bind(_ => _hosted.Showing(_visible.Value)), _hosted.Cleared).As())
           from expansions in expander.Traverse(held => HostEvent.Of<EventArgs>(h => held.ExpandedChanged += h, h => held.ExpandedChanged -= h).Within(_ => evaluated)).As()
           from changes in _data.Traverse(type => SectionModels.DataChanged(_section).Within(changed => when(changed == type, evaluated).As())).As()
           from shows in HostEvent.Of<EventArgs>(h => _section.Shown += h, h => _section.Shown -= h).Within(_ => evaluated)
           from current in evaluated
           select unit;

    // --- [RELEASE]

    public void Dispose() => _hosted.Dispose();
}

internal sealed class HeaderButtons(Eto.Forms.Control section, Seq<CommandItem<IO<Unit>>.Run> actions) : IHeaderButtonHandler {
    public bool ButtonDetails(int index, ref System.Drawing.Bitmap iconOut, ref string sToolTipOut) {
        (bool Shown, System.Drawing.Bitmap Icon, string ToolTip) held = (false, iconOut, sToolTipOut);
        (bool shown, iconOut, sToolTipOut) = Session.Run(actions.At(index).Traverse(action => action.Presentation.Drawn
                .Traverse(icon => Icons.Raster(icon, IconSlot.PanelTab, Some(section))).As()
                .Map(drawn => (Shown: true, Icon: drawn.IfNone(held.Icon), ToolTip: action.Presentation.Text))).As()
            .Map(found => found.IfNone(held)))
            .IfFail(held);
        return shown;
    }

    public bool OnButtonClicked(int index)
        => Session.Run(actions.At(index).Map(static action => action.Action.Map(static _ => true)).IfNone(IO.pure(value: false))).IfFail(alternative: false);

    public System.Drawing.Rectangle ButtonRect(int index, System.Drawing.Rectangle rectHeader) => System.Drawing.Rectangle.Empty;

    public void DeleteThis() { }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class DefinedSection : EtoCollapsibleSection3, ICollapsibleSection {

    // --- [STATE]

    private readonly HostView.Section _view;
    private readonly HostedSection _hosted;

    internal DefinedSection(HostView.Section view, Func<EtoCollapsibleSection, IO<Mounted>> mount) {
        _view = view;
        _hosted = new HostedSection(this, view.Actions, None, static () => false, visible: false, mount(this));
    }

    // --- [IDENTITY]

    Guid ICollapsibleSection.Id => _view.Identity.GUID;

    public override string SettingsTag => _view.Identity.GUID.ToString("D", CultureInfo.InvariantCulture);

    public override LocalizeStringPair Caption => _view.Title;

    public override Guid PlugInId => Session.PlugIn.Map(static plugIn => plugIn.Id).IfFail(Guid.Empty);

    public override int SectionHeight => _hosted.Height;

    public override bool Hidden => _hosted.Hidden;

    public override IHeaderButtonHandler NewHeaderButtonHandler() => _hosted.Header.IfNone(base.NewHeaderButtonHandler);

    // --- [CALLBACKS]

    public override void HolderVisible(bool visible) => _hosted.Visible(visible);

    public override void UpdateView(uint flags) => _hosted.Reread();

    // --- [RELEASE]

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _hosted).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}
