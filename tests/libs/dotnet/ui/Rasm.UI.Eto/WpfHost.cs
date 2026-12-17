using Eto;
using Eto.Forms;
using Xunit;
using Xunit.Sdk;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(Rasm.UI.Eto.Tests.WpfHost))]
[assembly: Parallelization(Mode = ParallelMode.None)]

namespace Rasm.UI.Eto.Tests;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class WpfHost : IAsyncLifetime {

    // --- [LIFETIME]

    private readonly TaskCompletionSource _started = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Thread _dispatcher;

    public WpfHost() {
        _dispatcher = new Thread(() => {
            using Application application = new(Platforms.Wpf);
            application.Initialized += (_, _) => _started.SetResult();
            application.Run();
        }) { IsBackground = true, Name = nameof(WpfHost) };
        _dispatcher.SetApartmentState(ApartmentState.STA);
    }

    public ValueTask InitializeAsync() {
        _dispatcher.Start();
        return new ValueTask(_started.Task);
    }

    public async ValueTask DisposeAsync() {
        await Application.Instance.InvokeAsync(Application.Instance.Quit).ConfigureAwait(false);
        _dispatcher.Join();
    }
}
