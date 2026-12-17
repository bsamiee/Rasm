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
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Xunit;

namespace Rasm.UI.Eto.Tests.Mounting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class InterfaceSessionTests : IAsyncLifetime {

    // --- [INSPECTOR]

    private sealed record Inspector(bool Expanded, double Amount);

    private readonly FakeTimeProvider _time = new();
    private readonly StateSource<Inspector> _source = StateSource.Held(new Inspector(Expanded: true, 3d));
    private readonly Tool<Inspector> _tool = new("Edit", new Group<Inspector>(
        new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))));
    private readonly Pane<Inspector> _pane = new(nameof(Inspector), new Place.Floating(UnitPoint.Center),
        new Group<Inspector>(new Field<Inspector, double>(Property.Of(static (Inspector state) => state.Amount)))) {
        Open = Some(new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))),
    };

    private Option<(RasterPaneHost Host, Form Owner, Store<Inspector> Store)> _opened;

    // --- [LIFETIME]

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

    // --- [CANCELLATION]

    [Fact(Timeout = 15000)]
    public async Task CancellingEachQuestionDismissesOnlyItsOwnDialog() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource earlier = CancellationTokenSource.CreateLinkedTokenSource(token);
        using CancellationTokenSource later = CancellationTokenSource.CreateLinkedTokenSource(token);
        using EnvIO first = EnvIO.New(token: earlier.Token);
        using EnvIO second = EnvIO.New(token: later.Token);
        (RasterPaneHost Host, Form Owner, Store<Inspector> Store) page = Assert.Single(_opened.ToSeq());
        Interface<Inspector> declared = new(_tool) { Theme = static theme => theme with { Motion = MotionLevel.None } };
        InterfaceSession<Inspector> session = await Application.Instance.InvokeAsync(() =>
            declared.Open(page.Host, page.Store, StateSource.Held(new SessionLayout(_tool.Key)), _time).Run());
        try {
            Seq<Key> original = (await session.Mounted.RunAsync(token)).Panes.Map(static pane => pane.Pane).Strict();
            Question<Inspector> apply = new("Apply changes?", Assert.Single(await _source.Read.RunAsync(token)),
                new Group<Inspector>(new Field<Inspector, double>(Property.Of(static (Inspector model) => model.Amount))));
            Question<Inspector> save = apply with { Title = "Save a copy?" };
            bool Visible(Question<Inspector> question)
                => session.Mounted.Run().Spoken.Values
                    .SelectMany(static tree => tree.Flattened).Any(node => node.Spoken.Label == Some(question.Title));
            (Task<Option<Inspector>> applying, Task<Option<Inspector>> saving) = await Application.Instance.InvokeAsync(() => {
                Task<Option<Inspector>> one = session.Ask(apply).RunAsync(first).AsTask();
                Assert.True(Visible(apply));
                Task<Option<Inspector>> two = session.Ask(save).RunAsync(second).AsTask();
                Assert.True(Visible(save));
                return (one, two);
            });

            await Application.Instance.InvokeAsync(earlier.Cancel);
            _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => applying.WaitAsync(token));
            bool stillAsking = Visible(save);
            await Application.Instance.InvokeAsync(later.Cancel);
            _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => saving.WaitAsync(token));

            Assert.True(stillAsking);
            Assert.Equal<Key>(original, (await session.Mounted.RunAsync(token)).Panes.Map(static pane => pane.Pane));
        } finally {
            await Application.Instance.InvokeAsync(() => {
                earlier.Cancel();
                later.Cancel();
                session.Dispose();
            });
        }
    }

    [Fact]
    public Task EscapeCancelsTheActiveOperationBeforeClosingItsPane()
        => Application.Instance.InvokeAsync(() => {
            (RasterPaneHost Host, Form Owner, Store<Inspector> Store) page = Assert.Single(_opened.ToSeq());
            Atom<bool> active = Atom(value: true);
            Interface<Inspector> declared = new(_tool) {
                Panes = [_pane],
                Theme = static theme => theme with { Motion = MotionLevel.None },
                Cancel = (_, _, unhide) => active.Value ? Some(active.SwapIO(static _ => false).Map(static _ => unit)) : unhide,
            };
            using InterfaceSession<Inspector> session = declared.Open(page.Host, page.Store, StateSource.Held(new SessionLayout(_tool.Key)), _time).Run();
            Key pane = new Key.Named(_pane.Name);
            Assert.Contains(session.Mounted.Run().Panes, mounted => mounted.Pane == pane);
            page.Host.Apply([new PaneChange.Focused(Some(pane))]).Run();
            Control.ICallback callbacks = Assert.IsType<Control.ICallback>(((ICallbackSource)page.Host.Docked).Callback, exactMatch: false);
            KeyEventArgs cancel = new(Keys.Escape, KeyEventType.KeyDown, keyChar: null);
            callbacks.OnKeyDown(page.Host.Docked, cancel);
            callbacks.OnKeyUp(page.Host.Docked, new KeyEventArgs(Keys.Escape, KeyEventType.KeyUp, keyChar: null));

            Assert.True(cancel.Handled);
            Assert.False(active.Value);
            Assert.True(Assert.Single(_source.Read.Run()).Expanded);
            callbacks.OnKeyDown(page.Host.Docked, new KeyEventArgs(Keys.Escape, KeyEventType.KeyDown, keyChar: null));
            Assert.False(Assert.Single(_source.Read.Run()).Expanded);
            Assert.DoesNotContain(session.Mounted.Run().Panes, mounted => mounted.Pane == pane);
        });

    // --- [PAGES]

    [Fact]
    public Task ASessionWithNoKeptLayoutOpensOnItsStartPageWhateverTheTabOrder()
        => Application.Instance.InvokeAsync(() => {
            (RasterPaneHost Host, Form Owner, Store<Inspector> Store) page = Assert.Single(_opened.ToSeq());
            Tool<Inspector> review = new("Review", new Group<Inspector>(new Field<Inspector, double>(Property.Of(static (Inspector state) => state.Amount))));
            StateSource<SessionLayout> unkept = new(IO.pure(Seq<SessionLayout>()), Source.empty<Unit>(), static _ => unitIO);
            Interface<Inspector> declared = new(_tool, review) { Start = Some(review.Key), Theme = static theme => theme with { Motion = MotionLevel.None } };
            using InterfaceSession<Inspector> session = declared.Open(page.Host, page.Store, unkept, _time).Run();

            Assert.Equal(new Key.Named("Review"), session.Shown.Run().Layout.Tool);
        });

    // --- [VISIBILITY]

    [Fact]
    public Task AnUnboundPaneAnnouncesTheRefusalOnceAcrossLayouts()
        => Application.Instance.InvokeAsync(() => {
            (RasterPaneHost Host, Form Owner, Store<Inspector> Store) page = Assert.Single(_opened.ToSeq());
            Pane<Inspector> pane = _pane with {
                Open = None,
                Width = Sizing.Fill with { Limits = new Limits(Some<Metric>(new Metric.Points(float.MaxValue)), None) },
            };
            Interface<Inspector> declared = new(_tool) {
                Panes = [pane],
                Theme = static theme => theme with { Motion = MotionLevel.None },
            };
            using InterfaceSession<Inspector> session = declared.Open(page.Host, page.Store, StateSource.Held(new SessionLayout(_tool.Key)), _time).Run();
            Option<string> label = Some($"{pane.Name} {UIReason.Unfit.Message}");
            Mount first = session.Mounted.Run();
            Assert.Equal(UIReason.Unfit, first.Unfit[pane.Key]);
            Assert.Single(first.Spoken.Values.ToSeq().Bind(static tree => tree.Flattened), node => node.Spoken.Label == label);

            session.Show(identity).Run();
            Mount next = session.Mounted.Run();
            Assert.Single(next.Spoken.Values.ToSeq().Bind(static tree => tree.Flattened), node => node.Spoken.Label == label);
        });

    [Fact]
    public Task ClosingThePanelKeepsBothPanesAndHidingTheSessionKeepsOnlyTheIndependentPicture()
        => Application.Instance.InvokeAsync(() => {
            (RasterPaneHost Host, Form Owner, Store<Inspector> Store) page = Assert.Single(_opened.ToSeq());
            Pane<Inspector> picture = _pane with { WhileHidden = true };
            Pane<Inspector> controls = new(nameof(Inspector.Expanded), new Place.Floating(UnitPoint.Top),
                new Group<Inspector>(new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))));
            Interface<Inspector> declared = new(_tool) {
                Panes = [picture, controls],
                Theme = static theme => theme with { Motion = MotionLevel.None },
            };
            using InterfaceSession<Inspector> session = declared.Open(page.Host, page.Store,
                StateSource.Held(new SessionLayout(_tool.Key) { Panel = PanelState.Undocked }), _time).Run();
            Key pane = new Key.Named(picture.Name);
            Key other = new Key.Named(controls.Name);
            Assert.Contains(session.Mounted.Run().Panes, mounted => mounted.Pane != pane && mounted.Pane != other);

            session.Show(static state => state with { Layout = state.Layout with { Panel = PanelState.Closed } }).Run();
            Assert.Equal(toHashSet(Seq(pane, other)), toHashSet(session.Mounted.Run().Panes.Map(static mounted => mounted.Pane)));

            session.Show(static state => state with { Hidden = true }).Run();
            Assert.Equal(pane, Assert.Single(session.Mounted.Run().Panes).Pane);
        });
}
