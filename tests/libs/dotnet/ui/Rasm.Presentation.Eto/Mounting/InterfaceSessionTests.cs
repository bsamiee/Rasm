using Eto;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Styling;
using Xunit;

namespace Rasm.Presentation.Eto.Tests.Mounting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class InterfaceSessionTests {

    // --- [INSPECTOR]

    private sealed record Inspector(bool Expanded, double Amount);

    private static readonly Size s_client = new(640, 480);

    private readonly StateSource<Inspector> _source = StateSource.Held(new Inspector(Expanded: true, 3d));
    private readonly Tool<Inspector> _tool = new("Edit", new Group<Inspector>(
        new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))));
    private readonly Pane<Inspector> _pane = new(nameof(Inspector), new Place.Floating(UnitPoint.Center),
        new Group<Inspector>(new Field<Inspector, double>(Property.Of(static (Inspector state) => state.Amount)))) {
        Open = Some(new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))),
    };

    // --- [CANCELLATION]

    [Fact(Timeout = 15000)]
    public async Task CancellingEachQuestionDismissesOnlyItsOwnDialog() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource earlier = CancellationTokenSource.CreateLinkedTokenSource(token);
        using CancellationTokenSource later = CancellationTokenSource.CreateLinkedTokenSource(token);
        using EnvIO first = EnvIO.New(token: earlier.Token);
        using EnvIO second = EnvIO.New(token: later.Token);
        await using RasterPage page = await RasterPage.ShownAsync(s_client);
        try {
            InterfaceSession<Inspector> session = await Application.Instance.InvokeAsync(() =>
                page.Opened(new Interface<Inspector>(_tool), _source, StateSource.Held(new SessionLayout(_tool.Key))));
            Seq<Key> Panes() => session.Mounted.Run().Panes.Map(static pane => pane.Pane).Strict();
            Seq<Key> original = await Application.Instance.InvokeAsync(Panes);
            Question<Inspector> apply = new("Apply changes?", Assert.Single(await _source.Read.RunAsync(token)),
                new Group<Inspector>(new Field<Inspector, double>(Property.Of(static (Inspector model) => model.Amount))));
            Question<Inspector> save = apply with { Title = "Save a copy?" };
            bool Visible(Question<Inspector> question)
                => session.Mounted.Run().Spoken.Values
                    .SelectMany(static tree => tree.Flattened).Any(node => node.Spoken.Label == Some(question.Title));
            (Task<Option<Inspector>> applying, bool applyShown) = await Application.Instance.InvokeAsync(() => (session.Ask(apply).RunAsync(first).AsTask(), Visible(apply)));
            (Task<Option<Inspector>> saving, bool saveShown) = await Application.Instance.InvokeAsync(() => (session.Ask(save).RunAsync(second).AsTask(), Visible(save)));
            Assert.Equal((true, true), (applyShown, saveShown));

            await Application.Instance.InvokeAsync(earlier.Cancel);
            _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => applying.WaitAsync(token));
            Assert.Equal((false, true), await Application.Instance.InvokeAsync(() => (Visible(apply), Visible(save))));
            await Application.Instance.InvokeAsync(later.Cancel);
            _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => saving.WaitAsync(token));

            Assert.Equal<Key>(original, await Application.Instance.InvokeAsync(Panes));
        } finally {
            await Application.Instance.InvokeAsync(() => {
                earlier.Cancel();
                later.Cancel();
            });
        }
    }

    [Fact]
    public Task EscapeCancelsTheActiveOperationBeforeClosingItsPane()
        => Application.Instance.InvokeAsync(() => {
            using RasterPage page = new(s_client);
            Atom<bool> active = Atom(value: true);
            InterfaceSession<Inspector> session = page.Opened(new Interface<Inspector>(_tool) {
                Panes = [_pane],
                Cancel = (_, _, unhide) => active.Value ? Some(active.SwapIO(static _ => false).Map(static _ => unit)) : unhide,
            }, _source, StateSource.Held(new SessionLayout(_tool.Key)));
            Assert.Contains(session.Mounted.Run().Panes, mounted => mounted.Pane == _pane.Key);
            page.Host.Apply([new PaneChange.Focused(Some(_pane.Key))]).Run();
            Control.ICallback callbacks = Assert.IsType<Control.ICallback>(((ICallbackSource)page.Host.Docked).Callback, exactMatch: false);
            KeyEventArgs cancel = new(Keys.Escape, KeyEventType.KeyDown, keyChar: null);
            callbacks.OnKeyDown(page.Host.Docked, cancel);
            callbacks.OnKeyUp(page.Host.Docked, new KeyEventArgs(Keys.Escape, KeyEventType.KeyUp, keyChar: null));

            Assert.True(cancel.Handled);
            Assert.False(active.Value);
            Assert.True(Assert.Single(_source.Read.Run()).Expanded);
            callbacks.OnKeyDown(page.Host.Docked, new KeyEventArgs(Keys.Escape, KeyEventType.KeyDown, keyChar: null));
            Assert.False(Assert.Single(_source.Read.Run()).Expanded);
            Assert.DoesNotContain(session.Mounted.Run().Panes, mounted => mounted.Pane == _pane.Key);
        });

    // --- [PAGES]

    [Fact]
    public Task ASessionWithNoKeptLayoutOpensOnItsStartPageWhateverTheTabOrder()
        => Application.Instance.InvokeAsync(() => {
            using RasterPage page = new(s_client);
            Tool<Inspector> review = new("Review", new Group<Inspector>(new Field<Inspector, double>(Property.Of(static (Inspector state) => state.Amount))));
            StateSource<SessionLayout> unkept = new(IO.pure(Seq<SessionLayout>()), Source.empty<Unit>(), static _ => unitIO);
            InterfaceSession<Inspector> session = page.Opened(new Interface<Inspector>(_tool, review) { Start = Some(review.Key) }, _source, unkept);

            Assert.Equal(review.Key, session.Shown.Run().Layout.Tool);
        });

    // --- [VISIBILITY]

    [Fact]
    public Task AnUnboundPaneAnnouncesItsRefusalOnceWhenAnotherPaneTurnsUnfit()
        => Application.Instance.InvokeAsync(() => {
            using RasterPage page = new(s_client);
            Tool<Inspector> review = new("Review", new Group<Inspector>(new Field<Inspector, double>(Property.Of(static (Inspector state) => state.Amount))));
            Pane<Inspector> everywhere = _pane with {
                Open = None,
                Width = Sizing.Fill with { Limits = new Limits(Some<Metric>(new Metric.Points(float.MaxValue)), None) },
            };
            Pane<Inspector> reviewing = everywhere with { Name = nameof(Inspector.Amount), Tools = [review.Key] };
            InterfaceSession<Inspector> session = page.Opened(new Interface<Inspector>(_tool, review) { Panes = [everywhere, reviewing] },
                _source, StateSource.Held(new SessionLayout(_tool.Key)));
            int Announced(Pane<Inspector> pane)
                => session.Mounted.Run().Spoken.Values.ToSeq().Bind(static tree => tree.Flattened)
                    .Count(node => node.Spoken.Label == Some($"{pane.Name} {PresentationReason.Unfit.Message}"));
            Assert.Equal((1, 0), (Announced(everywhere), Announced(reviewing)));

            session.Show(state => state with { Layout = state.Layout with { Tool = review.Key } }).Run();

            Assert.Equal((1, 1), (Announced(everywhere), Announced(reviewing)));
        });

    [Fact]
    public Task ClosingThePanelKeepsBothPanesAndHidingTheSessionKeepsOnlyTheIndependentPicture()
        => Application.Instance.InvokeAsync(() => {
            using RasterPage page = new(s_client);
            Pane<Inspector> picture = _pane with { WhileHidden = true };
            Pane<Inspector> controls = new(nameof(Inspector.Expanded), new Place.Floating(UnitPoint.Top),
                new Group<Inspector>(new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))));
            InterfaceSession<Inspector> session = page.Opened(new Interface<Inspector>(_tool) { Panes = [picture, controls] }, _source,
                StateSource.Held(new SessionLayout(_tool.Key) { Panel = PanelState.Undocked }));
            Assert.Contains(session.Mounted.Run().Panes, mounted => mounted.Pane != picture.Key && mounted.Pane != controls.Key);

            session.Show(static state => state with { Layout = state.Layout with { Panel = PanelState.Closed } }).Run();
            Assert.Equal(toHashSet(Seq(picture.Key, controls.Key)), toHashSet(session.Mounted.Run().Panes.Map(static mounted => mounted.Pane)));

            session.Show(static state => state with { Hidden = true }).Run();
            Assert.Equal(picture.Key, Assert.Single(session.Mounted.Run().Panes).Pane);
        });
}
