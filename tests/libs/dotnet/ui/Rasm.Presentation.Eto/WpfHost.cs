using System.ComponentModel;
using System.Runtime.InteropServices;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Xunit;
using Xunit.Sdk;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(Rasm.Presentation.Eto.Tests.WpfHost))]
[assembly: Parallelization(Mode = ParallelMode.None)]

namespace Rasm.Presentation.Eto.Tests;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed partial class WpfHost : IAsyncLifetime {

    // --- [DESKTOP]

    [LibraryImport("user32", StringMarshalling = StringMarshalling.Utf16, SetLastError = true)]
    private static partial nint CreateDesktopW(string name, nint device, nint mode, uint flags, uint access, nint security);

    [LibraryImport("user32", SetLastError = true)]
    private static partial int SetThreadDesktop(nint desktop);

    [LibraryImport("user32", SetLastError = true)]
    private static partial int CloseDesktop(nint desktop);

    // --- [POINTER]

    [LibraryImport("user32")]
    private static partial nint SetCapture(nint window);

    [LibraryImport("user32")]
    private static partial int ReleaseCapture();

    [LibraryImport("user32")]
    private static partial nint SendMessageW(nint window, uint message, nuint wParam, nint lParam);

    internal static void MovePointer(Form owner, PointF at) {
        const uint MouseMove = 0x0200;
        nint window = owner.NativeHandle;
        Point pixels = Point.Round(at * owner.LogicalPixelSize);
        nint previous = SetCapture(window);
        try {
            _ = SendMessageW(window, MouseMove, 0, (pixels.Y << 16) | (pixels.X & 0xffff));
        } finally {
            _ = previous is 0 ? ReleaseCapture() : SetCapture(previous);
        }
    }

    // --- [LIFETIME]

    private nint _desktop;

    private readonly TaskCompletionSource _started = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Thread _dispatcher;

    public WpfHost()
        => _dispatcher = new Thread(() => {
            try {
                Thread.CurrentThread.SetApartmentState(ApartmentState.Unknown);
                const uint GenericAll = 0x10000000;
                _desktop = CreateDesktopW(Guid.NewGuid().ToString(), 0, 0, 0, GenericAll, 0);
                Attach();
                Thread.CurrentThread.SetApartmentState(ApartmentState.STA);
                using Application application = new(Platforms.Wpf);
                application.Initialized += (_, _) => _started.SetResult();
                application.Run();
            } catch (Exception error) when (!_started.Task.IsCompleted) {
                _started.SetException(error);
            }
        }) { IsBackground = true, Name = nameof(WpfHost) };

    internal void Attach() {
        if (_desktop is 0 || SetThreadDesktop(_desktop) is 0) throw new Win32Exception(Marshal.GetLastPInvokeError());
    }

    public ValueTask InitializeAsync() {
        _dispatcher.Start();
        return new ValueTask(_started.Task);
    }

    public async ValueTask DisposeAsync() {
        await (_started.Task.IsCompletedSuccessfully ? Application.Instance.InvokeAsync(Application.Instance.Quit) : Task.CompletedTask).ConfigureAwait(false);
        _dispatcher.Join();
        if (_desktop is not 0 && CloseDesktop(_desktop) is 0) throw new Win32Exception(Marshal.GetLastPInvokeError());
    }
}
