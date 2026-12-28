using System.ComponentModel;
using System.Runtime.InteropServices;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Panels;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Panels;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed partial class WpfDialogTests {
    private delegate void WindowEvent(nint hook, uint kind, nint window, int id, int child, uint thread, uint time);

    [LibraryImport("user32", SetLastError = true)]
    private static partial nint SetWinEventHook(uint first, uint last, nint module, WindowEvent callback, uint process, uint thread, uint flags);

    [LibraryImport("user32", SetLastError = true)]
    private static partial int UnhookWinEvent(nint hook);

    [LibraryImport("user32")]
    private static partial nint GetWindow(nint window, uint relation);

    [LibraryImport("user32", SetLastError = true)]
    private static partial int PostMessageW(nint window, uint message, nuint wParam, nint lParam);

    public static TheoryData<FileChoice> Choices => [FileChoice.Open, FileChoice.Save, FileChoice.Folder];

    [Theory(Timeout = 30000, DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(Choices))]
    public async Task ClosingTheSystemFileDialogGivesNoPath(FileChoice choice) {
        CancellationToken token = TestContext.Current.CancellationToken;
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
            Option<string> chosen = await Application.Instance.InvokeAsync(() => page.Host.Docked.Browse(new FileRules(choice), None)).WaitAsync(token);
            await closed.Task.WaitAsync(token);
            Assert.Equal(None, chosen);
        } finally {
            release = await Application.Instance.InvokeAsync(() => UnhookWinEvent(hook) is 0 ? new Win32Exception(Marshal.GetLastPInvokeError()) : null);
            GC.KeepAlive(shown);
        }

        if (release is not null) throw release;
    }
}
