using Eto;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Extensions.Time.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Xunit;

namespace Rasm.UI.Eto.Tests.Panes;

public sealed class SessionTests : IAsyncLifetime {
    private sealed record Inspector(bool Expanded, double Amount);

    private readonly FakeTimeProvider _time = new();
    private readonly StateSource<Inspector> _source = StateSource.Held(new Inspector(true, 3d));
    private readonly Tool<Inspector> _tool = new("Edit", new Group<Inspector>(
        new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))));
    private readonly Pane<Inspector> _pane = new(nameof(Inspector), new Place.Floating(UnitPoint.Center),
        new Group<Inspector>(new Field<Inspector, double>(Property.Of(static (Inspector state) => state.Amount)))) {
        Open = Some(new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))),
    };

    private Option<(RasterPaneHost Host, Form Owner, Store<Inspector> Store)> _opened;

    public ValueTask InitializeAsync()
        => new(Application.Instance.InvokeAsync(() => {
            RasterPaneHost host = new(_time);
            Form owner = new() { Content = host.Docked, ClientSize = new Size(640, 480), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            _opened = Some((host, owner, Store.Open(_source, host.Appearance.Run().Format).Run()));
        }));

    public ValueTask DisposeAsync()
        => new(Application.Instance.InvokeAsync(() => _opened.Iter(static page => {
            page.Store.Dispose();
            page.Owner.Content = null;
            page.Owner.Close();
            page.Owner.Dispose();
            page.Host.Dispose();
        })));

    [Fact]
    public Task EscapeCancelsTheActiveOperationBeforeClosingItsPane()
        => Application.Instance.InvokeAsync(() => {
            var page = Assert.Single(_opened.ToSeq());
            Atom<bool> active = Atom(true);
            Interface<Inspector> declared = new(_tool) {
                Panes = [_pane],
                Theme = static (_, theme) => theme with { Motion = MotionLevel.None },
                Cancel = (_, _, unhide) => active.Value ? Some(active.SwapIO(static _ => false).Map(static _ => unit)) : unhide,
            };
            using InterfaceSession<Inspector> session = InterfaceSession.Open(page.Host, page.Store, StateSource.Held(new SessionLayout(_tool.Key)), declared, _time).Run();
            Key pane = new Key.Named(_pane.Name);
            Assert.Contains(session.Mounted.Run().Panes, mounted => mounted.Pane == pane);
            page.Host.Apply([new PaneChange.Focused(Some(pane))]).Run();
            Control.ICallback callbacks = Assert.IsAssignableFrom<Control.ICallback>(((ICallbackSource)page.Host.Docked).Callback);
            KeyEventArgs cancel = new(Keys.Escape, KeyEventType.KeyDown, null);
            callbacks.OnKeyDown(page.Host.Docked, cancel);
            callbacks.OnKeyUp(page.Host.Docked, new KeyEventArgs(Keys.Escape, KeyEventType.KeyUp, null));

            Assert.True(cancel.Handled);
            Assert.False(active.Value);
            Assert.True(Assert.Single(_source.Read.Run()).Expanded);
            callbacks.OnKeyDown(page.Host.Docked, new KeyEventArgs(Keys.Escape, KeyEventType.KeyDown, null));
            Assert.False(Assert.Single(_source.Read.Run()).Expanded);
            Assert.DoesNotContain(session.Mounted.Run().Panes, mounted => mounted.Pane == pane);
        });

    [Fact]
    public Task ClosingThePanelKeepsBothPanesAndHidingTheSessionKeepsOnlyTheIndependentPicture()
        => Application.Instance.InvokeAsync(() => {
            var page = Assert.Single(_opened.ToSeq());
            Pane<Inspector> picture = _pane with { WhileHidden = true };
            Pane<Inspector> controls = new(nameof(Inspector.Expanded), new Place.Floating(UnitPoint.Top),
                new Group<Inspector>(new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))));
            Interface<Inspector> declared = new(_tool) {
                Panes = [picture, controls],
                Theme = static (_, theme) => theme with { Motion = MotionLevel.None },
            };
            using InterfaceSession<Inspector> session = InterfaceSession.Open(page.Host, page.Store,
                StateSource.Held(new SessionLayout(_tool.Key) { Panel = PanelState.Undocked }), declared, _time).Run();
            Key pane = new Key.Named(picture.Name);
            Key other = new Key.Named(controls.Name);
            Assert.Contains(session.Mounted.Run().Panes, mounted => mounted.Pane != pane && mounted.Pane != other);

            session.Show(static state => state with { Layout = state.Layout with { Panel = PanelState.Closed } }).Run();
            Assert.Equal(toHashSet(Seq(pane, other)), toHashSet(session.Mounted.Run().Panes.Map(static mounted => mounted.Pane)));

            session.Show(static state => state with { Hidden = true }).Run();
            Assert.Equal(pane, Assert.Single(session.Mounted.Run().Panes).Pane);
        });
}
