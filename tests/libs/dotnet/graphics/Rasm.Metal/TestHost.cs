using Metal;

namespace Rasm.Metal.Tests;

// --- [COMPOSITION] ----------------------------------------------------------------------

internal static class TestHost {
    private static async Task<int> Main(string[] args) {
        try {
            return await Task.Run(() => MicrosoftTestingPlatformApplication.RunAsync(args)).ConfigureAwait(false);
        } finally {
            using NSAutoreleasePool pool = new();
            Optional(MTLDevice.SystemDefault).IfSome(PassEncoder.DisposeCached);
        }
    }
}
