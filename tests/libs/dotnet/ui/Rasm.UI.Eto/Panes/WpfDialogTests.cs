using System.Windows.Automation;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Extensions.Time.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class WpfDialogTests {

    // --- [BROWSING]

    public static TheoryData<FileChoice> Choices => [FileChoice.Open, FileChoice.Save, FileChoice.Folder];

    [Theory(Timeout = 30000, DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(Choices))]
    public async Task ClosingTheSystemFileDialogAnswersThePaneWithNoPath(FileChoice choice) {
        CancellationToken token = TestContext.Current.CancellationToken;
        Key pane = new Key.Ordinal(1u);
        Key field = new Key.Named(nameof(field));
        TaskCompletionSource<HostSignal.Received> answered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<AutomationElement> opened = new(TaskCreationOptions.RunContinuationsAsynchronously);
        AutomationEventHandler appeared = (sender, _) => opened.TrySetResult(Assert.IsType<AutomationElement>(sender));
        (RasterPaneHost host, Form owner) = await Application.Instance.InvokeAsync(() => {
            RasterPaneHost created = new(new FakeTimeProvider());
            Form shown = new() { Content = created.Docked, ClientSize = new Size(320, 240), ShowActivated = false, ShowInTaskbar = false };
            shown.Show();
            created.Listen(signal => IO.lift(() => signal is HostSignal.Received { Event: InputEvent.Picked } received && answered.TrySetResult(received))).Run();
            created.Apply([new PaneChange.Opened(pane, PanePlane.Docked), new PaneChange.Moved(pane, None, SKRect.Create(320f, 240f), SKRect.Create(320f, 240f), 1f)]).Run();
            return (created, shown);
        });
        Automation.AddAutomationEventHandler(WindowPattern.WindowOpenedEvent, AutomationElement.RootElement, TreeScope.Subtree, appeared);
        try {
            await Application.Instance.InvokeAsync(() => host.Apply([new PaneChange.Browsing(pane, field, new FileRules(choice), None, SKRect.Empty)]).Run());
            AutomationElement dialog = await opened.Task.WaitAsync(token);

            ((WindowPattern)dialog.GetCurrentPattern(WindowPattern.Pattern)).Close();

            HostSignal.Received received = await answered.Task.WaitAsync(token);
            Assert.Equal((pane, new InputEvent.Picked(field, None)), (received.Pane, received.Event));
        } finally {
            Automation.RemoveAutomationEventHandler(WindowPattern.WindowOpenedEvent, AutomationElement.RootElement, appeared);
            await Application.Instance.InvokeAsync(() => {
                owner.Content = null;
                owner.Close();
                owner.Dispose();
                host.Dispose();
            });
        }
    }
}
