using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Input;
using Rasm.UI.Parts;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Parts;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TrackingTests {

    [Fact]
    public async Task TrackingEmitsBeginPreviewCommitAndCancelsOnReturnAndAbort() {
        Atom<Seq<(EditPhase Phase, Option<int> Value)>> log = Atom(Seq<(EditPhase Phase, Option<int> Value)>());
        Tracking<int> tracking = new(
            10,
            [Receiver<int>.Of(static x => x, edit => IO.lift(() => {
                log.Swap(prior => prior.Add((edit.Phase, edit.Value)));
                return unit;
            }), 10)],
            CursorShape.Grab) {
            Step = static (start, gesture) => gesture is Gesture.Press press ? Some(start + (int)(press.At.X - press.From.X)) : None,
        };

        Reply began = tracking.Began(new Gesture.Press(SKPoint.Empty, None, PointerButton.Primary, 1)).IfNone(static () => throw new InvalidOperationException());
        Assert.Empty(began.Effects);

        Track track1 = began.Track.IfNone(static () => throw new InvalidOperationException());
        Reply moved1 = track1.Moved(new Gesture.Press(SKPoint.Empty, Some(new SKPoint(5f, 0f)), PointerButton.Primary, 1));
        Track track2 = moved1.Track.IfNone(static () => throw new InvalidOperationException());
        Assert.Equal(CursorShape.Grabbing, track2.Cursor);

        Reply moved2 = track2.Moved(new Gesture.Press(SKPoint.Empty, Some(new SKPoint(8f, 0f)), PointerButton.Primary, 1));
        Track track3 = moved2.Track.IfNone(static () => throw new InvalidOperationException());

        Seq<IO<Unit>> committed = track3.Released(new Gesture.Press(SKPoint.Empty, Some(new SKPoint(8f, 0f)), PointerButton.Primary, 1) { Ended = true });
        await RunEffectsAsync(moved1.Effects + moved2.Effects + committed);

        Assert.Equal([(EditPhase.Begin, Some(15)), (EditPhase.Preview, Some(18)), (EditPhase.Commit, Some(18))], log.Value);

        log.Swap(static _ => []);
        await RunEffectsAsync(track3.Released(new Gesture.Press(SKPoint.Empty, Some(SKPoint.Empty), PointerButton.Primary, 1) { Ended = true }));
        Assert.Equal([(EditPhase.Cancel, Some(10))], log.Value);

        log.Swap(static _ => []);
        await RunEffectsAsync(track3.Cancelled());
        Assert.Equal([(EditPhase.Cancel, Some(10))], log.Value);
    }

    private static async Task RunEffectsAsync(Seq<IO<Unit>> effects) => _ = await effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);
}
