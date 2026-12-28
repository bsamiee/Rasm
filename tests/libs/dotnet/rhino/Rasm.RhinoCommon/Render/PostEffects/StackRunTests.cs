#if !WINDOWS
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging;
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
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.PostEffects;

// --- [FIXTURES] ------------------------------------------------------------------------

file sealed record HeldFrame(NodaTime.Duration From) : IEffect<HeldFrame> {
    public static HeldFrame Default { get; } = new(NodaTime.Duration.Zero);

    public EffectNeeds Needs => new() { Time = true, Shot = true };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => context.At(From).Map(static held => Some<EffectResult>(held.Input));
}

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

    [Theory]
    [InlineData(typeof(FilmGrain), true)]
    [InlineData(typeof(GlareScene), false)]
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
            from small in new StackRun(Some(doc), Chain(typeof(GlareScene))).Drawable(s_extent)
            select unit));

        Fault<RhinoReason> refused = await Expect.FailReasonAsync(RhinoHost.Native(new StackRun(Some(doc), Chain(typeof(GlareScene))).Drawable(large)), RhinoReason.Unsupported);
        Assert.Equal(Chain(typeof(GlareScene)).Effects.Map(static effect => effect.Kind.Key), Assert.IsType<Seq<string>>(refused.Subject));
    }

    [Fact]
    public async Task NoiseIsRemovedInWindowsThatShareOneScaleMeasuredInTheWholeFrame() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        PixelExtent large = PixelExtent.Validated(16_384, 16_384).ThrowIfFail();
        Rectangle window = new(133, 71, 60, 44);
        PixelFrame light = new(default, s_extent, s_extent, FramePlanes.Light(Gamut.StandardRgb), PixelSamples.Fill(s_extent.Width, s_extent.Height,
            static at => new Vector4(new Vector3((at.X + at.Y * at.Y) % 4 < 2 ? 0.12f : 0.6f), 1f)));
        Atom<Seq<(float Scale, Size Size)>> asked = Atom(Seq<(float Scale, Size Size)>());
        StackRun noisy = new(Some(doc), Chain(typeof(FilmGrain))) { SourceDenoise = Some(new Denoise()) };

        await RhinoHost.RunAsync(RhinoHost.Native((
            from renderer in use(use(MetalRenderer.Default).Bind(held => held.With(_ => Fin.Succ<IDenoiser>(new CopyingDenoiser(asked)))))
            from camera in new CameraSource.Port(new ViewportTarget.Active()).Read(doc)
            from source in IO.lift(FrameSource.Of(light))
            let run = noisy with { Renderer = Some(renderer), Camera = Some(camera) }
            from drawable in run.Drawable(large)
            from whole in run.Rendered(source)
            from cleared in asked.SwapIO(static _ => [])
            from drawn in run.Streams(new RenderedView(source, doc, camera) { Window = Some(window) }, static graph => Fin.Succ((Seq((graph.Root, graph.Context.Encoding)), unit)))
            from part in drawn.Pictures[0].Cut()
            from compared in IO.lift(() => {
                (float Scale, Size Size) cleaned = Assert.Single(asked.Value.Distinct());
                Assert.Equal(Metering.MiddleGray / 0.36f, cleaned.Scale, 1e-3f);
                Assert.True(cleaned.Size.Width < s_extent.Width && cleaned.Size.Height < s_extent.Height);
                Assert.All(Enumerable.Range(0, window.Height), row => Expect.Close(
                    MemoryMarshal.Cast<Vector4, float>(whole.View.Span.GetRowSpan(window.Y + row).Slice(window.X, window.Width)),
                    MemoryMarshal.Cast<Vector4, float>(part.View.Span.GetRowSpan(row)), 1e-3f));
            })
            select unit).Bracket()));
        await Expect.FailReasonAsync(RhinoHost.Native(noisy.Drawable(large)), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task AnEffectReadsAnotherFrameOfTheShotAsItWasSavedAndAFrameNobodySavedIsRefusedByNumber() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        PixelFrame[] lights = [.. Enumerable.Range(0, 3).Select(static frame => new PixelFrame(default, s_extent, s_extent, FramePlanes.Light(Gamut.StandardRgb),
            PixelSamples.Fill(s_extent.Width, s_extent.Height, at => new Vector4(at.X / 32f, at.Y / 200f, frame + at.Index % 7, 1f))))];
        (FilePath Print, FilePath Small)[] files = new (FilePath, FilePath)[lights.Length];
        foreach (int frame in Enumerable.Range(0, files.Length))
            files[frame] = (FilePath.From(await fixtures.PathAsync($"print.{frame}.exr")).ThrowIfFail(), FilePath.From(await fixtures.PathAsync($"small.{frame}.exr")).ThrowIfFail());
        FrameSequence shot = new(24d, toHashMap(files.Select(static (saved, frame) => (frame, Seq(saved.Small, saved.Print)))));
        IO<PixelFrame> Graded(CameraView camera, FrameSource drawn, int frame)
            => new StackRun(Some(doc), EffectChain.Validated([
                EffectKind.Of<HeldFrame>("held-frame", EffectStage.SceneLight, EffectFamily.Film).First with { State = new HeldFrame(NodaTime.Duration.FromSeconds(frame / 24d)) },
            ]).ThrowIfFail()) {
                Camera = Some(camera), Time = Some(NodaTime.Duration.FromSeconds(2d / 24d)), Shot = IO.pure(Some(shot)),
            }.Rendered(drawn);

        (PixelFrame shown, IO<PixelFrame> missing) = await RhinoHost.RunAsync(RhinoHost.Native(
            from camera in new CameraSource.Port(new ViewportTarget.Active()).Read(doc)
            from sources in IO.lift(toSeq(lights).Traverse(static light => FrameSource.Of(light)).As())
            from kept in sources.Zip(toSeq(files)).Map(static (row, frame) => (row.First, row.Second, Frame: frame)).IterM(row => FrameArchive.Keep(
                new RenderedView(row.First, doc, camera) { Time = Some(NodaTime.Duration.FromSeconds(row.Frame / 24d)) }, Gamut.StandardRgb, TimeProvider.System,
                [(row.Second.Print, None), (row.Second.Small, Some(40))]))
            from graded in Graded(camera, sources[2], frame: 1)
            select (graded, Graded(camera, sources[2], frame: 5))));

        Assert.Equal(lights[1].View.Span.ToArray(), shown.View.Span.ToArray());
        Fault<RhinoReason> refused = await Expect.FailReasonAsync(RhinoHost.Native(missing), RhinoReason.Missing);
        Assert.Equal((nameof(FrameSequence), 5), refused.Subject);
    }

    private static EffectChain Chain(Type effect)
        => EffectChain.Validated(EffectCatalog.Standard.Kinds.Filter(kind => kind.StateType == effect).Map(static kind => kind.First).Strict()).ThrowIfFail();
}
#endif
