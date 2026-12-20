using Xunit.MicrosoftTestingPlatform;
using Xunit.Sdk;
using Xunit.v3;

[assembly: Parallelization(Mode = ParallelMode.None)]

namespace Rasm.Testing;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MacOSTestHost {
    private static Task<int> Main(string[] args) {
        Task<int> run = Task.Run(() => TestPlatformTestFramework.RunAsync(args, static (builder, arguments) => builder.AddSelfRegisteredExtensions(arguments)), CancellationToken.None);
        MainRunLoop.Pump(run);
        return run;
    }
}
