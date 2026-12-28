using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Collections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SheetsTests(RasterFixture ui) {
    internal sealed record Tagged(string Name, string Code);

    [Fact]
    public void OpenSheetBodiesFollowTheirOwnersEvenWhenTheyWereChosenInReverse() {
        Seq<Tagged> rows = [new("First", "north"), new("Middle", "east"), new("Last", "south")];
        Selection.Many selection = new([new Key.Named(rows[2].Code), new Key.Named(rows[0].Code)]);
        Group<Tagged> detail = new(new Display<Tagged, View>(static (item, _) => Some<View>(new View.Text(item.Code))));
        CollectionView<Tagged> sheets = new(new Bound<Seq<Tagged>>(new Key.Named("sheets"), "Sheets", Some(rows), static _ => unitIO),
            item => new Item<Tagged>(item.Name) { Body = [detail] }, static item => new Key.Named(item.Code)) {
            Arrangement = new Arrangement.Sheets(SKMatrix.Identity, new StyleLength(120f), Factor.Unit, Limits.Open),
            Chosen = Some(new Bound<Selection>(new Key.Named(nameof(selection)), "Open", Some<Selection>(selection), static _ => unitIO) { Settable = true }),
        };
        Mount shown = ui.Open(sheets, new SKSize(440f, 860f));
        Seq<AccessibilityNode> nodes = shown.Accessibility[Pane].Flattened;
        Seq<SKRect> sheet = rows.Map(row => Framed(shown, new Key.Named(row.Code))).Strict();
        SKRect north = Assert.Single(nodes, node => node.Properties.Label == Some(rows[0].Code)).Frame;
        SKRect south = Assert.Single(nodes, node => node.Properties.Label == Some(rows[2].Code)).Frame;

        Assert.True(sheet[0].Top < north.Top && north.Bottom <= sheet[1].Top);
        Assert.True(sheet[2].Top < south.Top);
        Assert.DoesNotContain(nodes, node => node.Properties.Label == Some(rows[1].Code));
    }
}
