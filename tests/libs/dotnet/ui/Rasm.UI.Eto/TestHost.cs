using Eto.Forms;
using Eto.Mac;
using MonoMac.AppKit;
using Xunit.MicrosoftTestingPlatform;

namespace Rasm.UI.Eto.Tests;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class TestHost {
    private static async Task<int> Main(string[] args) {
        if (!OperatingSystem.IsMacOS())
            return await TestPlatformTestFramework.RunAsync(args, SelfRegisteredExtensions.AddSelfRegisteredExtensions).ConfigureAwait(false);

        using Application application = new(new Platform());
        NSApplication.SharedApplication.ActivationPolicy = NSApplicationActivationPolicy.Prohibited;
        application.Attach().Run();
        Task<int> tests = Task.Run(() => TestPlatformTestFramework.RunAsync(args, SelfRegisteredExtensions.AddSelfRegisteredExtensions), CancellationToken.None);
        while (!tests.IsCompleted)
            application.RunIteration();

        return await tests.ConfigureAwait(false);
    }
}
