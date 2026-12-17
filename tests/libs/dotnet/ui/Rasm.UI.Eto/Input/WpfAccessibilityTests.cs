using System.Windows.Automation;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Extensions.Time.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Interfaces;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Xunit;

namespace Rasm.UI.Eto.Tests.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class WpfAccessibilityTests {

    // --- [INSPECTOR]

    private sealed record Inspector(bool Expanded);

    // --- [AUTOMATION]

    [Fact(Timeout = 15000)]
    public async Task UIAutomationFindsTheSwitchInsideItsWindowAndTogglingItWritesTheState() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StateSource<Inspector> source = StateSource.Held(new Inspector(Expanded: true));
        Tool<Inspector> tool = new("Edit", new Group<Inspector>(new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))));
        (RasterPaneHost Host, Form Owner, Store<Inspector> Store, InterfaceSession<Inspector> Session) page = await Application.Instance.InvokeAsync(() => {
            FakeTimeProvider clock = new();
            RasterPaneHost host = new(clock);
            Form owner = new() { Content = host.Docked, ClientSize = new Size(640, 480), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            Store<Inspector> store = Store.Open(source, host.Appearance.Run().Format).Run();
            Interface<Inspector> declared = new(tool) { Theme = static theme => theme with { Motion = MotionLevel.None } };
            return (host, owner, store, declared.Open(host, store, StateSource.Held(new SessionLayout(tool.Key)), clock).Run());
        });
        try {
            AutomationElement window = AutomationElement.FromHandle(await Application.Instance.InvokeAsync(() => page.Owner.NativeHandle));
            AutomationElement found = Assert.IsType<AutomationElement>(window.FindFirst(TreeScope.Descendants, new AndCondition(
                new PropertyCondition(AutomationElement.NameProperty, nameof(Inspector.Expanded)),
                new PropertyCondition(AutomationElement.IsTogglePatternAvailableProperty, value: true))));
            TogglePattern toggle = (TogglePattern)found.GetCurrentPattern(TogglePattern.Pattern);
            ToggleState before = toggle.Current.ToggleState;

            toggle.Toggle();

            Assert.Equal((ToggleState.On, false), (before, Assert.Single(await source.Read.RunAsync(token)).Expanded));
            Assert.True(window.Current.BoundingRectangle.Contains(found.Current.BoundingRectangle));
        } finally {
            await Application.Instance.InvokeAsync(() => {
                page.Session.Dispose();
                page.Store.Dispose();
                page.Owner.Content = null;
                page.Owner.Close();
                page.Owner.Dispose();
                page.Host.Dispose();
            });
        }
    }
}
