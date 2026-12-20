using System.Windows.Automation;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Mounting;
using Xunit;

namespace Rasm.Presentation.Eto.Tests.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class WpfAccessibilityTests(WpfHost host) {

    // --- [INSPECTOR]

    private sealed record Inspector(bool Expanded);

    // --- [AUTOMATION]

    [Fact(Timeout = 15000)]
    public async Task UIAutomationFindsTheSwitchByItsCaptionAndTogglingItWritesTheState() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StateSource<Inspector> source = StateSource.Held(new Inspector(Expanded: true));
        Tool<Inspector> tool = new("Edit", new Group<Inspector>(new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))));
        await using RasterPage page = await RasterPage.ShownAsync(new Size(640, 480));
        await Application.Instance.InvokeAsync(() => page.Opened(new Interface<Inspector>(tool), source, StateSource.Held(new SessionLayout(tool.Key))));
        nint owner = await Application.Instance.InvokeAsync(() => page.Owner.NativeHandle);
        await Task.Factory.StartNew(() => {
            host.Attach();
            AutomationElement window = AutomationElement.FromHandle(owner);
            AutomationElement found = Assert.IsType<AutomationElement>(window.FindFirst(TreeScope.Descendants, new AndCondition(
                new PropertyCondition(AutomationElement.NameProperty, nameof(Inspector.Expanded)),
                new PropertyCondition(AutomationElement.IsTogglePatternAvailableProperty, value: true))));
            AutomationElement caption = Assert.IsType<AutomationElement>(found.Current.LabeledBy);
            TogglePattern toggle = (TogglePattern)found.GetCurrentPattern(TogglePattern.Pattern);
            ToggleState before = toggle.Current.ToggleState;

            toggle.Toggle();

            Assert.Equal((ControlType.Text, nameof(Inspector.Expanded)), (caption.Current.ControlType, caption.Current.Name));
            Assert.Equal(ToggleState.On, before);
            Assert.True(window.Current.BoundingRectangle.Contains(found.Current.BoundingRectangle));
        }, token, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        Assert.False(Assert.Single(await source.Read.RunAsync(token)).Expanded);
    }
}
