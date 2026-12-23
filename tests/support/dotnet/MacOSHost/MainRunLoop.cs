using CoreFoundation;
#if !MACOS
using Foundation;
#endif

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MainRunLoop {
    internal static void Pump(Task work) {
        NSRunLoop main = NSRunLoop.Main;
        using CFRunLoop loop = CFRunLoop.Main;
        using NSMachPort port = new();
        bool completed = false;
        port.ScheduleInRunLoop(main, NSRunLoopMode.Default);
        try {
            work.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => DispatchQueue.MainQueue.DispatchAsync(() => {
                completed = true;
                main.Stop();
            }));
            while (!completed) {
                using NSAutoreleasePool turn = new();
                _ = loop.RunInMode(CFRunLoop.ModeDefault, double.PositiveInfinity, returnAfterSourceHandled: true) switch {
                    CFRunLoopExitReason.Finished when !completed => throw new InvalidOperationException("The main run loop lost its event sources before the host run completed."),
                    var reason => reason,
                };
            }
        } finally {
            port.RemoveFromRunLoop(main, NSRunLoopMode.Default);
        }
    }
}
