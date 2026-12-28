using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Testing;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.Tests.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlacedControlsTests {

    [Fact]
    public async Task AClipChangeKeepsTheSurvivingControlAndReleasesItsNeighbourFirst() {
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
        HashMap<Key, (SKRect Frame, SKRect Clip)> initial = HashMap((kept, (frame, frame)), (gone, (frame, frame)));
        HashMap<Key, (SKRect Frame, SKRect Clip)> clipped = HashMap((kept, (frame, clip)));
        CancellationToken token = TestContext.Current.CancellationToken;
        (PlacedControls<object> both, _) = await controls.Settled(initial, (SKPoint.Empty, None), AccessibilityTree.Empty).RunAsync(token);
        (PlacedControls<object> survivor, _) = await both.Settled(initial, (SKPoint.Empty, None), AccessibilityTree.Empty)
            .Bind(repeated => repeated.Next.Settled(clipped, (SKPoint.Empty, None), AccessibilityTree.Empty)).RunAsync(token);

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
                keys.Count is 1 ? IO.pure(key) : IO.fail<Key>(Fault.Of(SkiaReason.Refused, key))),
            Moved: static (key, _) => IO.pure(key),
            Removed: key => removed.SwapIO(keys => keys.Add(key)).Map(static _ => unit));
        SKRect frame = SKRect.Create(40f, 20f);
        HashMap<Key, (SKRect Frame, SKRect Clip)> pair = [(new Key.Ordinal(1), (frame, frame)), (new Key.Ordinal(2), (frame, frame))];

        Fault<SkiaReason> failure = await Expect.FailReasonAsync(controls.Settled(pair, (SKPoint.Empty, None), AccessibilityTree.Empty), SkiaReason.Refused);

        Assert.Equal(requests.Value[1], failure.Subject);
        Assert.Equal(requests.Value[0], Assert.Single(removed.Value));
    }
}
