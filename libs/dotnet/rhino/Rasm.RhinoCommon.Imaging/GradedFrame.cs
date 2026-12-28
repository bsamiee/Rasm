using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using System.Threading.Channels;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using CommunityToolkit.HighPerformance;
using Metal;
using Microsoft.VisualStudio.Threading;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.Metal.Frames;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Where a picture shows, by the light, the distance or the place of its pixels")]
public closed record FrameKey {
    public sealed record Light(float Stops = 0f) : FrameKey;
    public sealed record Distance(UnitsNet.Length Within) : FrameKey;
    public sealed record Line(UnitLine Across) : FrameKey;
}

[Description("What a frame shows: its light through a chain of effects, one of its channels, or the light of another frame")]
public readonly union FramePicture(EffectChain, RenderChannel, GradedFrame);

[SupportedOSPlatform("macos")]
public sealed class GradedFrame : IDisposable, IRenderedFrame {
    private sealed class Exposure(EnvIO scope, FrameSource source, double far, long generation, TextureLease rgba,
        Seq<(PlaneRole Role, PixelFrame Frame, TextureLease Texture)> textures) : IDisposable {
        private readonly TextureLease _rgba = rgba;
        private readonly FrozenDictionary<PlaneRole, FrameTexture> _planes = textures.ToFrozenDictionary(static row => row.Role, static row => (FrameTexture)row.Texture);

        internal Scoped<EnvIO> Resources { get; } = new(scope);
        internal long Generation { get; } = generation;
        internal FrameSource Source { get; } = source;
        internal HashMap<PlaneRole, (TextureLease Texture, Lazy<(float Least, float Most)> Range)> Guides { get; }
            = toHashMap(textures.Map(row => (row.Role, (row.Texture, new Lazy<(float, float)>(() => RangeOf(row.Frame, row.Role == PlaneRole.Depth, far))))));

        internal FrameTextures Into(TextureLease target) => new(_rgba, target, _planes);

        internal bool Matches(FrameSource next) => Source.Window == next.Window && Source.Digest == next.Digest && next.Guides.Count == Guides.Count
            && next.Guides.ForAll(row => Holds(row.Role.Plane, row.Frame)) && Source.Owners == next.Owners;

        private bool Holds(PlaneRole role, PixelFrame frame) => Guides.Find(role).Exists(held => held.Texture.Digest == Some(frame.Digest));

        internal static IO<Exposure> Open(MetalRenderer renderer, FrameSource source, double far, Option<Exposure> prior = default) {
            IO<TextureLease> Leased(PixelFrame frame, Option<TextureLease> held)
                => use(IO.lift(() => held.Bind(static lease => lease.Retain()).Map(Fin.Succ).IfNone(() => renderer.Textures.Leased(frame))));

            return Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), scope => (
                from rgba in Leased(source.Light, prior.Filter(held => source.Digest == held.Source.Digest).Map(static held => held._rgba))
                from textures in source.Guides.MapM(row => Leased(row.Frame, prior.Filter(held => held.Holds(row.Role.Plane, row.Frame)).Map(held => held.Guides[row.Role.Plane].Texture))
                    .Map(texture => (row.Role.Plane, row.Frame, texture)))
                select new Exposure(scope, source, far, prior.Map(static held => held.Generation + 1).IfNone(0L), rgba, textures)).Scoped(Some(scope)));
        }

        private static (float Least, float Most) RangeOf(PixelFrame frame, bool depth, double far)
            => Enumerable.Range(0, frame.Block.Length / 4).Select(index => frame.Block[index * 4])
                .Where(value => depth ? FrameSource.IsDepth(value, far) : float.IsFinite(value))
                .Aggregate((Least: float.PositiveInfinity, Most: float.NegativeInfinity), static (range, value) => (float.Min(range.Least, value), float.Max(range.Most, value)));

        public void Dispose() => Resources.Dispose();
    }

    private static readonly Unicolour s_matte = new(ColourSpace.Rgb, 1d, 1d, 1d);
    private const int RetainedProxySizes = 3;

    public static Seq<RenderChannel> CaptureChannels { get; } = FrameSource.ChannelsFor(toSeq(RenderGuide.Items)).Strict();
    public static int BytesPerPixel { get; } = CaptureChannels.Sum(static channel => channel.PixelBytes);

    private readonly StackRun _run;
    private readonly LanguageExt.Ref<Option<UnitsNet.Length>> _printWidth;
    private readonly MetalRenderer _renderer;
    private readonly EnvIO _scope;
    private readonly CancellationToken _closed;
    private readonly Lock _gate = new();
    private readonly Conduit<Unit, Unit> _changes = Conduit.make(Buffer<Unit>.Newest(1));
    private readonly AsyncLazy<Option<PixelFrame>> _clean;
    private readonly Lazy<IScopedAsyncCache<(long Generation, PixelExtent Size), GradedFrame>> _proxies = new(static () =>
        new ConcurrentLruBuilder<(long Generation, PixelExtent Size), GradedFrame>().WithCapacity(RetainedProxySizes)
            .AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build());
    private Exposure _current;
    private int _disposed;

    private GradedFrame(StackRun run, CameraView camera, Option<DocumentStamp> stamp, Option<Option<PixelFrame>> clean, EnvIO scope, MetalRenderer renderer, Exposure current) {
        Camera = camera with { Pixels = current.Source.Light.Window.Size };
        _run = run with { Camera = Some(Camera) };
        _printWidth = Ref(run.PrintWidth);
        (_scope, _closed, _renderer, Stamp, _current) = (scope, scope.Token, renderer, stamp, current);
        _clean = new(() => run.Rendering || run.SourceDenoise.IsNone
            ? Task.FromResult(Option<PixelFrame>.None)
            : clean.Match(Some: Task.FromResult, None: () => _run.Cleaned(Source).RunAsync(_closed).AsTask()), joinableTaskFactory: null);
    }

    private Exposure Current => Volatile.Read(ref _current);
    public FrameSource Source => Current.Source;
    public Option<DocumentStamp> Stamp { get; }
    public CameraView Camera { get; }
    public Option<NodaTime.Duration> Time => _run.Time;
    public PixelExtent Extent => Source.Light.Size;
    public Gamut Working => _run.Working;
    [Description("Width of the whole picture on paper, which halftones, ink and film marks measure against")]
    public Option<UnitsNet.Length> PrintWidth => _printWidth.Value;
    private StackRun Grading => _run with { PrintWidth = PrintWidth };
    private StackRun Shown(EffectChain stack) => Grading with { Stack = stack, Live = true };
    public Source<Unit> Changed => _changes.Source;
    public Seq<RenderChannel> Channels => Source.Channels;

    public bool CanIdentify(PlaneRole role) => RenderGuide.For(role).Exists(guide => Source.Identifiable.Contains(guide.Channel.Channel));

    public Option<TextureLease> GuideTexture(PlaneRole role) {
        lock (_gate)
            return Current.Guides.Find(role).Bind(static guide => guide.Texture.Retain());
    }

    public Option<(UnitsNet.Length Near, UnitsNet.Length Far)> DepthRange
        => from guide in Current.Guides.Find(PlaneRole.Depth)
           let range = guide.Range.Value
           where range is { Least: > 0f and < float.PositiveInfinity, Most: > 0f and < float.PositiveInfinity }
           let metres = LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters)
           select (UnitsNet.Length.FromMeters(range.Least * metres), UnitsNet.Length.FromMeters(range.Most * metres));

    public Fin<RenderedView> Rendered => _run.Document.ToFin(Fault.Of(RhinoReason.Missing, nameof(StackRun.Document))).Map(doc => {
        FrameSource source = Source;
        return new RenderedView(_run.Rendering ? source : this, doc, Camera) { Window = Some(source.Window), Time = Time, PreviousCamera = _run.PreviousCamera, Shot = _run.Shot, Stamp = Stamp };
    });

    IO<Size> IRenderedFrame.Size => IO.pure(Camera.Pixels);

    IO<FrameChannels> IRenderedFrame.Channels => IO.lift(() => Source.Available);

    IRenderedFrame IRenderedFrame.Source => Source;
    Option<CameraView> IRenderedFrame.View => Some(Camera);

    // --- [OPENING]

    public static IO<GradedFrame> Open(StackRun run, RenderSession session, CameraView camera, Option<DocumentStamp> stamp = default)
        => from context in IO.lift(() => run with { Document = run.Document || session.Document }).OnMainThread
           from source in Captured(session, context)
           from graded in Scopes.Transfer(Made(context, camera, source, stamp), frame =>
               when(run.Rendering, frame.Follow(session).Scoped(Some(frame._scope))).As().Map(frame))
           select graded;

    [Description("A finished or saved frame, held for as long as the scope lasts")]
    public static IO<GradedFrame> Open(StackRun run, RenderedView view)
        => FrameSource.Capture(view.Frame, run.Working, window: view.Window, document: Some(view.Document))
            .Bind(source => Made(run.Over(view) with { Working = source.Working }, view.Camera, source, view.Stamp));

    private static IO<FrameSource> Captured(RenderSession session, StackRun run)
        => FrameSource.Capture(session.Frame, run.Working, window: session.DataWindow, document: run.Document);

    private IO<Unit> Follow(RenderSession session)
        => from changes in (session.Changed(RenderWindowChange.Channels) + session.Changed(RenderWindowChange.State))
               .OpenFeed(new BoundedChannelOptions(1) { SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest })
           let update = Reread(session)
           from worker in Scopes.Forked((update >> changes.ReduceIO(unit, (_, _) => update.Map(static done => Reduced.Continue(done))))
               | @catch(static error => error.Only(RhinoReason.Unavailable, RhinoReason.Missing), static _ => unitIO))
           select unit;

    public IO<GradedFrame> Patched(IRenderedFrame patch, Rectangle region, int feather, Option<DocumentStamp> stamp = default)
        => IO.lift(() => Source).Bind(source => source.Patched(patch, region, feather, _run.Document, Some(Camera)))
            .Bind(blended => Made(Grading, Camera, blended, stamp));

    private static IO<GradedFrame> Made(StackRun run, CameraView camera, FrameSource source, Option<DocumentStamp> stamp, Option<Option<PixelFrame>> clean = default)
        => run.Drawing.Bind(renderer => Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), scope =>
               Scopes.Transfer(Exposure.Open(renderer, source, camera.Window.Far), held =>
                   IO.lift(() => new GradedFrame(run, camera, stamp, clean, scope, renderer, held)))));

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
            from changed in when(!prior.Matches(source), Exposure.Open(_renderer, source, Camera.Window.Far, Some(prior))
                .Bind(next => IO.lift(() => {
                    Exposure retired;
                    lock (_gate)
                        retired = _disposed is 0 ? Interlocked.Exchange(ref _current, next) : next;
                    retired.Dispose();
                    return !ReferenceEquals(retired, next);
                })).Uninterrupted.Bind(published => when(published, _changes.Post(unit)).As())).As()
            select unit);

    // --- [PAPER]

    [Description("Gives the picture another width on paper, and says it changed when it did")]
    public IO<Unit> Print(Option<UnitsNet.Length> width)
        => _printWidth.Exchange(_ => width).Bind(prior => when(prior != width, _changes.Post(unit)).As());

    // --- [PICTURES]

    [Description("Draws a picture of the frame, or as much of it as a key lets through, over another picture or over nothing")]
    public IO<TextureLease> Run(FramePicture picture, PixelExtent size, MTLPixelFormat format = MTLPixelFormat.RGBA16Float, Option<Rectangle> crop = default,
        Option<ColorEncoding> output = default, Option<(FrameKey Key, Option<FramePicture> Under)> keyed = default)
        => Run(picture, size, static _ => Reading.Pure(unit).As(), format, crop, output, keyed).Map(static ran => ran.Picture);

    [Description("Draws the same, and reads what it measures of the drawn picture in the same pass")]
    public IO<(TextureLease Picture, T Value)> Run<T>(FramePicture picture, PixelExtent size, Func<Picture, Reading<T>> read, MTLPixelFormat format = MTLPixelFormat.RGBA16Float,
        Option<Rectangle> crop = default, Option<ColorEncoding> output = default, Option<(FrameKey Key, Option<FramePicture> Under)> keyed = default)
        => Stable(frame => {
            PixelExtent extent = crop.IsSome ? Extent : size;
            return from top in Pictured(frame, picture, extent)
                   let target = output.IfNone(top.Encoding)
                   let linear = target with { Transfer = new Transfer.Linear() }
                   from root in keyed.Match(
                       Some: held => Keyed(frame, top, held.Key, held.Under, extent, linear).Map(pass => pass.Converted(linear, target)),
                       None: () => IO.pure(top.Pass.Converted(top.Encoding, target)))
                   from ran in Targeted(frame, root, extent, size, read(root), format, crop)
                   select ran;
        });

    private IO<Picture> Keyed(Exposure frame, (Picture Pass, ColorEncoding Encoding) top, FrameKey key, Option<FramePicture> under, PixelExtent extent, ColorEncoding linear)
        => from mask in IO.lift(key switch {
            FrameKey.Light { Stops: var stops } => new Mask(
                MaskOperation.Multiply,
                MaskKey.Luminance(_run.Working, new LevelRange(Metering.Light(stops), float.PositiveInfinity)),
                Some(StackRun.Scaled(new Picture.Frame(), Extent, extent, Resampling.Lanczos)), Inverted: false),
            FrameKey.Distance { Within: var within } => frame.Source.Roles.Find(static role => role == PlaneRole.Depth)
                .ToFin(Fault.Of(RhinoReason.Missing, PlaneRole.Depth)).Map(role => new Mask(
                MaskOperation.Multiply,
                MaskKey.Luminance(_run.Working, new LevelRange(0f, (float)within.Meters)),
                Some(StackRun.Scaled(role.Measured(new Picture.Guide(role), Extent, Some((float)LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters))),
                    Extent, extent, Resampling.Nearest)),
                Inverted: false)),
            FrameKey.Line { Across: var across } => Halved(across, extent).Map(static half => new Mask(MaskOperation.Multiply, MaskKey.Alpha, Some(half), Inverted: false)),
        })
           from backdrop in under.Traverse(picture => Pictured(frame, picture, extent)).As()
           let root = top.Pass.Converted(top.Encoding, linear)
           select backdrop.Match<Picture>(
               Some: held => BlendingMode.Normal.Composite(held.Pass.Converted(held.Encoding, linear), root, 1f, [mask]),
               None: () => BlendingMode.Normal.Composite(root, root.Opaque, 1f, [mask], AlphaComposition.DestIn));

    [Description("Draws what is chosen from the graph of a chain, and reads what it measures in the same pass")]
    public IO<(TextureLease Picture, T Value)> Run<T>(
        Func<EffectGraph, Fin<(Picture Output, Reading<T> Reading)>> choose, EffectChain stack, PixelExtent size,
        MTLPixelFormat format = MTLPixelFormat.RGBA16Float, Option<Rectangle> crop = default, EffectNeeds? needs = null)
        => Stable(frame => from extent in IO.pure(crop.IsSome ? Extent : size)
                           from graph in Graph(frame, Shown(stack), extent, needs)
                           from chosen in IO.lift(choose(graph))
                           from ran in Targeted(frame, chosen.Output, extent, size, chosen.Reading, format, crop)
                           select ran);

    [Description("A part of the graded frame at any size, drawn from its own pixels as it is in the whole frame and in a saved one")]
    public IO<TextureLease> Part(EffectChain stack, Rectangle area, PixelExtent size, ColorEncoding output)
        => from view in IO.lift(() => Rendered)
           from drawn in (Grading with { Stack = stack }).Streams(view with { Window = Some(area) }, graph =>
               Fin.Succ((Seq((graph.Root.Converted(graph.Context.Encoding, output), output)), unit)))
           from pixels in drawn.Pictures[0].Cut()
           from scaled in _renderer.Rendered(StackRun.Scaled(Picture.Of(pixels.Rebased()), pixels.Size, size, Resampling.Lanczos))
           from lease in IO.lift(_renderer.Textures.Leased(scaled))
           select lease;

    internal IO<(EffectGraph Graph, FramePixels Pixels)> Prepared(StackRun run, Option<PixelExtent> size)
        => Stable(frame => from target in IO.pure(size.Map(Extent.Fitted).IfNone(Extent))
                           from graph in Graph(frame, run with {
                               Document = run.Document || _run.Document,
                               Working = _run.Working,
                               Camera = run.Camera || Some(Camera),
                               PreviousCamera = run.PreviousCamera || _run.PreviousCamera,
                               Time = run.Time || Time,
                               Shot = _run.Shot.Bind(held => held.IsSome ? IO.pure(held) : run.Shot),
                               PrintWidth = run.PrintWidth || PrintWidth,
                           }, target)
                           select (graph, frame.Source.Pixels(target)));

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => IO.lift(() => Source).Bind(source => source.Read(channel, region));

    // --- [PROXIES]

    public IO<T> Proxy<T>(int longSide, Func<GradedFrame, IO<T>> read)
        => (from exposure in IO.lift(() => Current)
            from size in IO.lift(FrameArchive.Fitted(exposure.Source.Light.Size, longSide))
            from held in use(IO.liftVAsync(caller => OpenProxyAsync(exposure, size, caller.Token)))
            from printed in held.Value.Print(PrintWidth)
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
           from clean in Cleaned.Bind(found => found.Traverse(frame => FrameSource.Scaled(frame, size, Resampling.Lanczos)).As())
           from reduced in Made(Grading, Camera, raw, Stamp, Some(clean))
           select reduced;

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

    private IO<(TextureLease Picture, T Value)> Targeted<T>(
        Exposure frame, Picture root, PixelExtent source, PixelExtent size, Reading<T> reading, MTLPixelFormat format, Option<Rectangle> crop)
        => crop.Match(
                Some: area => IO.lift(Cropped(source, area)
                    .Map(extent => StackRun.Scaled(new Picture.Filtered(root, new ImageFilter.Crop(area)), extent, size, Resampling.Lanczos))),
                None: () => IO.pure(StackRun.Scaled(root, source, size, Resampling.Lanczos)))
            .Bind(pass => Scopes.Transfer(IO.lift(() => _renderer.Textures.Leased(new TextureShape(size, format,
                MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget))), target =>
                Encoded(frame, pass, target, reading).Map(value => (Picture: target, Value: value))));

    private IO<T> Encoded<T>(Exposure frame, Picture pass, TextureLease target, Reading<T> reading)
        => use(_renderer.Submit(pass, frame.Into(target), reading.Reads)).Bind(submission => submission.Measured(reading).Uninterrupted).Bracket();

    // --- [GRAPHS]

    private IO<EffectGraph> Graph(Exposure frame, StackRun run, PixelExtent size, EffectNeeds? needs = null)
        => (run.Cleans
               ? Cleaned.Map(static frame => frame.Map(Picture.Of))
               : IO.pure(Option<Picture>.None))
           .Bind(scene => (run with { OwnerIds = Some(frame.Source.RenderIds) }).Graph(Extent, size, frame.Source.Roles, ForegroundMask.Read(frame.Source.Light), needs, scene));

    private IO<Option<PixelFrame>> Cleaned => IO.liftAsync(caller => _clean.GetValueAsync(caller.Token));

    private IO<(Picture Pass, ColorEncoding Encoding)> Pictured(Exposure frame, FramePicture picture, PixelExtent size)
        => picture switch {
            EffectChain stack => Graph(frame, Shown(stack), size).Map(static graph => (graph.Root, graph.Context.Encoding)),
            GradedFrame prior => IO.lift(() => prior.Source).Map(source => (StackRun.Scaled(Picture.Of(source.Light), prior.Extent, size, Resampling.Lanczos), ColorEncoding.Linear(source.Working))),
            RenderChannel channel => IO.lift(Plane(frame, channel)).Map(source => (StackRun.Scaled(source.Pass, Extent, size, source.Sampling),
                channel == RenderChannel.Rgba || channel == RenderGuide.Albedo.Channel ? ColorEncoding.Linear(Working) : ColorEncoding.Srgb)),
        };

    private static Fin<Picture> Halved(UnitLine line, PixelExtent size) {
        Vector2 start = DistanceField.Point(size, line.From);
        Vector2 along = DistanceField.Point(size, line.To) - start;
        DistanceField boundary = DistanceField.HalfPlane(size, start, UnitsNet.Angle.FromRadians(double.Atan2(-along.X, along.Y)));
        ShapeStyle matte = ShapeStyle.Default with { Outline = s_matte, Fill = s_matte };
        EffectContext context = new(size, ColorEncoding.Srgb.Gamut, DisplayDevice.Srgb) { Signal = ColorEncoding.Srgb.Transfer };
        return matte.Painted(boundary, size, context.Seeded(0)).Map(colors => context.Painted(colors));
    }

    private Fin<(Picture Pass, Resampling Sampling)> Plane(Exposure frame, RenderChannel channel)
        => channel == RenderChannel.Rgba
            ? (new Picture.Frame(), Resampling.Lanczos)
            : toSeq(RenderGuide.Items).Find(guide => guide.Channel == channel && frame.Guides.ContainsKey(guide.Plane)).ToFin(Fault.Of(RhinoReason.Missing, channel))
                .Map(guide => (Visualized(guide, frame.Guides[guide.Plane].Range), StackRun.Sampled(guide.Plane)));

    private Picture Visualized(RenderGuide guide, Lazy<(float Least, float Most)> ends) {
        Picture source = new Picture.Guide(guide.Plane);
        return guide.Switch((Source: source, Range: ends, Extent),
            depth: Scalars,
            normal: static plane => new Picture.Transformed(PlaneRole.Normal.Measured(plane.Source, plane.Extent, None), new ColorTransform.Range(Some((-1f, 0f)), Some((1f, 1f)))),
            albedo: static plane => plane.Source,
            objectId: Scalars,
            materialId: Scalars);

        static Picture Scalars((Picture Source, Lazy<(float Least, float Most)> Range, PixelExtent Extent) plane)
            => plane.Range.Value is var range && float.IsFinite(range.Least) && float.IsFinite(range.Most) && range.Most > range.Least
                ? new Picture.Transformed(plane.Source, new ColorTransform.Range(Some((range.Least, 0f)), Some((range.Most, 1f))))
                : plane.Source;
    }

    // --- [CLEANUP]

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
