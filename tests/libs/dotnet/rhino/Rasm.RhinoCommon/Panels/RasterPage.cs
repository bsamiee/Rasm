using Eto.Drawing;
using Eto.Forms;
using Microsoft.Extensions.Time.Testing;
using Rasm.Editing;
using Rasm.RhinoCommon.Panels;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Panels;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class RasterPage : IDisposable, IAsyncDisposable {
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);

    internal FakeTimeProvider Clock { get; } = new();
    internal EtoPaneHost Host { get; }
    internal Form Owner { get; } = new() { ShowActivated = false, ShowInTaskbar = false };

    internal RasterPage() => Host = new EtoPaneHost(Clock);

    internal RasterPage(Size client) : this() {
        try {
            Show(client);
        } catch {
            Dispose();
            throw;
        }
    }

    internal static Task<RasterPage> ShownAsync(Size client) => Application.Instance.InvokeAsync(() => new RasterPage(client));

    internal FloatingForm Popup => Assert.Single(Application.Instance.Windows.OfType<FloatingForm>(), window => window.Owner == Owner);

    internal void Show(Size client) {
        Owner.Content = Host.Docked;
        Owner.ClientSize = client;
        Owner.Show();
    }

    internal InterfaceSession<TState> Opened<TState>(Interface<TState> declared, StateSource<TState> state, StateSource<SessionLayout> layout) where TState : notnull
        => Session.Run(Scopes.Retained((declared with { Theme = theme => declared.Theme(theme) with { Motion = MotionLevel.None } })
            .Open(Host, state, Clock, layout), static session => session.Close()).Scoped(Some(_scope))).ThrowIfFail();

    private IO<Unit> Closed => Scopes.Closed(_scope).Ensuring(
        IO.lift(() => { Owner.Content = null; })
            .Ensuring(IO.lift(Host.Dispose))
            .Ensuring(IO.lift(Owner.Close))
            .Ensuring(IO.lift(Owner.Dispose)).OnMainThread);

    public async ValueTask DisposeAsync() => _ = await Closed.RunAsync(CancellationToken.None).ConfigureAwait(false);

    public void Dispose() => Scopes.Retire(Closed);
}
