using CoreFoundation;
#if !MACOS
using Foundation;
#endif

namespace Rasm.Testing;

internal static class MainRunLoop {
    internal static void Pump(Task work) {
        using NSMachPort port = new();
        port.ScheduleInRunLoop(NSRunLoop.Main, NSRunLoopMode.Default);
        CFRunLoop loop = CFRunLoop.Main;
        bool completed = false;
        work.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => DispatchQueue.MainQueue.DispatchAsync(() => {
            completed = true;
            loop.Stop();
        }));
        while (!completed)
            _ = loop.RunInMode(CFRunLoop.ModeDefault, double.PositiveInfinity, returnAfterSourceHandled: true) switch {
                CFRunLoopExitReason.Finished when !completed => throw new InvalidOperationException("The main run loop lost its event sources before the host run completed."),
                var reason => reason,
            };
    }
}
