using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using SkiaSharp;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlacedControlsTests(RasterFixture raster) {
    private static readonly Key s_kept = new Key.Ordinal(1);
    private static readonly Key s_gone = new Key.Ordinal(2);

    [Fact]
    public async Task AClipChangeKeepsTheSurvivingControlAndReleasesItsNeighbourFirst() {
        SKRect frame = SKRect.Create(10f, 0f, 40f, 20f);
        SKRect clip = SKRect.Create(19f, 0f, 31f, 20f);
        Atom<Seq<(object Control, SKRect Frame, SKRect Clip)>> moves = Atom(Seq<(object Control, SKRect Frame, SKRect Clip)>());
        Atom<Seq<object>> removed = Atom(Seq<object>());
        PlacedControls<object> controls = new(
            added: static (_, _, _) => IO.lift(static () => new object()),
            moved: (control, at) => moves.SwapIO(prior => prior.Add((control, at.Frame, at.Clip))).Map(static _ => unit),
            removed: Observe(removed));
        PresentedPane both = Pane(frame);
        CancellationToken token = TestContext.Current.CancellationToken;
        await controls.Show(both).RunAsync(token);
        (object original, object neighbour) = (controls.Controls[s_kept], controls.Controls[s_gone]);

        await controls.Show(both).RunAsync(token);
        await controls.Show(both with { Controls = HashMap((s_kept, (frame, clip))) }).RunAsync(token);

        Assert.Equal((original, frame, clip), Assert.Single(moves.Value));
        Assert.Same(original, controls.Controls[s_kept]);
        Assert.Same(neighbour, Assert.Single(removed.Value));
        await controls.Released.RunAsync(token);
        Assert.Equal<object>([neighbour, original], removed.Value);
    }

    [Fact]
    public async Task CancellingAMoveCannotOrphanTheControlLeavingThePane() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        SKRect frame = SKRect.Create(40f, 20f);
        Atom<Seq<Key>> removed = Atom(Seq<Key>());
        PlacedControls<Key> controls = new(
            added: static (key, _, _) => IO.pure(key),
            moved: (_, _) => IO.liftVAsync(async env => {
                await stop.CancelAsync().ConfigureAwait(false);
                env.Token.ThrowIfCancellationRequested();
                return unit;
            }),
            removed: Observe(removed));
        PresentedPane both = Pane(frame);
        await controls.Show(both).RunAsync(token);

        PresentedPane clipped = both with { Controls = HashMap((s_kept, (frame, SKRect.Create(20f, 20f)))) };
        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => controls.Show(clipped).RunAsync(stop.Token).AsTask());
        await controls.Released.RunAsync(token);
        await controls.Released.RunAsync(token);

        Assert.Equivalent(both.Controls.Keys.ToArray(), removed.Value.ToArray(), strict: true);
        Assert.Empty(controls.Controls);
    }

    [Fact]
    public async Task ARefusedSecondControlLeavesTheFirstToBeReleased() {
        Atom<Seq<Key>> requests = Atom(Seq<Key>());
        Atom<Seq<Key>> removed = Atom(Seq<Key>());
        PlacedControls<Key> controls = new(
            added: (key, _, _) => requests.SwapIO(keys => keys.Add(key)).Bind(keys =>
                keys.Count is 1 ? IO.pure(key) : IO.fail<Key>(Fault.Of(SkiaReason.Refused, key))),
            moved: static (_, _) => unitIO,
            removed: Observe(removed));

        Fault<SkiaReason> failure = await Expect.FailReasonAsync(controls.Show(Pane(SKRect.Create(40f, 20f))), SkiaReason.Refused);
        await controls.Released.RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(requests.Value[1], failure.Subject);
        Assert.Equal(requests.Value[0], Assert.Single(removed.Value));
    }

    private PresentedPane Pane(SKRect frame) {
        SKRect area = SKRect.Create(200f, 100f);
        PresentedPane pane = Assert.Single(raster.Stage(area).Show([RasterFixture.Panel(View.Empty)], NodaTime.Duration.Zero).ThrowIfFail().Next.Panes);
        return pane with { Controls = HashMap((s_kept, (frame, frame)), (s_gone, (frame, frame))) };
    }
}
