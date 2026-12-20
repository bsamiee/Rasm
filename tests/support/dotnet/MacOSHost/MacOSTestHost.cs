using Xunit.MicrosoftTestingPlatform;
using Xunit.Sdk;
using Xunit.v3;

[assembly: Parallelization(Mode = ParallelMode.None)]

namespace Rasm.Testing;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MacOSTestHost {
    private static async Task<int> Main(string[] args) {
        using NSAutoreleasePool pool = new();
        Task<int> run = Task.Run(() => TestPlatformTestFramework.RunAsync(args, static (builder, arguments) => builder.AddSelfRegisteredExtensions(arguments)));
        MainRunLoop.Pump(run);
        return await run;
    }
}
