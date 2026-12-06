namespace Rasm.Metal.Tests;

// --- [COMPOSITION] ----------------------------------------------------------------------

internal static class TestHost {
    private static Task<int> Main(string[] args) =>
        Task.Run(() => MicrosoftTestingPlatformApplication.RunAsync(args));
}
