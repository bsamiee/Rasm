using System.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.PlugIns.HostViews;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class HostedSection : IDisposable {
    private sealed class Buttons(Control section, Seq<CommandItem<IO<Unit>>> actions, IO<RowScope> scope, Option<HostSession> owner) : IHeaderButtonHandler {
        public bool ButtonDetails(int index, ref Bitmap iconOut, ref string sToolTipOut) {
            Bitmap prior = iconOut;
            (bool shown, iconOut, sToolTipOut) = actions.At(index)
                .Map(action => (true,
                    Session.Run(action.Presentation.Drawn.Traverse(icon => Icons.Raster(icon, IconSlot.PanelButton, Some(section))).As(), owner: owner).ToOption().Flatten().IfNone(prior),
                    action.Presentation.Tooltip(static english => LocalText.Of(english).Local).IfNone(action.Presentation.Text)))
                .IfNone((false, prior, sToolTipOut));
            return shown;
        }

        public bool OnButtonClicked(int index) => Session.Run(actions.At(index).Map(Execute).IfNone(IO.pure(value: false)), owner: owner).IfFail(alternative: false);

        private IO<bool> Execute(CommandItem<IO<Unit>> item)
            => (from row in scope
                from enabled in Condition.Applies(item.Enabled, row.Document)
                let action = item.Action.Filter(_ => enabled)
                from run in action.IfNone(unitIO)
                select action.IsSome).OnMainThread;

        public Rectangle ButtonRect(int index, Rectangle rectHeader)
            => (from action in actions.At(index)
                from size in Session.Run(IconSlot.PanelButton.Device(Some(section)), owner: owner).ToOption()
                let side = Math.Min(size.Width, rectHeader.Height)
                let width = (index + 1L) * side
                where side > 0 && width <= rectHeader.Width
                select new Rectangle(rectHeader.Right - (int)width, rectHeader.Top + (rectHeader.Height - side) / 2, side, side)).IfNone(Rectangle.Empty);

        public void DeleteThis() { }
    }

    private readonly EtoCollapsibleSection _section;
    private readonly Option<HostEvent<Unit>> _changed;
    private readonly Func<bool> _excluded;
    private readonly HostedView _hosted;
    private bool _visible;

    public Option<IHeaderButtonHandler> Header { get; }

    public HostedSection(
        EtoCollapsibleSection section, HostView.Section view, IO<RowScope> scope, Option<HostEvent<Unit>> changed = default, Func<bool>? excluded = null, bool visible = true, Option<HostSession> owner = default) {
        (_section, _changed, _excluded, _visible) = (section, changed, excluded ?? (static () => false), visible);
        _hosted = new HostedView(section, () => scope.Bind(view.Open), owner);
        Seq<CommandItem<IO<Unit>>> offered = view.Actions.Choose(static action => action.Clicks(static platform => platform.IsCurrent).Left).Strict();
        Header = offered.IsEmpty ? None : Some<IHeaderButtonHandler>(new Buttons(section, offered, scope, _hosted.Owner));
        ignore(Session.Run(HostedView.Loaded(section, Listening).Scoped(_hosted.Scope), owner: _hosted.Owner));
    }

    internal Guid PlugInId => _hosted.Owner.Bind(static owner => owner.Product.ToOption()).IfNone(Guid.Empty);

    public int Height
        => _hosted.Current.Filter(static mounted => mounted.Content.Visible)
            .Map(static mounted => (int)double.Ceiling(mounted.Content.GetPreferredSize().Height)).IfNone(0);

    public bool Hidden => _hosted.Current.Exists(static mounted => !mounted.Content.Visible);
    private Option<Expander> Expander => Optional(_section.FindParent<Expander>());

    public Unit Reread() => _hosted.Reread();
    public Unit Visible(bool shown) => ignore(Session.Run((IO.lift(() => { _visible = shown; }) >> Evaluated).OnMainThread, owner: _hosted.Owner));

    private IO<Unit> Evaluated
        => IO.lift(() => _section.Loaded && _excluded()
            ? _hosted.Cleared
            : _hosted.Showing(_section.Loaded && _visible && _section.Visible && Expander.ForAll(static held => held.Expanded))).Flatten();

    private IO<Unit> Listening
        => from release in Scopes.Released(_hosted.Showing(visible: false))
           from expansions in Expander.Traverse(held => HostEvent.Of<EventArgs>(h => held.ExpandedChanged += h, h => held.ExpandedChanged -= h).Within(_ => Evaluated)).As()
           from changes in _changed.Traverse(held => held.Within(_ => Evaluated >> IO.lift(Reread))).As()
           from shows in HostEvent.Of<EventArgs>(h => _section.Shown += h, h => _section.Shown -= h).Within(_ => Evaluated)
           from current in Evaluated
           select unit;

    public void Dispose() => _hosted.Dispose();
}

internal sealed class DefinedSection : EtoCollapsibleSection3, ICollapsibleSection {
    private readonly HostView.Section _view;
    private readonly HostedSection _hosted;

    internal DefinedSection(HostView.Section view, Func<EtoCollapsibleSection, IO<RowScope>> scope, Option<HostSession> owner) {
        _view = view;
        _hosted = new HostedSection(this, view, scope(this), visible: false, owner: owner);
    }

    // --- [IDENTITY]

    Guid ICollapsibleSection.Id => _view.Id;
    public override string SettingsTag => _view.Id.ToString("D");
    public override LocalizeStringPair Caption => _view.Title;
    public override Guid PlugInId => _hosted.PlugInId;
    public override int SectionHeight => _hosted.Height;
    public override bool Hidden => _hosted.Hidden;

    public override IHeaderButtonHandler NewHeaderButtonHandler() => _hosted.Header.IfNone(base.NewHeaderButtonHandler);

    // --- [CALLBACKS]

    public override void HolderVisible(bool visible) => _hosted.Visible(visible);
    public override void UpdateView(uint flags) => _hosted.Reread();

    // --- [CLEANUP]

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _hosted).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}
