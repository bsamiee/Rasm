using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.Tests.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlacedControlsTests(RasterFixture raster) {
    private PresentedPane Pane(params Seq<(Key Key, (SKRect Frame, SKRect Clip) At)> placed) {
        SKRect area = SKRect.Create(200f, 100f);
        PresentedPane pane = Assert.Single(raster.Stage(area).Show([RasterFixture.Panel(View.Empty)], NodaTime.Duration.Zero).ThrowIfFail().Next.Panes);
        return pane with { Controls = toHashMap(placed) };
    }

    [Fact]
    public async Task AClipChangeKeepsTheSurvivingControlAndReleasesItsNeighbourFirst() {
        Key kept = new Key.Ordinal(1);
        Key gone = new Key.Ordinal(2);
        SKRect frame = SKRect.Create(10f, 0f, 40f, 20f);
        SKRect clip = SKRect.Create(19f, 0f, 31f, 20f);
        Atom<Seq<(object Control, SKRect Frame, SKRect Clip)>> moves = Atom(Seq<(object Control, SKRect Frame, SKRect Clip)>());
        Atom<Seq<object>> removed = Atom(Seq<object>());
        PlacedControls<object> controls = new(
            added: static (_, _, _) => IO.lift(static () => new object()),
            moved: (control, at) => moves.SwapIO(prior => prior.Add((control, at.Frame, at.Clip))).Map(static _ => unit),
            removed: control => removed.SwapIO(prior => prior.Add(control)).Map(static _ => unit));
        PresentedPane both = Pane((kept, (frame, frame)), (gone, (frame, frame)));
        CancellationToken token = TestContext.Current.CancellationToken;
        await controls.Show(both).RunAsync(token);
        (object original, object neighbour) = (controls.Controls[kept], controls.Controls[gone]);

        await controls.Show(both).RunAsync(token);
        await controls.Show(Pane((kept, (frame, clip)))).RunAsync(token);

        Assert.Equal((original, frame, clip), Assert.Single(moves.Value));
        Assert.Same(original, controls.Controls[kept]);
        Assert.Same(neighbour, Assert.Single(removed.Value));
        await controls.Released.RunAsync(token);
        Assert.Equal<object>([neighbour, original], removed.Value);
    }

    [Fact]
    public async Task ARefusedSecondControlLeavesTheFirstToBeReleased() {
        Atom<Seq<Key>> requests = Atom(Seq<Key>());
        Atom<Seq<Key>> removed = Atom(Seq<Key>());
        PlacedControls<Key> controls = new(
            added: (key, _, _) => requests.SwapIO(keys => keys.Add(key)).Bind(keys =>
                keys.Count is 1 ? IO.pure(key) : IO.fail<Key>(Fault.Of(SkiaReason.Refused, key))),
            moved: static (_, _) => unitIO,
            removed: key => removed.SwapIO(keys => keys.Add(key)).Map(static _ => unit));
        SKRect frame = SKRect.Create(40f, 20f);

        Fault<SkiaReason> failure = await Expect.FailReasonAsync(controls.Show(Pane((new Key.Ordinal(1), (frame, frame)), (new Key.Ordinal(2), (frame, frame)))), SkiaReason.Refused);
        await controls.Released.RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(requests.Value[1], failure.Subject);
        Assert.Equal(requests.Value[0], Assert.Single(removed.Value));
    }
}
