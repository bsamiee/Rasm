#if !WINDOWS
using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal;
using Rasm.Metal.Reconstruction;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.PostEffects;

// --- [FIXTURES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
file sealed class CopyingDenoiser(Atom<Seq<(float Scale, Size Size)>> asked) : IDenoiser {
    public IO<Unit> Denoise(IMTLTexture picture, DenoiseFilter<IMTLTexture> filter, Option<IMTLTexture> output = default)
        => asked.SwapIO(held => held.Add((filter.InputScale, new Size((int)picture.Width, (int)picture.Height))))
            .Bind(_ => output.Traverse(target => IO.lift(() => Copied(picture, target))).As()).Map(unit);

    public Fin<EffectReach> Reach(GuidePrefilter prefilter) => new EffectReach(24, 16);

    public void Dispose() { }

    private static Unit Copied(IMTLTexture picture, IMTLTexture target) {
        using IMTLCommandQueue queue = Assert.IsType<IMTLCommandQueue>(picture.Device.CreateCommandQueue(), exactMatch: false);
        using IMTLCommandBuffer commands = Assert.IsType<IMTLCommandBuffer>(queue.CommandBuffer(), exactMatch: false);
        using IMTLBlitCommandEncoder blit = Assert.IsType<IMTLBlitCommandEncoder>(commands.BlitCommandEncoder, exactMatch: false);
        blit.CopyFromTexture(picture, 0, 0, default, new MTLSize((nint)picture.Width, (nint)picture.Height, 1), target, 0, 0, default);
        blit.EndEncoding();
        commands.Commit();
        commands.WaitUntilCompleted();
        return unit;
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class StackRunTests(Fixtures fixtures) {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(320, 200).ThrowIfFail();
    private static readonly PixelExtent s_large = PixelExtent.Validated(16_384, 16_384).ThrowIfFail();
    private static readonly Rectangle s_window = new(133, 71, 60, 44);

    [Fact]
    public async Task AModelStoringNoChainRendersUntouchedWhileAnEditBeginsFromTheCatalogsOpeningChain() {
        EffectDefinition<EffectChain> definition = StackRun.Effect(EffectCatalog.Standard);
        EffectChain running = await definition.Restored(None).RunAsync(TestContext.Current.CancellationToken);

        Assert.False(definition.Runs(running));
        Assert.True(definition.Runs(definition.Start));
        Assert.Equal(EffectCatalog.Standard.Initial, definition.Start);
    }

    // --- [WINDOWS]

    [Fact]
    public async Task GlareDrawnInWindowsMatchesTheWholeGradeAndRefusesNoLargeFrame() {
        const int Strip = 11;
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        PixelFrame light = Light(static at => new Vector4(at.X / 320f, at.Y / 200f, at is { X: > 150 and < 156, Y: > 90 and < 96 } ? 40f : 0.2f, 1f));

        _ = await RhinoHost.RunAsync(RhinoHost.Native(
            from camera in new CameraSource.Port(ViewportTarget.Active).Read(doc)
            from source in IO.lift(FrameSource.Of(light))
            let run = new StackRun(Some(doc), Chain(typeof(GlareScene))) { Camera = Some(camera) }
            from drawable in run.Drawable(s_large)
            from whole in run.Rendered(source)
            from drawn in run.Streams(new RenderedView(source, doc, camera) { Window = Some(s_window) }, static graph =>
                Fin.Succ((Seq((graph.Root, graph.Context.Encoding)), graph.Reach.IsSome)))
            from strips in Enumerable.Sequence(0, s_window.Height - 1, Strip).MapM(top => drawn.Pictures[0].Cut(new Rectangle(0, top, s_window.Width, Strip)))
            from compared in IO.lift(() => {
                Assert.True(drawn.Value);
                Assert.All(strips, strip => Matches(whole, strip, 0.03f));
            })
            select unit));
    }

    [Fact]
    public async Task NoiseIsRemovedInWindowsThatShareOneScaleMeasuredInTheWholeFrame() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        PixelFrame light = Light(static at => new Vector4(new Vector3((at.X + at.Y * at.Y) % 4 < 2 ? 0.12f : 0.6f), 1f));
        Atom<Seq<(float Scale, Size Size)>> asked = Atom(Seq<(float Scale, Size Size)>());
        StackRun noisy = new(Some(doc), Chain(typeof(FilmGrain))) { SourceDenoise = Some(new Denoise()) };

        _ = await RhinoHost.RunAsync(RhinoHost.Native((
            from renderer in use(use(MetalRenderer.Default).Bind(held => held.With(_ => Fin.Succ<IDenoiser>(new CopyingDenoiser(asked)))))
            from camera in new CameraSource.Port(ViewportTarget.Active).Read(doc)
            from source in IO.lift(FrameSource.Of(light))
            let run = noisy with { Renderer = Some(renderer), Camera = Some(camera) }
            from drawable in run.Drawable(s_large)
            from whole in run.Rendered(source)
            from cleared in asked.SwapIO(static _ => [])
            from drawn in run.Streams(new RenderedView(source, doc, camera) { Window = Some(s_window) }, static graph => Fin.Succ((Seq((graph.Root, graph.Context.Encoding)), unit)))
            from part in drawn.Pictures[0].Cut()
            from compared in IO.lift(() => {
                (float Scale, Size Size) cleaned = Assert.Single(asked.Value.Distinct());
                Assert.Equal(Metering.MiddleGray / 0.36f, cleaned.Scale, 1e-3f);
                Assert.True(cleaned.Size.Width < s_extent.Width && cleaned.Size.Height < s_extent.Height);
                Matches(whole, part, 1e-3f);
            })
            select unit).Bracket()));
        _ = await Expect.FailReasonAsync(RhinoHost.Native(noisy.Drawable(s_large)), RhinoReason.Unsupported);
    }

    // --- [FIXTURES]

    private static EffectChain Chain(Type effect)
        => EffectChain.Validated(EffectCatalog.Standard.Kinds.Filter(kind => kind.StateType == effect).Map(static kind => kind.First).Strict()).ThrowIfFail();

    private static PixelFrame Light(Func<(int X, int Y, int Index), Vector4> sample)
        => new(default, s_extent, s_extent, FrameImaging.Light(Gamut.StandardRgb), PixelSamples.Fill(s_extent.Width, s_extent.Height, sample));

    private static void Matches(PixelFrame whole, PixelFrame part, float apart)
        => Expect.Close(whole.Cut(new Rectangle(s_window.X + part.Window.X, s_window.Y + part.Window.Y, part.Window.Width, part.Window.Height)).ThrowIfFail().Block, part.Block, apart);
}
#endif
