#if !WINDOWS
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.PostEffects;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class StackRunTests(Fixtures fixtures) {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(320, 200).ThrowIfFail();

    [Theory]
    [InlineData(typeof(FilmGrain), true)]
    [InlineData(typeof(Bloom), false)]
    public async Task APartReadInStripsMatchesTheSamePartOfTheWholeGrade(Type effect, bool bounded) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        EffectChain chain = Chain(effect);
        Rectangle window = new(133, 71, 60, 44);
        PixelFrame light = new(default, s_extent, s_extent, FramePlanes.Light(Gamut.StandardRgb), PixelSamples.Fill(s_extent.Width, s_extent.Height,
            static at => new Vector4(at.X / 320f, at.Y / 200f, at is { X: > 150 and < 156, Y: > 90 and < 96 } ? 40f : 0.2f, 1f)));

        await RhinoHost.RunAsync(RhinoHost.Native(
            from camera in new CameraSource.Port(new ViewportTarget.Active()).Read(doc)
            from source in IO.lift(FrameSource.Of(light))
            let run = new StackRun(Some(doc), chain) { Camera = Some(camera) }
            from whole in run.Rendered(source)
            from drawn in run.Streams(new RenderedView(source, doc, camera) { Window = Some(window) }, static graph =>
                Fin.Succ((Seq((graph.Root, graph.Context.Encoding)), graph.Reach.IsSome)))
            from strips in Enumerable.Sequence(0, window.Height - 1, 11).MapM(top => drawn.Pictures[0].Read(new Rectangle(0, top, window.Width, 11)).Map(part => (Top: top, Part: part)))
            from compared in IO.lift(() => {
                Assert.Equal(bounded, drawn.Value);
                Assert.All(strips, strip => Assert.All(Enumerable.Range(0, 11), row => Expect.Close(
                    MemoryMarshal.Cast<Vector4, float>(whole.View.Span.GetRowSpan(window.Y + strip.Top + row).Slice(window.X, window.Width)),
                    MemoryMarshal.Cast<Vector4, float>(strip.Part.View.Span.GetRowSpan(strip.Top + row - strip.Part.Origin.Y)), 1e-3f)));
            })
            select unit));
    }

    [Fact]
    public async Task AFrameTooLargeToDrawAtOnceIsRefusedOnlyForAnEffectThatNeedsAllOfItAndNamesIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        PixelExtent large = PixelExtent.Validated(16_384, 16_384).ThrowIfFail();
        await RhinoHost.RunAsync(RhinoHost.Native(
            from reaching in new StackRun(Some(doc), Chain(typeof(FilmGrain))).Drawable(large)
            from small in new StackRun(Some(doc), Chain(typeof(Bloom))).Drawable(s_extent)
            select unit));

        Fault<RhinoReason> refused = await Expect.FailReasonAsync(RhinoHost.Native(new StackRun(Some(doc), Chain(typeof(Bloom))).Drawable(large)), RhinoReason.Unsupported);
        Assert.Equal(Chain(typeof(Bloom)).Effects.Map(static effect => effect.Kind.Key), Assert.IsType<Seq<string>>(refused.Subject));
    }

    private static EffectChain Chain(Type effect)
        => EffectChain.Validated(EffectCatalog.Standard.Kinds.Filter(kind => kind.StateType == effect).Map(static kind => kind.First).Strict()).ThrowIfFail();
}
#endif
