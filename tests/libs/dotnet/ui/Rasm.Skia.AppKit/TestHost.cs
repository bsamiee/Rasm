using CoreFoundation;
using Rasm.Editing;
using Rasm.Skia.Hosting;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Skia.AppKit.Tests.TestHost))]

namespace Rasm.Skia.AppKit.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class TestHost {
    internal sealed class Window : NSWindow {
        internal Window(CGRect frame) : base(frame, NSWindowStyle.Borderless, NSBackingStore.Buffered, deferCreation: false) => ReleaseWhenClosed(value: false);

        internal NSView Content => Assert.IsType<NSView>(ContentView, exactMatch: false);

        internal NSView Overlay => Assert.IsType<NSView>(Merged.Superview, exactMatch: false);

        internal NSView[] Panes => Assert.IsType<NSView>(Merged.ContentView, exactMatch: false).Subviews;

        private NSGlassEffectContainerView Merged => Assert.Single(Content.Subviews.SelectMany(static child => child.Subviews).OfType<NSGlassEffectContainerView>());

        internal CoveredView Covered(uint key) => new(new Key.Ordinal(key), Content.Handle);

        protected override void Dispose(bool disposing) {
            if (disposing && Handle != IntPtr.Zero) Close();
            base.Dispose(disposing);
        }
    }

    public TestHost() => RunAsync(static () => {
        NSApplication.Init();
        NSApplication.SharedApplication.ActivationPolicy = NSApplicationActivationPolicy.Prohibited;
    }).GetAwaiter().GetResult();

    internal static Task RunAsync(Action work) {
        TaskCompletionSource done = new(TaskCreationOptions.RunContinuationsAsynchronously);
        DispatchQueue.MainQueue.DispatchAsync(() => {
            try {
                work();
                done.SetResult();
            } catch (Exception error) {
                done.SetException(error);
            }
        });
        return done.Task;
    }
}
