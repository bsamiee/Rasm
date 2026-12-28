using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.Tests.Controls.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MenuTests(RasterFixture ui) {
    internal sealed record Switched(bool On);

    [Fact]
    public void ACheckedMenuFlagSpeaksAsACheckedBoxWithoutAnExpansionState() {
        Property<Switched, bool> on = Property.Of(static (Switched model) => model.On);
        Group<Switched> section = new(new Field<Switched, bool>(on)) { Name = "Display" };
        Menu<Switched> menu = new([section], new Snapshot<Switched>([new Switched(On: true)], static (_, _) => unitIO));

        Seq<AccessibilityNode> nodes = ui.Open(menu, new SKSize(240f, 160f)).Accessibility[RasterFixture.Pane].Flattened;
        AccessibilityNode heading = Assert.Single(nodes, static node => node.Role == AccessibilityRole.Heading);
        AccessibilityNode box = Assert.Single(nodes, static node => node.Role == AccessibilityRole.CheckBox);
        Assert.True(box.Phase.Has(StyleState.Chosen));
        Assert.True(box.Properties.Expanded.IsNone);
        Assert.True(box.Frame.Top >= heading.Frame.Bottom);
        Assert.True(box.Frame.Height >= ui.Solved.Control);
    }
}
