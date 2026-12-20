using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using System.Threading.Channels;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using CommunityToolkit.HighPerformance;
using Metal;
using Microsoft.VisualStudio.Threading;
using Rasm.Storage.Files;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal;
using Rasm.Metal.Frames;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.Skia.Editing.Values;
using Rhino;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [MODELS] --------------------------------------------------------------------------

public closed record FrameKey {
    public sealed record Light(float Stops = 0f) : FrameKey;
    public sealed record Distance(UnitsNet.Length Within) : FrameKey;
    public sealed record Line(UnitLine Across) : FrameKey;
}

public readonly union FramePicture(EffectChain, RenderChannel, GradedFrame);

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class GradedFrame : IDisposable, IRenderedFrame {

    // --- [STATE]

    private static readonly Unicolour s_matte = new(ColourSpace.Rgb, 1d, 1d, 1d);
    private const int RetainedProxySizes = 3;

    public static Seq<RenderChannel> CaptureChannels { get; } = FrameSource.ChannelsFor(toSeq(GuideRole.Items)).Strict();
    public static int KeptPixelBytes { get; } = CaptureChannels.Sum(static channel => channel.PixelBytes);

    private readonly StackRun _run;
    private readonly PassEncoder _encoder;
    private readonly EnvIO _scope;
    private readonly CancellationToken _closed;
    private readonly Lock _gate = new();
    private readonly Conduit<Unit, Unit> _changes = Conduit.make(Buffer<Unit>.Newest(1));
    private readonly Microsoft.VisualStudio.Threading.AsyncLazy<Option<PixelFrame>> _clean;
    private readonly Lazy<IScopedAsyncCache<(long Generation, PixelExtent Size), GradedFrame>> _proxies = new(static () =>
        new ConcurrentLruBuilder<(long Generation, PixelExtent Size), GradedFrame>().WithCapacity(RetainedProxySizes)
            .AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build());
    private Exposure _current;
    private int _disposed;

    private GradedFrame(StackRun run, CameraView camera, Option<DocumentStamp> stamp, Option<Option<PixelFrame>> clean, EnvIO scope, PassEncoder encoder, Exposure current) {
        Camera = camera with { Pixels = current.Source.Light.Window.Size };
        _run = run with { Camera = Some(Camera) };
        (_scope, _closed, _encoder, Stamp, _current) = (scope, scope.Token, encoder, stamp, current);
        _clean = new(() => run.Rendering || run.SourceDenoise.IsNone
            ? Task.FromResult(Option<PixelFrame>.None)
            : clean.Match(Some: Task.FromResult, None: () => Denoised(Source).RunAsync(_closed).AsTask()), joinableTaskFactory: null);
    }

    private Exposure Current => Volatile.Read(ref _current);
    public FrameSource Source => Current.Source;
    public Option<DocumentStamp> Stamp { get; }
    public CameraView Camera { get; }
    public Option<NodaTime.Duration> Time => _run.Time;
    public PixelExtent Extent => Source.Light.Size;
    public Gamut Working => _run.Working;
    public Source<Unit> Changed => _changes.Source;
    public Seq<RenderChannel> Channels => Source.Channels;
    public Seq<RenderOwnerId> CapturedOwnerIds => Source.CapturedOwnerIds;

    public bool CanIdentify(GuideRole role) => Source.Identifiable.Contains(role.Channel.Channel);

    public Option<TextureLease> GuideTexture(GuideRole role) {
        lock (_gate)
            return Current.Guides.Find(role).Bind(static guide => guide.Texture.Retain());
    }

    public Option<(UnitsNet.Length Near, UnitsNet.Length Far)> DepthRange
        => from guide in Current.Guides.Find(GuideRole.Depth)
           let range = guide.Range.Value
           where range is { Least: > 0f and < float.PositiveInfinity, Most: > 0f and < float.PositiveInfinity }
           let metres = LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters)
           select (UnitsNet.Length.FromMeters(range.Least * metres), UnitsNet.Length.FromMeters(range.Most * metres));

    public Fin<FramePrint> Print => _run.Document.ToFin(Fault.Of(RhinoReason.Missing, nameof(StackRun.Document))).Map(doc => {
        FrameSource source = Source;
        return new FramePrint(_run.Rendering ? source : this, doc, Camera) { Window = Some(source.Window), Time = Time, PreviousCamera = _run.PreviousCamera };
    });

    IO<Size> IRenderedFrame.Size => IO.pure(Camera.Pixels);

    IO<FrameChannels> IRenderedFrame.Channels => IO.lift(() => Source.Available);

    IRenderedFrame IRenderedFrame.Source => Source;
    Option<CameraView> IRenderedFrame.View => Some(Camera);

    // --- [OPENING]

    public static IO<GradedFrame> Open(StackRun run, TakeFrame take, Option<DocumentStamp> stamp = default)
        => Open(run with { Document = Some(take.Document), Time = take.Moment.Time, PreviousCamera = take.PreviousCamera }, take.Session, take.Camera, stamp);

    public static IO<GradedFrame> Open(StackRun run, RenderSession session, CameraView camera, Option<DocumentStamp> stamp = default)
        => from context in IO.lift(() => run with { Document = run.Document || session.Document }).OnMainThread
           from source in Captured(session, context)
           from graded in Scopes.Transfer(Made(context, camera, source, stamp), frame =>
               when(run.Rendering, frame.Follow(session).Scoped(Some(frame._scope))).As().Map(frame))
           select graded;

    public static IO<GradedFrame> Open(StackRun run, FramePrint print, Option<DocumentStamp> stamp = default)
        => FrameSource.Capture(print.Frame, run.Working, window: print.Window, document: Some(print.Document))
            .Bind(source => Made(run with {
                Document = Some(print.Document),
                Working = source.Working,
                Time = print.Time || run.Time,
                PreviousCamera = print.PreviousCamera || run.PreviousCamera,
            }, print.Camera, source, stamp));

    private static IO<FrameSource> Captured(RenderSession session, StackRun run)
        => FrameSource.Capture(session.Frame, run.Working, window: session.DataWindow, document: run.Document);

    private IO<Unit> Follow(RenderSession session)
        => from changes in (session.Events.Of<RenderWindowEvent.ChannelChanged>().WithHeadless().Signal()
               + session.Events.Of<RenderWindowEvent.SessionStateChanged>().WithHeadless().Signal())
               .OpenFeed(new BoundedChannelOptions(1) { SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest })
           let update = Reread(session)
           from worker in Scopes.Forked((update >> changes.ReduceIO(unit, (_, _) => update.Map(static done => Reduced.Continue(done))))
               | @catch(static error => error.Only(RhinoReason.Unavailable, RhinoReason.Missing), static _ => unitIO))
           select unit;

    public static IO<GradedFrame> Read(StackRun run, FilePath layers)
        => FrameSource.Open(run, layers).Bind(static kept => Made(kept.Run, kept.Camera, kept.Source, kept.Stamp));

    private static IO<GradedFrame> Made(StackRun run, CameraView camera, FrameSource source, Option<DocumentStamp> stamp, Option<Option<PixelFrame>> clean = default)
        => PassEncoder.Default.Bind(encoder => Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), scope =>
               Scopes.Transfer(Exposure.Open(encoder, source, camera.Window.Far), held =>
                   IO.lift(() => new GradedFrame(run, camera, stamp, clean, scope, encoder, held)))));

    private IO<T> Stable<T>(Func<Exposure, IO<T>> read)
        => IO.lift(() => {
            lock (_gate) {
                _closed.ThrowIfCancellationRequested();
                return (Frame: _current, Hold: _current.Resources.CreateLifetime());
            }
        }).Using(held => read(held.Frame), static held => IO.lift(held.Hold.Dispose));

    private IO<Unit> Reread(RenderSession session)
        => Stable(prior =>
            from source in Captured(session, _run)
            from valid in IO.lift(Fault.Unless(source.Light.Size == prior.Source.Light.Size, RhinoReason.Unavailable, source.Light.Size))
            from changed in when(!prior.Matches(source), Exposure.Open(_encoder, source, Camera.Window.Far, Some(prior))
                .Bind(next => IO.lift(() => {
                    Exposure retired;
                    lock (_gate)
                        retired = _disposed is 0 ? Interlocked.Exchange(ref _current, next) : next;
                    retired.Dispose();
                    return !ReferenceEquals(retired, next);
                })).Uninterrupted.Bind(published => when(published, _changes.Post(unit)).As())).As()
            select unit);

    private sealed class Exposure(EnvIO scope, PassEncoder encoder, FrameSource source, double far, long generation, TextureLease rgba,
        Seq<(GuideRole Role, PixelFrame Frame, TextureLease Texture)> textures) : IDisposable {
        private readonly TextureLease _rgba = rgba;
        private readonly IMTLTexture _light = rgba.Reading(encoder.Queue);
        private readonly FrozenDictionary<GuideRole, IMTLTexture> _planes = textures.ToFrozenDictionary(static row => row.Role, row => row.Texture.Reading(encoder.Queue));
        private readonly FrozenDictionary<GuideRole, UInt128> _digests = textures.ToFrozenDictionary(static row => row.Role, static row => TexturePool.Digest(row.Frame));

        internal Scoped<EnvIO> Resources { get; } = new(scope);
        internal long Generation { get; } = generation;
        internal FrameSource Source { get; } = source;
        internal HashMap<GuideRole, (TextureLease Texture, Lazy<(float Least, float Most)> Range)> Guides { get; }
            = toHashMap(textures.Map(row => (row.Role, (row.Texture, new Lazy<(float, float)>(() => RangeOf(row.Frame, row.Role == GuideRole.Depth, far))))));

        internal FrameTextures Into(IMTLTexture target) => new(_light, target, _planes) { Content = Some(Source.Digest), GuideContents = _digests };

        internal bool Matches(FrameSource next) => Source.Window == next.Window && Source.Digest == next.Digest && next.Guides.Count == Guides.Count
            && next.Guides.ForAll(row => Holds(row.Role, row.Frame)) && Source.Owners == next.Owners;

        private bool Holds(GuideRole role, PixelFrame frame) => _digests.TryGetValue(role, out UInt128 digest) && digest == TexturePool.Digest(frame);

        internal static IO<Exposure> Open(PassEncoder encoder, FrameSource source, double far, Option<Exposure> prior = default) {
            IO<TextureLease> Leased(PixelFrame frame, Option<TextureLease> held)
                => use(IO.lift(() => held.Bind(static lease => lease.Retain()).Map(Fin.Succ).IfNone(() => encoder.Textures.Leased(frame))));

            return Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), scope => (
                from rgba in Leased(source.Light, prior.Filter(held => source.Digest == held.Source.Digest).Map(static held => held._rgba))
                from textures in source.Guides.MapM(row => Leased(row.Frame, prior.Filter(held => held.Holds(row.Role, row.Frame)).Map(held => held.Guides[row.Role].Texture))
                    .Map(texture => (row.Role, row.Frame, texture)))
                select new Exposure(scope, encoder, source, far, prior.Map(static held => held.Generation + 1).IfNone(0L), rgba, textures)).Scoped(Some(scope)));
        }

        private static (float Least, float Most) RangeOf(PixelFrame frame, bool depth, double far)
            => Enumerable.Range(0, frame.Block.Length / 4).Select(index => frame.Block[index * 4])
                .Where(value => depth ? FrameSource.IsDepth(value, far) : float.IsFinite(value))
                .Aggregate((Least: float.PositiveInfinity, Most: float.NegativeInfinity), static (range, value) => (float.Min(range.Least, value), float.Max(range.Most, value)));

        public void Dispose() => Resources.Dispose();
    }

    // --- [PICTURES]

    public IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Run(
        EffectChain stack, PixelExtent size, Seq<PixelPass.Measured> measurements = default,
        MTLPixelFormat format = MTLPixelFormat.RGBA16Float, Option<Rectangle> crop = default, Option<ColorEncoding> output = default)
        => Targeted((frame, extent) => Pictured(frame, stack, extent, output), size, measurements, format, crop);

    public IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured, T Value)> Run<T>(
        Func<EffectGraph, Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, T Value)>> choose, EffectChain stack, PixelExtent size,
        MTLPixelFormat format = MTLPixelFormat.RGBA16Float, Option<Rectangle> crop = default, EffectNeeds? needs = null, Option<Rectangle> window = default)
        => Stable(frame => from extent in IO.lift(window.Match(Some: area => Cropped(Extent, area), None: () => crop.IsSome ? Extent : size))
                           from graph in Graph(frame, _run with { Stack = stack }, extent, needs, window)
                           from chosen in IO.lift(choose(graph))
                           from encoded in Targeted(frame, chosen.Output, extent, size, chosen.Readings, format, crop)
                           select (encoded.Picture, encoded.Measured, chosen.Value));

    public IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Run(
        EffectChain stack, PixelExtent size, FrameKey key, Option<FramePicture> under, Seq<PixelPass.Measured> measurements = default,
        MTLPixelFormat format = MTLPixelFormat.RGBA32Float, Option<Rectangle> crop = default, Option<ColorEncoding> output = default)
        => Targeted((frame, extent) =>
            from graph in Graph(frame, _run with { Stack = stack }, extent)
            let target = output.IfNone(graph.Context.Encoding)
            let linear = target with { Transfer = new Transfer.Linear() }
            let root = graph.Root.Converted(graph.Context.Encoding, linear)
            from mask in IO.lift(key switch {
                FrameKey.Light { Stops: var stops } => new Mask(
                    MaskOperation.Multiply,
                    new MaskKey.Luminance(_run.Working, new LevelRange(Metering.MiddleGray * float.Exp2(stops), float.PositiveInfinity)),
                    Some(StackRun.Scaled(new PixelPass.Frame(), Extent, extent, Sampling.Lanczos)), Inverted: false),
                FrameKey.Distance { Within: var within } => frame.Source.Roles.Find(static role => role == GuideRole.Depth)
                    .ToFin(Fault.Of(RhinoReason.Missing, GuideRole.Depth)).Map(role => new Mask(
                    MaskOperation.Multiply,
                    new MaskKey.Luminance(_run.Working, new LevelRange(0f, (float)within.Meters)),
                    Some(StackRun.Scaled(role.Measured(new PixelPass.Guide(role), Extent, Some((float)LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters))),
                        Extent, extent, Sampling.Nearest)),
                    Inverted: false)),
                FrameKey.Line { Across: var across } => new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some(Halved(across, extent)), Inverted: false),
            })
            from backdrop in under.Traverse(picture => Pictured(frame, picture, extent, Some(linear))).As()
            let combined = backdrop.Match<PixelPass>(
                Some: held => BlendingMode.Normal.Composite(held, root, 1f, [mask]),
                None: () => BlendingMode.Normal.Composite(root, root, 1f, [mask], AlphaComposition.DestIn))
            select combined.Converted(linear, target), size, measurements, format, crop);

    public IO<TextureLease> Shown(RenderChannel channel, PixelExtent size, MTLPixelFormat format = MTLPixelFormat.RGBA16Float,
        Option<ColorEncoding> output = default, Option<Rectangle> crop = default)
        => Targeted((frame, extent) => Pictured(frame, channel, extent, output), size, [], format, crop).Map(static run => run.Picture);

    internal IO<(EffectGraph Graph, FramePixels Pixels)> Prepared(StackRun run, Option<PixelExtent> size)
        => Stable(frame => from target in IO.pure(size.Map(Extent.Fitted).IfNone(Extent))
                           from graph in Graph(frame, run with {
                               Document = run.Document || _run.Document,
                               Working = _run.Working,
                               Camera = run.Camera || Some(Camera),
                               PreviousCamera = run.PreviousCamera || _run.PreviousCamera,
                               Time = run.Time || Time,
                           }, target)
                           select (graph, frame.Source.Pixels(target)));

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => IO.lift(() => Source).Bind(source => source.Read(channel, region));

    public IO<Unit> Write(FrameSave save, FilePath path) => save.Written(this, path);

    // --- [PATCHES]

    public IO<GradedFrame> Patched(IRenderedFrame patch, Rectangle region, int feather, Option<DocumentStamp> stamp = default)
        => IO.lift(() => Source).Bind(source => source.Patched(patch, region, feather, _run.Document, Some(Camera)))
            .Bind(blended => Made(_run, Camera, blended, stamp));

    // --- [PROXIES]

    public IO<T> Proxy<T>(int longSide, Func<GradedFrame, IO<T>> read)
        => (from exposure in IO.lift(() => Current)
            from size in IO.lift(exposure.Source.Fitted(longSide))
            from held in use(IO.liftVAsync(caller => OpenProxyAsync(exposure, size, caller.Token)))
            from value in read(held.Value)
            select value).Bracket();

    private async ValueTask<Lifetime<GradedFrame>> OpenProxyAsync(Exposure exposure, PixelExtent size, CancellationToken cancellation) {
        cancellation.ThrowIfCancellationRequested();
        _closed.ThrowIfCancellationRequested();
        IScopedAsyncCache<(long Generation, PixelExtent Size), GradedFrame> cache = _proxies.Value;
        (long Generation, PixelExtent Size) key = (exposure.Generation, size);
        Task<Lifetime<GradedFrame>> pending = cache.ScopedGetOrAddAsync(key, async (_, original) =>
            new Scoped<GradedFrame>(await Downsized(original, size).RunAsync(_closed).ConfigureAwait(false)), exposure.Source).AsTask();

        Lifetime<GradedFrame> held;
        try {
            held = await pending.WaitAsync(cancellation).ConfigureAwait(false);
        } catch (OperationCanceledException) when (cancellation.IsCancellationRequested) {
            pending.Map(Released).Forget();
            throw;
        }

        return !_closed.IsCancellationRequested ? held : Retired();

        Lifetime<GradedFrame> Retired() {
            ignore(Released(held));
            throw new OperationCanceledException(_closed);
        }

        Unit Released(Lifetime<GradedFrame> lease) {
            lease.Dispose();
            return ignore(_closed.IsCancellationRequested && cache.TryRemove(key));
        }
    }

    private IO<GradedFrame> Downsized(FrameSource source, PixelExtent size)
        => from raw in source.Resized(size)
           from clean in Cleaned.Bind(found => found.Traverse(frame => FrameSource.Scaled(frame, size, Sampling.Lanczos)).As())
           from reduced in Made(_run, Camera, raw, Stamp, Some(clean))
           select reduced;

    public IO<Unit> Keep(TimeProvider clock, FilePath layers, int longSide, Option<DocumentStamp> stamp = default, params Seq<(FilePath Layers, int LongSide)> variants)
        => IO.lift(() => Source).Bind(source => (Layers: layers, LongSide: longSide).Cons(variants).IterM(output =>
            from size in IO.lift(source.Fitted(output.LongSide))
            from pixels in source.Resized(size)
            from written in pixels.Keep(clock, output.Layers, _run, Camera, stamp || Stamp)
            select unit));

    // --- [SAMPLES]

    private Option<FrameSource> Readable => Conversions.Present(Volatile.Read(ref _disposed) is 0, Source);

    public Option<FrameSample> At(UnitPoint point) => Readable.Bind(source => source.At(point, Camera));

    public IO<Option<FrameSample>> ResolvedAt(UnitPoint point)
        => IO.lift(() => At(point)).Bind(sample => sample.Traverse(held => held.Resolved(_run.Document, Camera, point)).As());

    public Option<UnitsNet.Length> DistanceAt(UnitPoint point) => Readable.Bind(source => source.DistanceAt(point, Camera));

    public Option<Point3d> SurfaceAt(UnitPoint point) => Readable.Bind(source => source.SurfaceAt(point, Camera));

    // --- [ENCODING]

    private static Fin<PixelExtent> Cropped(PixelExtent source, Rectangle region)
        => RenderRegion.Within(new Size(source.Width, source.Height), region).Bind(static area => PixelExtent.Validated(area.Width, area.Height));

    private IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Targeted(
        Func<Exposure, PixelExtent, IO<PixelPass>> graph, PixelExtent size, Seq<PixelPass.Measured> measurements, MTLPixelFormat format, Option<Rectangle> crop)
        => Stable(frame => {
            PixelExtent extent = crop.IsSome ? Extent : size;
            return graph(frame, extent).Bind(root => Targeted(frame, root, extent, size, measurements, format, crop));
        });

    private IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Targeted(
        Exposure frame, PixelPass root, PixelExtent source, PixelExtent size, Seq<PixelPass.Measured> measurements, MTLPixelFormat format, Option<Rectangle> crop)
        => crop.Match(
                Some: area => IO.lift(Cropped(source, area)
                    .Map(extent => StackRun.Scaled(new PixelPass.Filtered(root, new ImageFilter.Crop(area)), extent, size, Sampling.Lanczos))),
                None: () => IO.pure(StackRun.Scaled(root, source, size, Sampling.Lanczos)))
            .Bind(pass => Scopes.Transfer(IO.lift(() => _encoder.Textures.Leased(new TextureShape(size, format,
                MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget))), target =>
                Encoded(frame, pass, target, measurements).Map(measured => (Picture: target, Measured: measured))));

    private IO<HashMap<PixelPass.Measured, MeasuredValue>> Encoded(Exposure frame, PixelPass pass, TextureLease target, Seq<PixelPass.Measured> measurements)
        => (from buffer in use(_encoder.Encode(pass, frame.Into(target.Reading(_encoder.Queue)), readings: measurements))
            from completed in PassEncoder.Completed(buffer).Uninterrupted
            from measured in IO.lift(() => PassEncoder.Measured(buffer))
            select measured).Bracket();

    // --- [PLANES]

    private IO<EffectGraph> Graph(Exposure frame, StackRun run, PixelExtent size, EffectNeeds? needs = null, Option<Rectangle> window = default)
        => (!run.Rendering && run.Stack.Effects.Exists(static effect => effect.Runs)
               && !run.Stack.Effects.Exists(static effect => effect is Effect<Denoise>)
               ? Cleaned.Map(static frame => frame.Map(PixelPass.Of))
               : IO.pure(Option<PixelPass>.None))
           .Bind(scene => (run with { OwnerIds = Some(frame.Source.RenderIds) }).Graph(Extent, size, frame.Source.Roles, ForegroundMask.Read(frame.Source.Light), needs, window, scene));

    private IO<Option<PixelFrame>> Cleaned => IO.liftAsync(caller => _clean.GetValueAsync(caller.Token));

    private IO<Option<PixelFrame>> Denoised(FrameSource source)
        => _run.SourceDenoise.Filter(_ => !_run.Rendering).Traverse(denoise => Denoised(source, denoise)).As().Map(static frame => frame.Flatten())
            | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled),
                error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<PixelFrame>.None));

    private IO<Option<PixelFrame>> Denoised(FrameSource source, Denoise denoise)
        => from guides in IO.pure(source.Guides.Filter(guide => denoise.Guides.Roles.Exists(role => role == guide.Role)).Strict())
           let context = new EffectContext(Extent, Working, _run.Display) {
               Guides = toHashMap(guides.Map(guide => (guide.Role, guide.Role.Measured(new PixelPass.Guide(guide.Role), Extent, None)))),
           }
           from result in IO.lift(denoise.Pass(new PixelPass.Frame(), context))
           from filtered in result.Bind(static effect => effect is EffectResult.Picture picture ? Some(picture.Pass) : None)
               .Traverse(pass => PassEncoder.Rendered(pass, source.Pixels(Extent)).Map(frame => frame.As(frame.Content.Encoded(source.Light.Content.Encoding)))).As()
           select filtered;

    private IO<PixelPass> Pictured(Exposure frame, FramePicture picture, PixelExtent size, Option<ColorEncoding> output = default)
        => picture switch {
            EffectChain stack => Graph(frame, _run with { Stack = stack }, size).Map(graph => output.Fold(graph.Root, (pass, target) => pass.Converted(graph.Context.Encoding, target))),
            GradedFrame prior => IO.lift(() => prior.Source).Map(source => StackRun.Scaled(output.Fold(PixelPass.Of(source.Light), (_, target) => PixelPass.Of(source.Light, target)),
                prior.Extent, size, Sampling.Lanczos)),
            RenderChannel channel => IO.lift(Plane(frame, channel)).Map(source => StackRun.Scaled(
                output.Fold(source.Pass, (pass, target) => pass.Converted(
                    channel == RenderChannel.Rgba || channel == GuideRole.Albedo.Channel ? new ColorEncoding(Working, new Transfer.Linear()) : ColorEncoding.Srgb, target)),
                Extent, size, source.Sampling)),
        };

    private static PixelPass Halved(UnitLine line, PixelExtent size) {
        Vector2 start = DistanceField.Point(size, line.From);
        Vector2 along = DistanceField.Point(size, line.To) - start;
        DistanceField boundary = DistanceField.HalfPlane(size, start, UnitsNet.Angle.FromRadians(double.Atan2(-along.X, along.Y)));
        ShapeStyle matte = ShapeStyle.Default with { Outline = s_matte, Fill = s_matte };
        return matte.Drawn(boundary, new EffectContext(size, ColorEncoding.Srgb.Gamut, DisplayDevice.Srgb) { Signal = ColorEncoding.Srgb.Transfer }, seed: 0);
    }

    private Fin<(PixelPass Pass, Sampling Sampling)> Plane(Exposure frame, RenderChannel channel)
        => channel == RenderChannel.Rgba
            ? (new PixelPass.Frame(), Sampling.Lanczos)
            : frame.Source.Roles.Find(role => role.Channel == channel).ToFin(Fault.Of(RhinoReason.Missing, channel))
                .Map(role => (Visualized(role, frame.Guides[role].Range), StackRun.Sampled(role)));

    private PixelPass Visualized(GuideRole role, Lazy<(float Least, float Most)> ends) {
        PixelPass source = new PixelPass.Guide(role);
        return role.Switch((Source: source, Range: ends, Extent),
            depth: Scalars,
            normal: static plane => new PixelPass.Point(GuideRole.Normal.Measured(plane.Source, plane.Extent, None), new ColorTransform.Range(Some((-1f, 0f)), Some((1f, 1f)))),
            albedo: static plane => plane.Source,
            objectId: Scalars,
            materialId: Scalars);

        static PixelPass Scalars((PixelPass Source, Lazy<(float Least, float Most)> Range, PixelExtent Extent) plane)
            => plane.Range.Value is var range && float.IsFinite(range.Least) && float.IsFinite(range.Most) && range.Most > range.Least
                ? new PixelPass.Point(plane.Source, new ColorTransform.Range(Some((range.Least, 0f)), Some((range.Most, 1f))))
                : plane.Source;
    }

    // --- [RELEASE]

    public void Dispose() => ignore(Interlocked.Exchange(ref _disposed, 1) is 0 ? Release() : unit);

    private Unit Release() {
        _scope.Source.Cancel();
        ignore(_changes.Complete().RunSafe());
        Conversions.Present(_proxies.IsValueCreated, _proxies).Iter(static cache => cache.Value.Clear());
        _scope.Dispose();
        lock (_gate)
            _current.Dispose();
        return unit;
    }
}
