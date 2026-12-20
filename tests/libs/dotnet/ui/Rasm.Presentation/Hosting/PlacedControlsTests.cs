using Rasm.Testing;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Hosting;
using SkiaSharp;
using Xunit;

namespace Rasm.Presentation.Tests.Hosting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlacedControlsTests {

    [Fact]
    public async Task AClipChangeKeepsTheSurvivingControlAndReleasesItsNeighbourFirst() {
        Key pane = new Key.Ordinal(0);
        Key kept = new Key.Ordinal(1);
        Key gone = new Key.Ordinal(2);
        SKRect frame = SKRect.Create(10f, 0f, 40f, 20f);
        SKRect clip = SKRect.Create(19f, 0f, 31f, 20f);
        Atom<Seq<(object Control, SKRect Frame, SKRect Clip)>> moves = Atom(Seq<(object Control, SKRect Frame, SKRect Clip)>());
        Atom<Seq<object>> removed = Atom(Seq<object>());
        PlacedControls<object> controls = new(
            Added: static (_, _, _) => IO.lift(static () => new object()),
            Moved: (control, at) => moves.SwapIO(prior => prior.Add((control, at.Frame, at.Clip))).Map(_ => control),
            Removed: control => removed.SwapIO(prior => prior.Add(control)).Map(static _ => unit));
        PaneChange.Placed initial = new(pane, HashMap((kept, (frame, frame)), (gone, (frame, frame))));
        PaneChange.Placed clipped = new(pane, HashMap((kept, (frame, clip))));
        CancellationToken token = TestContext.Current.CancellationToken;
        PlacedControls<object> both = await controls.Reconciled(initial, None).RunAsync(token);
        PlacedControls<object> survivor = await both.Reconciled(initial, None).Bind(repeated => repeated.Reconciled(clipped, None)).RunAsync(token);

        object original = both.Controls[kept].Control;
        Assert.Equal((original, frame, clip), Assert.Single(moves.Value));
        Assert.Same(original, survivor.Controls[kept].Control);
        Assert.Same(both.Controls[gone].Control, Assert.Single(removed.Value));
        await survivor.Released.RunAsync(token);
        Assert.Equal<object>([both.Controls[gone].Control, original], removed.Value);
    }

    [Fact]
    public async Task ARefusedSecondControlReleasesTheFirstBeforeReturningTheFailure() {
        Atom<Seq<Key>> requests = Atom(Seq<Key>());
        Atom<Seq<Key>> removed = Atom(Seq<Key>());
        PlacedControls<Key> controls = new(
            Added: (key, _, _) => requests.SwapIO(keys => keys.Add(key)).Bind(keys =>
                keys.Count is 1 ? IO.pure(key) : IO.fail<Key>(Fault.Of(PresentationReason.Refused, key))),
            Moved: static (key, _) => IO.pure(key),
            Removed: key => removed.SwapIO(keys => keys.Add(key)).Map(static _ => unit));
        SKRect frame = SKRect.Create(40f, 20f);
        PaneChange.Placed pair = new(new Key.Ordinal(0), [(new Key.Ordinal(1), (frame, frame)), (new Key.Ordinal(2), (frame, frame))]);

        Fault<PresentationReason> failure = await Expect.FailReasonAsync(controls.Reconciled(pair, None), PresentationReason.Refused);

        Assert.Equal(requests.Value[1], failure.Subject);
        Assert.Equal(requests.Value[0], Assert.Single(removed.Value));
    }
}
