using CoreFoundation;
using Eto;
using Eto.Forms;

[assembly: DoNotParallelize]

namespace Rasm.UI.Eto.Tests;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class TestHost {
    private static async Task<int> Main(string[] args) {
        using Application application = new(Platforms.macOS);
        NSApplication.SharedApplication.ActivationPolicy = NSApplicationActivationPolicy.Prohibited;
        application.Attach().Run();
        Task<int> tests = Task.Run(() => MicrosoftTestingPlatformApplication.RunAsync(args), CancellationToken.None);
        using CFRunLoop loop = CFRunLoop.Main;
        tests.ConfigureAwait(false).GetAwaiter().OnCompleted(() => application.AsyncInvoke(loop.Stop));
        loop.Run();

        return await tests.ConfigureAwait(false);
    }
}
