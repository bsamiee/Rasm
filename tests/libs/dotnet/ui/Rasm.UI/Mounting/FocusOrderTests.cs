using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Mounting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FocusOrderTests {

    [Fact]
    public void TraversedCyclesEntersCompositeAtChosenAndTowardNavigatesSpatially() {
        static AccessibilityNode Leaf(string name, bool chosen = false)
            => new(new Key.Named(name), AccessRole.Button, Accessible.Derived, [Act.Press], Phase.Of(chosen ? [StyleState.Chosen] : []), SKRect.Create(0f, 0f, 20f, 20f), []) {
                Path = [new Key.Named(name)],
            };

        FocusOrder order = new([
            [Leaf("first")],
            [Leaf("group-a"), Leaf("group-b", chosen: true)],
            [Leaf("last")],
        ]);

        Assert.True(new FocusOrder([]).Traversed(None, 1, cycles: true).IsNone);
        Assert.Equal(Some(Seq<Key>(new Key.Named("first"))), order.Traversed(None, 1, cycles: false));
        Assert.Equal(Some(Seq<Key>(new Key.Named("group-b"))), order.Traversed(Some(Seq<Key>(new Key.Named("first"))), 1, cycles: false));
        Assert.True(order.Traversed(Some(Seq<Key>(new Key.Named("last"))), 1, cycles: false).IsNone);
        Assert.Equal(Some(Seq<Key>(new Key.Named("first"))), order.Traversed(Some(Seq<Key>(new Key.Named("last"))), 1, cycles: true));

        SKRect origin = SKRect.Create(0f, 0f, 40f, 40f);
        Seq<(string Item, SKRect Frame)> candidates = [
            ("right-aligned", SKRect.Create(60f, 0f, 40f, 40f)),
            ("right-offset", SKRect.Create(50f, 80f, 40f, 40f)),
            ("below", SKRect.Create(0f, 60f, 40f, 40f)),
        ];
        Assert.Equal(Some("right-aligned"), FocusOrder.Toward(origin, candidates, new Bearing(PhysicalAxis.Horizontal, 1, Granularity.Step)));
        Assert.Equal(Some("below"), FocusOrder.Toward(origin, candidates, new Bearing(PhysicalAxis.Vertical, 1, Granularity.Step)));
        Assert.True(FocusOrder.Toward(origin, candidates, new Bearing(PhysicalAxis.Horizontal, -1, Granularity.Step)).IsNone);

        SKRect zeroOrigin = SKRect.Create(10f, 10f, 0f, 0f);
        Assert.Equal(Some("right-aligned"), FocusOrder.Toward(zeroOrigin, candidates, new Bearing(PhysicalAxis.Horizontal, 1, Granularity.Step)));
    }
}
