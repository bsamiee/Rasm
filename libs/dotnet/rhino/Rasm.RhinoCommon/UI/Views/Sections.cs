using System.Drawing;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Views;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Views;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HostedSection : IDisposable {
    private readonly EtoCollapsibleSection _section;
    private readonly Option<Guid> _data;
    private readonly Func<bool> _excluded;
    private readonly HostedView _hosted;
    private bool _visible;

    internal HostedSection(EtoCollapsibleSection section, Seq<CommandItem<IO<Unit>>.Run> actions, Option<Guid> data, Func<bool> excluded, bool visible, IO<Mounted> mount) {
        (_section, _data, _excluded, _visible) = (section, data, excluded, visible);
        _hosted = new HostedView(section, () => mount);
        Seq<CommandItem<IO<Unit>>.Run> offered = actions.Filter(static action => action.Presentation.Platforms.IsCurrent).Strict();
        Header = offered.IsEmpty ? None : Some<IHeaderButtonHandler>(new Buttons(section, offered));
        ignore(Session.Run(HostedView.Loaded(section, Listening).Scoped(_hosted.Scope)));
    }

    internal int Height
        => _hosted.Current.Filter(static mounted => mounted.Content.Visible)
            .Map(static mounted => (int)double.Ceiling(mounted.Content.GetPreferredSize().Height)).IfNone(0);

    internal bool Hidden => _hosted.Current.Exists(static mounted => !mounted.Content.Visible);

    internal Option<IHeaderButtonHandler> Header { get; }

    internal Unit Reread() => _hosted.Reread();

    internal Unit Visible(bool shown)
        => ignore(Session.Run((IO.lift(() => { _visible = shown; }) >> Evaluated).OnMainThread));

    private Option<Eto.Forms.Expander> Expander => Optional(_section.FindParent(typeof(Eto.Forms.Expander)) as Eto.Forms.Expander);

    private IO<Unit> Evaluated
        => IO.lift(() => (_section.Loaded, Expander.ForAll(static held => held.Expanded) && !_excluded(), _visible && _section.Visible))
            .Bind(state => state switch {
                (true, true, true) => _hosted.Showing(visible: true),
                (true, false, _) => _hosted.Cleared,
                _ => _hosted.Showing(visible: false),
            });

    private IO<Unit> Listening
        => from release in Scopes.Released(_hosted.Showing(visible: false))
           from expansions in Expander.Traverse(held => HostEvent.Of<EventArgs>(h => held.ExpandedChanged += h, h => held.ExpandedChanged -= h).Within(_ => Evaluated)).As()
           from changes in _data.Traverse(type => SectionModels.DataChanged(_section).Within(changed =>
               when(changed == type, Evaluated >> IO.lift(Reread)).As())).As()
           from shows in HostEvent.Of<EventArgs>(h => _section.Shown += h, h => _section.Shown -= h).Within(_ => Evaluated)
           from current in Evaluated
           select unit;

    public void Dispose() => _hosted.Dispose();

    private sealed class Buttons(Eto.Forms.Control section, Seq<CommandItem<IO<Unit>>.Run> actions) : IHeaderButtonHandler {
        public bool ButtonDetails(int index, ref Bitmap iconOut, ref string sToolTipOut) {
            Bitmap prior = iconOut;
            (bool shown, iconOut, sToolTipOut) = actions.At(index)
                .Map(action => (true,
                    Session.Run(action.Presentation.Drawn.Traverse(icon => Icons.Raster(icon, IconSlot.PanelButton, Some(section))).As()).ToOption().Flatten().IfNone(prior),
                    action.Presentation.Text))
                .IfNone((false, prior, sToolTipOut));
            return shown;
        }

        public bool OnButtonClicked(int index)
            => Session.Run(actions.At(index).Traverse(Execute).As()).Exists(static outcome => outcome.Exists(static ran => ran));

        private static IO<bool> Execute(CommandItem<IO<Unit>>.Run action)
            => from doc in IO.lift(static () => Optional(RhinoDoc.ActiveDoc))
               from enabled in action.Enabled.Map(rule => rule.Holds(doc)).IfNone(IO.pure(value: true))
               from run in when(enabled, action.Action).As()
               select enabled;

        public Rectangle ButtonRect(int index, Rectangle rectHeader)
            => actions.At(index).Map(_ => Session.Run(IconSlot.PanelButton.Device(Some(section))).Match(
                Succ: size =>
                    (Math.Min(size.Width, rectHeader.Height), (long)index + 1L) switch {
                        (int side, long count) when side > 0 && count * side <= rectHeader.Width =>
                            new Rectangle(rectHeader.Right - (int)(count * side), rectHeader.Top + (rectHeader.Height - side) / 2, side, side),
                        _ => Rectangle.Empty,
                    },
                Fail: static _ => Rectangle.Empty)).IfNone(Rectangle.Empty);

        public void DeleteThis() { }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class DefinedSection : EtoCollapsibleSection3, ICollapsibleSection {
    private readonly HostView.Section _view;
    private readonly HostedSection _hosted;

    internal DefinedSection(HostView.Section view, Func<EtoCollapsibleSection, IO<Mounted>> mount) {
        _view = view;
        _hosted = new HostedSection(this, view.Actions, None, static () => false, visible: false, mount(this));
    }

    // --- [IDENTITY]

    Guid ICollapsibleSection.Id => _view.Identity.GUID;

    public override string SettingsTag => _view.Identity.GUID.ToString("D");

    public override LocalizeStringPair Caption => _view.Title;

    public override Guid PlugInId => Session.PlugIn.Map(static plugIn => plugIn.Id).IfFail(Guid.Empty);

    public override int SectionHeight => _hosted.Height;

    public override bool Hidden => _hosted.Hidden;

    public override IHeaderButtonHandler NewHeaderButtonHandler() => _hosted.Header.IfNone(base.NewHeaderButtonHandler);

    // --- [CALLBACKS]

    public override void HolderVisible(bool visible) => _hosted.Visible(visible);

    public override void UpdateView(uint flags) => _hosted.Reread();

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _hosted).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}
