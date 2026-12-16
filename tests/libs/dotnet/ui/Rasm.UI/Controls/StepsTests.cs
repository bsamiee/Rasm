using System.Globalization;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using Xunit;

namespace Rasm.UI.Tests.Controls;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StepsTests {

    // --- [FIXTURES]

    private static readonly Key s_current = new Key.Named("current");

    private static Seq<View> Flattened(View root, Context context)
        => root.Cons((root switch {
            View.Flex flex => flex.Views,
            View.Grid grid => grid.Rows.Flatten(),
            View.List list => list.Keys.Map(list.Element),
            View.Scroll scroll => [scroll.Content],
            View.Layers layers => layers.Views,
            View.Fitted fitted => fitted.First.Cons(fitted.Others),
            View.Overflowing overflowing => overflowing.Views,
            View.Opening opening => [opening.Owner],
            View.Plotted plotted => plotted.Views.Map(static pinned => pinned.View),
            View.Component component => [component.Drawn(context)],
            View.Mark or View.Text or View.Glyph or View.Image or View.Native => [],
        }).Bind(child => Flattened(child, context)));

    private static Bound<Key> Current(Key at) => new(s_current, "Current", Some(at), static _ => unitIO);

    private static Seq<string> Texts(Seq<View> views) => views.Choose(static view => view.Case<View.Text>()).Map(static text => text.Content);

    // --- [PAGES]

    [Fact]
    public void StepsRefusesUnknownCurrentGatesInvalidStepAndShowsCompletedSummary() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Key s1 = new Key.Named("s1");
        Key s2 = new Key.Named("s2");

        Steps missing = new([new Step(s1, "One", new View.Layers())], Current(new Key.Named("unknown")), unitIO);
        View.Text refused = Assert.Single(Flattened(missing.Drawn(context), context).Choose(static view => view.Case<View.Text>()));
        Assert.Contains(UIReason.Missing.Message, refused.Content, StringComparison.Ordinal);
        Assert.Contains(StyleState.Refused, refused.Style.States);

        Steps firstPage = new([new Step(s1, "Step One", new View.Text("Body 1")), new Step(s2, "Step Two", new View.Text("Body 2"))], Current(s1), unitIO);
        Assert.Contains("Body 1", Texts(Flattened(firstPage.Drawn(context), context)), StringComparer.Ordinal);

        Steps gated = new(
            [
                new Step(s1, "Step One", new View.Text("Body 1")) { Summary = Some("Done 1") },
                new Step(s2, "Step Two", new View.Text("Body 2")) { Valid = Fault.Of(UIReason.Missing, "required") },
            ],
            Current(s2),
            unitIO);
        Seq<View> view = Flattened(gated.Drawn(context), context);
        Assert.Contains("Done 1", Texts(view), StringComparer.Ordinal);
        View finishButton = view.Find(static node => node.Style.Role == Some(StyleRole.Button) && node.Style.States.Contains(StyleState.Primary))
            .IfNone(static () => throw new InvalidOperationException("Finish button missing"));
        Assert.Contains(StyleState.Disabled, finishButton.Style.States);
    }
}
