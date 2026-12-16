using Rasm.UI.Editing;
using Rasm.UI.Hosting;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Hosting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlacedControlsTests {

    // --- [FIXTURES]

    private static (SKRect Frame, SKRect Clip) Slot(float left) => (SKRect.Create(left, 0f, 40f, 20f), SKRect.Create(left, 0f, 40f, 20f));

    // --- [RECONCILIATION]

    [Fact]
    public async Task ReconciledAddsMovesRemovesAndReleasesControls() {
        Key pane = new Key.Named("pane");
        Key first = new Key.Named("first");
        Key second = new Key.Named("second");
        Atom<Seq<Key>> additions = Atom(Seq<Key>());
        Atom<Seq<(Key Control, float Left)>> movements = Atom(Seq<(Key Control, float Left)>());
        Atom<Seq<Key>> removals = Atom(Seq<Key>());
        PlacedControls<Key> placed = new(
            Added: (control, _, _) => additions.SwapIO(prior => prior.Add(control)).Map(control),
            Moved: (control, at) => movements.SwapIO(prior => prior.Add((control, at.Frame.Left))).Map(control),
            Removed: control => removals.SwapIO(prior => prior.Add(control)).Map(unit));

        PaneChange.Placed v1 = new(pane, HashMap((first, Slot(10f))));
        PlacedControls<Key> added = await placed.Reconciled(v1, None).RunAsync(TestContext.Current.CancellationToken);
        PlacedControls<Key> repeated = await added.Reconciled(v1, None).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([first], additions.Value);
        Assert.Empty(movements.Value);
        Assert.Empty(removals.Value);

        PaneChange.Placed v2 = new(pane, HashMap((first, Slot(30f)), (second, Slot(70f))));
        PlacedControls<Key> moved = await repeated.Reconciled(v2, None).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([(first, 30f)], movements.Value);
        Assert.Equal([first, second], additions.Value);

        PlacedControls<Key> removed = await moved.Reconciled(v1, None).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([second], removals.Value);
        Assert.Single(removed.Controls);

        await removed.Released.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([second, first], removals.Value);
    }
}
