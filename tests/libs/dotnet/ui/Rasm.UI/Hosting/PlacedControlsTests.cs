using Rasm.UI.Editing;
using Rasm.UI.Hosting;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Hosting;

public sealed class PlacedControlsTests {
    [Fact]
    public async Task AClipChangeMovesTheSameControlAndAnIdenticalPlacementDoesNothing() {
        Key pane = new Key.Ordinal(0);
        Key key = new Key.Ordinal(1);
        SKRect frame = SKRect.Create(10f, 0f, 40f, 20f);
        SKRect clip = SKRect.Create(19f, 0f, 31f, 20f);
        Atom<Seq<object>> created = Atom(Seq<object>());
        Atom<Seq<(object Control, SKRect Frame, SKRect Clip)>> moved = Atom(Seq<(object Control, SKRect Frame, SKRect Clip)>());
        Atom<Seq<object>> removed = Atom(Seq<object>());
        PlacedControls<object> controls = new(
            Added: (_, _, _) => IO.lift(static () => new object()).Bind(control => created.SwapIO(prior => prior.Add(control)).Map(_ => control)),
            Moved: (control, at) => moved.SwapIO(prior => prior.Add((control, at.Frame, at.Clip))).Map(_ => control),
            Removed: control => removed.SwapIO(prior => prior.Add(control)).Map(static _ => unit));
        PaneChange.Placed initial = new(pane, HashMap((key, (frame, frame))));
        PaneChange.Placed clipped = new(pane, HashMap((key, (frame, clip))));
        IO<Unit> reconcile =
            from placed in controls.Reconciled(initial, None)
            from repeated in placed.Reconciled(initial, None)
            from updated in repeated.Reconciled(clipped, None)
            from _ in updated.Released
            select unit;

        await reconcile.RunAsync(TestContext.Current.CancellationToken);

        object original = Assert.Single(created.Value);
        Assert.Equal((original, frame, clip), Assert.Single(moved.Value));
        Assert.Same(original, Assert.Single(removed.Value));
    }

    [Fact]
    public async Task RemovingOnePlacementDisposesOnlyTheMissingControl() {
        Key pane = new Key.Ordinal(0);
        Key first = new Key.Ordinal(1);
        Key second = new Key.Ordinal(2);
        SKRect frame = SKRect.Create(40f, 20f);
        Atom<Seq<Key>> removed = Atom(Seq<Key>());
        PlacedControls<Key> controls = new(
            Added: static (key, _, _) => IO.pure(key),
            Moved: static (key, _) => IO.pure(key),
            Removed: key => removed.SwapIO(prior => prior.Add(key)).Map(static _ => unit));

        PlacedControls<Key> remaining = await (
            from both in controls.Reconciled(new PaneChange.Placed(pane, HashMap((first, (frame, frame)), (second, (frame, frame)))), None)
            from one in both.Reconciled(new PaneChange.Placed(pane, HashMap((second, (frame, frame)))), None)
            select one).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(first, Assert.Single(removed.Value));
        Assert.Equal(second, Assert.Single(remaining.Controls.Keys));
    }
}
