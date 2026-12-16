using CoreFoundation;
using Xunit.MicrosoftTestingPlatform;
using Xunit.Sdk;
using Xunit.v3;

[assembly: Parallelization(Mode = ParallelMode.None)]

namespace Rasm.Testing;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MacOSTestHost {
    private static async Task<int> Main(string[] args) {
        using NSMachPort port = new();
        port.ScheduleInRunLoop(NSRunLoop.Main, NSRunLoopMode.Default);
        CFRunLoop loop = CFRunLoop.Main;
        Task<int> run = Task.Run(() => TestPlatformTestFramework.RunAsync(args, static (builder, arguments) => builder.AddSelfRegisteredExtensions(arguments)), CancellationToken.None);
        run.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => DispatchQueue.MainQueue.DispatchAsync(loop.Stop));
        loop.Run();
        return await run.ConfigureAwait(false);
    }
}
