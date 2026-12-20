using System.ComponentModel;
using System.Runtime.InteropServices;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Input;
using SkiaSharp;
using Xunit;

namespace Rasm.Presentation.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed partial class WpfDialogTests {

    // --- [WINDOWS]

    private delegate void WindowEvent(nint hook, uint kind, nint window, int id, int child, uint thread, uint time);

    [LibraryImport("user32", SetLastError = true)]
    private static partial nint SetWinEventHook(uint first, uint last, nint module, WindowEvent callback, uint process, uint thread, uint flags);

    [LibraryImport("user32", SetLastError = true)]
    private static partial int UnhookWinEvent(nint hook);

    [LibraryImport("user32")]
    private static partial nint GetWindow(nint window, uint relation);

    [LibraryImport("user32", SetLastError = true)]
    private static partial int PostMessageW(nint window, uint message, nuint wParam, nint lParam);

    // --- [CANCELLATION]

    public static TheoryData<FileChoice> Choices => [FileChoice.Open, FileChoice.Save, FileChoice.Folder];

    [Theory(Timeout = 30000, DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(Choices))]
    public async Task ClosingTheSystemFileDialogAnswersThePaneWithNoPath(FileChoice choice) {
        CancellationToken token = TestContext.Current.CancellationToken;
        Key pane = new Key.Ordinal(1u);
        Key field = new Key.Named(nameof(field));
        TaskCompletionSource<HostSignal.Received> answered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        await using RasterPage page = await RasterPage.ShownAsync(new Size(320, 240));
        nint owner = await Application.Instance.InvokeAsync(() => page.Owner.NativeHandle);
        const uint Show = 0x8002;
        const uint Owner = 4;
        const uint Close = 0x0010;
        TaskCompletionSource closed = new(TaskCreationOptions.RunContinuationsAsynchronously);
        WindowEvent shown = (_, _, window, id, _, _, _) => {
            if (id is not 0 || GetWindow(window, Owner) != owner) return;
            _ = PostMessageW(window, Close, 0, 0) is 0
                ? closed.TrySetException(new Win32Exception(Marshal.GetLastPInvokeError()))
                : closed.TrySetResult();
        };
        nint hook = await Application.Instance.InvokeAsync(() => SetWinEventHook(Show, Show, 0, shown, (uint)Environment.ProcessId, 0, 0) switch {
            0 => throw new Win32Exception(Marshal.GetLastPInvokeError()),
            var handle => handle,
        });
        Win32Exception? release;
        try {
            await Application.Instance.InvokeAsync(() => {
                page.Host.Listen(signal => IO.lift(() => signal is HostSignal.Received { Event: InputEvent.Picked } received && answered.TrySetResult(received))).Run();
                page.Host.Apply([
                    new PaneChange.Opened(pane, PanePlane.Docked),
                    new PaneChange.Browsing(pane, field, new FileRules(choice), None, SKRect.Empty),
                ]).Run();
            });
            await closed.Task.WaitAsync(token);
            HostSignal.Received received = await answered.Task.WaitAsync(token);
            Assert.Equal((pane, new InputEvent.Picked(field, None)), (received.Pane, received.Event));
        } finally {
            release = await Application.Instance.InvokeAsync(() => UnhookWinEvent(hook) is 0 ? new Win32Exception(Marshal.GetLastPInvokeError()) : null);
            GC.KeepAlive(shown);
        }

        if (release is not null) throw release;
    }
}
