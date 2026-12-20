using Eto.Drawing;
using Eto.Forms;
using Microsoft.Extensions.Time.Testing;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Eto.Panes;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Styling;
using Xunit;

namespace Rasm.Presentation.Eto.Tests;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RasterPage : IDisposable, IAsyncDisposable {

    // --- [STATE]

    private readonly Atom<Seq<IDisposable>> _opened = Atom(Seq<IDisposable>());

    internal RasterPage() => Host = new RasterPaneHost(Clock);

    internal RasterPage(Size client) : this() {
        try {
            Show(client);
        } catch {
            Dispose();
            throw;
        }
    }

    internal FakeTimeProvider Clock { get; } = new();

    internal RasterPaneHost Host { get; }

    internal Form Owner { get; } = new() { ShowActivated = false, ShowInTaskbar = false };

    internal FloatingForm Popup => Assert.Single(Application.Instance.Windows.OfType<FloatingForm>(), window => window.Owner == Owner);

    internal static Task<RasterPage> ShownAsync(Size client) => Application.Instance.InvokeAsync(() => new RasterPage(client));

    internal void Show(Size client) {
        Owner.Content = Host.Docked;
        Owner.ClientSize = client;
        Owner.Show();
    }

    // --- [SESSIONS]

    internal InterfaceSession<TState> Opened<TState>(Interface<TState> declared, StateSource<TState> state, StateSource<SessionLayout> layout) where TState : notnull
        => (from appearance in Host.Appearance
            from store in Store.Open(state, appearance.Format)
            from kept in _opened.SwapIO(held => held.Add(store))
            from session in (declared with { Theme = theme => declared.Theme(theme) with { Motion = MotionLevel.None } }).Open(Host, store, layout, Clock)
            from shown in _opened.SwapIO(held => held.Add(session))
            select session).Run();

    // --- [LIFETIME]

    public ValueTask DisposeAsync() => new(Application.Instance.InvokeAsync(Dispose));

    public void Dispose() {
        using (Owner) {
            try {
                _opened.Value.Rev().Iter(static held => held.Dispose());
            } finally {
                Owner.Content = null;
                Host.Dispose();
                Owner.Close();
            }
        }
    }
}
