using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using System.Threading.Channels;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Darkroom.Looks;
using Darkroom.Queue;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Metal;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport.Output;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.Display;
using SkiaSharp;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PictureKey(Guid SourceId, long SourceRevision, PictureKind Kind, UnitRect Crop, PixelExtent Extent) {
    public EffectScale Scale { get; init; } = EffectScale.Broad;
    public int Moment { get; init; }
    internal Option<KeptGeneration> Kept { get; init; }
    internal Option<ComparisonPage> Comparison { get; init; }
    public Option<DocumentStamp> Scene { get; init; }
}

internal sealed record ViewportStyleKey(Option<ComparisonPage> Comparison, Guid Viewport, CameraView Camera, Guid Mode, DocumentStamp Scene, long Appearance);

// --- [CACHE] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class PictureCache : IDisposable {
    private static readonly ConditionalWeakTable<RhinoDoc, PictureCache> s_documents = [];

    private readonly IScopedAsyncCache<PictureKey, Rendered> _pictures =
        new ConcurrentLruBuilder<PictureKey, Rendered>().WithCapacity(256).AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build();

    private readonly IScopedAsyncCache<KeptGeneration, GradedFrame> _kept =
        new ConcurrentLruBuilder<KeptGeneration, GradedFrame>().WithCapacity(24).AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build();

    private readonly IScopedAsyncCache<ViewportStyleKey, TextureLease> _styles =
        new ConcurrentLruBuilder<ViewportStyleKey, TextureLease>().WithCapacity(64).AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build();

    private readonly Conduit<Unit, Unit> _changes = Conduit.make(Buffer<Unit>.Newest(1));
    private readonly Atom<(Seq<(Guid Entry, Option<long> Revision)> Entries, Option<NodaTime.Instant> Updated, HashMap<Guid, KeptCamera> Cameras)> _prints =
        Atom((Seq<(Guid, Option<long>)>(), Option<NodaTime.Instant>.None, HashMap<Guid, KeptCamera>()));
    private readonly Ref<Option<Owned<(ComparisonPage Page, CancellationToken Token)>>> _active =
        Ref(Option<Owned<(ComparisonPage, CancellationToken)>>.None);
    private readonly Channel<Unit> _displaying = Channel.CreateBounded<Unit>(1);
    private int _disposed;

    static PictureCache()
        => RhinoDoc.CloseDocument += static (_, args) => toSeq(s_documents)
            .Filter(row => args.DocumentSerialNumber is not 0 && row.Key.RuntimeSerialNumber == args.DocumentSerialNumber).Iter(static row => row.Value.Dispose());

    public static PictureCache Of(RhinoDoc doc) => s_documents.GetValue(doc, static _ => new PictureCache());

    public Source<Unit> Changed => _changes.Source;
    internal EnvIO Lifetime { get; } = EnvIO.New(token: CancellationToken.None);
    internal Channel<Unit> Reading { get; } = Channel.CreateBounded<Unit>(1);

    public IO<TextureLease> GetOrRender(PictureKey key, Func<IO<TextureLease>> render)
        => Used(key, () => render().Map(static texture => new Rendered(texture, None)),
            static picture => IO.lift(() => picture.Texture.Retain().ToFin(Errors.Cancelled)));

    internal IO<TextureLease> GetOrCapture(ViewportStyleKey key, Func<IO<TextureLease>> capture)
        => use(Lease(_styles, key, () => capture().Map(texture => {
            Trim(_styles, texture);
            return texture;
        }).Uninterrupted.OnMainThread, key.Comparison))
            .Bind(static held => IO.lift(() => held.Value.Retain().ToFin(Errors.Cancelled))).Bracket();

    internal IO<T> Film<T>(PictureKey key, Func<IO<(TextureLease Texture, MeasuredValue.Reach Reach)>> render, Func<TextureLease, MeasuredValue.Reach, IO<T>> read)
        => Used(key, () => render().Map(static made => new Rendered(made.Texture, Some(made.Reach))),
            picture => IO.lift(picture.Reach.ToFin(Fault.Of(RhinoReason.Missing, key))).Bind(reach => read(picture.Texture, reach)));

    internal IO<T> KeptProxy<T>(RhinoDoc doc, KeptGeneration kept, Func<GradedFrame, IO<T>> read)
        => use(Lease(_kept, kept, () => KeptFrames.Find(doc, kept, KeptSize.Picture)
                .Bind(frame => IO.lift(frame.ToFin(Fault.Of(DarkroomReason.Missing, kept))))))
            .Bind(held => read(held.Value)).Bracket();

    private IO<Unit> Displaying(RhinoDoc doc)
        => IO.liftVAsync(scope => _displaying.Writer.WriteAsync(unit, scope.Token).ToUnit())
            .Using(
                _ => from shown in DarkroomState.ViewOf(doc).Read
                     let view = shown.Head
                     let page = view.Bind(static held => held.ViewportComparison.Bind(static mode => mode.Comparison)
                         || held.Held<PictureTool.Strip>().Map(static strip => strip.Bands.Comparison))
                     from prior in IO.lift(() => _active.Value.Map(static held => held.Value.Page))
                     from changed in when(prior != page, (page.Match(
                         Some: next => Scopes.Replace(_active, Scopes.Acquired(
                             IO.lift(() => CancellationTokenSource.CreateLinkedTokenSource(Lifetime.Token)),
                             static source => IO.lift(source.Cancel).Ensuring(IO.lift(source.Dispose))).Map(source => (next, source.Token))).Map(unit),
                         None: () => Scopes.Clear(_active)) >> IO.lift(() => {
                             toSeq(_pictures.Keys).Filter(key => key.Comparison.IsSome && key.Comparison != page).Strict().Iter(key => ignore(_pictures.TryRemove(key)));
                             toSeq(_styles.Keys).Filter(key => key.Comparison.IsSome && key.Comparison != page).Strict().Iter(key => ignore(_styles.TryRemove(key)));
                         })).Scoped(Some(Lifetime))).As()
                     select unit,
                _ => IO.lift(() => ignore(_displaying.Reader.TryRead(out _))))
            .Scoped(Some(Lifetime));

    internal IO<DarkroomState> Standing(DarkroomState room)
        => Displaying(room.Document) >> ((!room.Walking && !room.MorningWall) || room.Run.Kept.IsEmpty
            ? IO.pure(room)
            : from prior in _prints.ValueIO
              let updated = room.Run.Work.Map(static work => work.UpdatedAt)
              let entries = room.Run.Kept.Map(static entry => (Entry: entry, Revision: KeptFrames.Revision(entry))).Strict()
              from prints in prior.Entries == entries && prior.Updated == updated
                  ? IO.pure(prior.Cameras)
                  : room.Run.Kept.MapM(static entry => (KeptFrames.At(entry, 0).Bind(found => found.Match(
                          Some: kept => KeptFrames.Metadata(kept, KeptSize.Picture, static file => KeptFrames.Field<CameraView>(file, nameof(CameraView)))
                              .Map(camera => camera.Flatten().Map(view => (entry, new KeptCamera(kept, view)))),
                          None: () => IO.pure(Option<(Guid, KeptCamera)>.None)))
                          | @catch(static error => !error.Is(Errors.Cancelled),
                              static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<(Guid, KeptCamera)>.None))))
                      .Bind(found => _prints.SwapIO(_ => (entries, updated, toHashMap(found.Somes()))))
                      .Map(static next => next.Cameras)
              select room with { Picture = room.Picture with { Prints = prints } });

    internal HashMap<Guid, MeasuredValue.Reach> Reaches(Guid sourceId, long revision, EffectChain stack)
        => toHashMap(toSeq(_pictures.Keys).Choose(key => {
            if (key.SourceId != sourceId || key.SourceRevision != revision || key.Kind is not PictureKind.Film film || film.Stack != stack
                || !_pictures.ScopedTryGet(key, out Lifetime<Rendered>? held)) return Option<(Guid, MeasuredValue.Reach)>.None;

            using Lifetime<Rendered> picture = held;
            return picture.Value.Reach.Map(reach => (film.Effect, reach));
        }));

    public void InvalidateSource(Guid sourceId) {
        toSeq(_pictures.Keys).Filter(key => key.SourceId == sourceId).Strict().Iter(key => ignore(_pictures.TryRemove(key)));
        toSeq(_kept.Keys).Filter(key => key.Entry == sourceId).Strict().Iter(key => ignore(_kept.TryRemove(key)));
    }

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) is not 0) return;

        Lifetime.Source.Cancel();
        Lifetime.Dispose();
        ignore(Reading.Writer.TryComplete());
        ignore(_displaying.Writer.TryComplete());
        _pictures.Clear();
        _kept.Clear();
        _styles.Clear();
        ignore(_changes.Complete().RunSafe());
    }

    private IO<T> Used<T>(PictureKey key, Func<IO<Rendered>> create, Func<Rendered, IO<T>> read)
        => (from held in use(Lease(_pictures, key, create, key.Comparison))
            let picture = held.Value
            from first in IO.lift(picture.First)
            from trimmed in when(first, IO.lift(() => Trim(_pictures, picture.Texture))).As()
            from posted in when(first && picture.Reach.IsSome, _changes.Post(unit)).As()
            from result in read(picture)
            select result).Bracket();

    private static void Trim<TKey, T>(IScopedAsyncCache<TKey, T> cache, TextureLease texture) where TKey : notnull where T : class, IDisposable {
        IMTLDevice device = texture.Texture.Device;
        nuint allocated = device.CurrentAllocatedSize;
        ulong budget = device.RecommendedMaxWorkingSetSize;
        int count = cache.Count;
        if (count > 0 && allocated > budget && budget is > 0 && texture.Texture.AllocatedSize is > 0 and var bytes
            && cache.Policy.Eviction is { HasValue: true, Value: { } eviction })
            eviction.Trim(int.Min(count, int.CreateSaturating((allocated - budget - 1) / bytes + 1)));
    }

    private IO<Lifetime<T>> Lease<TKey, T>(IScopedAsyncCache<TKey, T> cache, TKey key, Func<IO<T>> create, Option<ComparisonPage> page = default) where TKey : notnull where T : class, IDisposable
        => IO.liftVAsync(async caller => {
            caller.Token.ThrowIfCancellationRequested();
            var owner = page.Bind(requested => _active.Value.Filter(held => held.Value.Page == requested));
            CancellationToken token = page.IsNone ? Lifetime.Token : owner.Map(static held => held.Value.Token).IfNone(static () => new CancellationToken(canceled: true));
            Ready();
            Lifetime<T> held = await cache.ScopedGetOrAddAsync(key, async _ => {
                Ready();
                using EnvIO scope = EnvIO.New(token: token);
                T loaded = await create().RunAsync(scope).ConfigureAwait(false);
                try {
                    Ready();
                    return new Scoped<T>(loaded);
                } catch {
                    loaded.Dispose();
                    throw;
                }
            }).ConfigureAwait(false);
            try {
                caller.Token.ThrowIfCancellationRequested();
                Ready();
                return held;
            } catch {
                held.Dispose();
                ReleaseObsolete();
                throw;
            }

            void Ready() {
                token.ThrowIfCancellationRequested();
                ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) is not 0, this);
                _ = guard<Error>(page.IsNone || _active.Value == owner, () => Errors.Cancelled).ToFin().ThrowIfFail();
            }

            void ReleaseObsolete()
                => _ = (Volatile.Read(ref _disposed) is not 0 || page.Exists(requested => !_active.Value.Exists(next => next.Value.Page == requested)))
                    && cache.TryRemove(key);
        });

    private sealed class Rendered(TextureLease texture, Option<MeasuredValue.Reach> reach) : IDisposable {
        private int _read;

        internal TextureLease Texture { get; } = texture;
        internal Option<MeasuredValue.Reach> Reach { get; } = reach;
        internal bool First() => Interlocked.Exchange(ref _read, 1) is 0;
        public void Dispose() => Texture.Dispose();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal static class RenderPicture {
    internal const int ProxySide = 480;
    private static readonly PixelExtent s_proxy = PixelExtent.Validated(ProxySide, ProxySide).ThrowIfFail();
    private const int LoupeSide = 21;
    private const float ReachQuantile = 0.96f;

    private static readonly UnitRect s_whole = new(UnitPoint.Start, UnitPoint.BottomTrailing);
    private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();
    private static readonly Unicolour s_white = new(ColourSpace.Rgb, 1d, 1d, 1d);
    private static readonly Unicolour s_burn = new(ColourSpace.Rgb, 1d, 0.384d, 0.259d);
    private static readonly DifferenceAlpha s_filmAlpha = new(58f / byte.MaxValue, 248f / byte.MaxValue, 1.7f);

    public static Func<Size, IO<CameraFrame>> Shown(PictureCache cache, DarkroomState room, GradedFrame frame, PictureKind kind)
        => size => IO.lift(PixelExtent.Validated(size.Width, size.Height)).Bind(extent =>
            kind switch {
                PictureKind.Graded graded => Displayed(frame, graded.Stack, extent),
                PictureKind.Plain => Displayed(frame, EffectChain.Empty, extent),
                PictureKind.Stops stops => IO.lift(AvailableGrade(frame, stops.Stack)).Bind(grade => frame.Run(graph => Contours(graph, stops),
                    grade, extent))
                    .Map(static ran => new CameraFrame(ran.Picture)),
                PictureKind.Keyed keyed => IO.lift(AvailableGrade(frame, keyed.Stack)).Bind(grade => frame.Run(grade, extent, keyed.Key, keyed.Against switch {
                    CompareSide.Plain => Some<FramePicture>(EffectChain.Empty),
                    CompareSide.Prior => room.Picture.RegisteredPrevious.Map<FramePicture>(static prior => prior),
                    CompareSide.Channel channel => Some<FramePicture>(channel.Source),
                    CompareSide.Model => None,
                }, output: Some(ColorEncoding.Srgb))).Map(static ran => new CameraFrame(ran.Picture)),
                PictureKind.Isolated isolated => IO.lift(AvailableGrade(frame, isolated.Stack)).Bind(grade => frame.Run(graph => Isolated(graph, isolated),
                    grade, extent, needs: isolated.Mask.Needs)).Map(static ran => new CameraFrame(ran.Picture)),
                PictureKind.Film film => Differenced(cache, room.Picture, frame, film, extent,
                    static (texture, _) => IO.lift(() => texture.Retain().ToFin(Errors.Cancelled))).Map(static texture => new CameraFrame(texture)),
                PictureKind.Channel channel => frame.Shown(channel.Source, extent, output: Some(ColorEncoding.Srgb)).Map(static texture => new CameraFrame(texture)),
                PictureKind.ModelCapture model => Model(cache, room, room.Picture.SourceId, model, extent).Map(static texture => new CameraFrame(texture)),
            }).Map(picture => picture with { Tones = kind is PictureKind.Channel ? None : room.Picture.Tones, ColorSpace = Some(s_srgb) });

    internal static Func<Size, IO<CameraFrame>> Compared(PictureCache cache, DarkroomState room, GradedFrame frame, CompareSide side)
        => side switch {
            CompareSide.Plain => Shown(cache, room, frame, new PictureKind.Plain()),
            CompareSide.Prior => room.Picture.RegisteredPrevious.Match(
                Some: prior => Shown(cache, room, prior, new PictureKind.Plain()),
                None: () => _ => IO.fail<CameraFrame>(Fault.Of(DarkroomReason.Missing, nameof(PictureReading.RegisteredPrevious)))),
            CompareSide.Channel channel => Shown(cache, room, frame, new PictureKind.Channel(channel.Source)),
            CompareSide.Model model => size =>
                from bound in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                let extent = frame.Extent.Fitted(bound)
                let camera = frame.Camera with { Pixels = new Size(extent.Width, extent.Height) }
                from scene in room.Picture.SceneStamp.Match(Some: IO.pure, None: () => DocumentEvents.Stamp(room.Document))
                let capture = new ViewportCapture(new ViewportTarget.Id(model.Viewport), camera, model.Mode)
                let key = new ViewportStyleKey(None, model.Viewport, camera, model.Mode, scene, Appearance: 0L)
                from texture in cache.GetOrCapture(key, () =>
                    from encoder in PassEncoder.Default
                    from pixels in capture.Read(room.Document, view => view.Upload(encoder.Textures))
                    from uploaded in IO.lift(pixels)
                    select uploaded)
                select new CameraFrame(texture) { ColorSpace = Some(s_srgb) },
        };

    internal static IO<CameraFrame> Slice(DarkroomState room, GradedFrame frame, EffectChain stack, ComparisonPage page, Size size)
        => from bound in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           let extent = frame.Extent.Fitted(bound)
           let key = new PictureKey(room.Picture.SourceId, room.Picture.Revision, new PictureKind.Graded(stack), s_whole, extent) { Comparison = Some(page) }
           from texture in PictureCache.Of(room.Document).GetOrRender(key, () =>
               from grade in IO.lift(AvailableGrade(frame, stack))
               from ran in frame.Run(grade, extent, output: Some(ColorEncoding.Srgb))
               select ran.Picture)
           select new CameraFrame(texture) { Tones = room.Picture.Tones, ColorSpace = Some(s_srgb) };

    private static IO<CameraFrame> Displayed(GradedFrame frame, EffectChain stack, PixelExtent extent)
        => IO.lift(AvailableGrade(frame, stack)).Bind(grade => frame.Run(grade, extent,
            output: Some(ColorEncoding.Srgb))).Map(static ran => new CameraFrame(ran.Picture));

    internal static IO<CameraFrame> Styled(DarkroomState room, CameraView camera, ViewportComparison comparison, ViewportStyleChoice choice, Size size)
        => from extent in IO.lift(
               (PixelExtent.Validated(camera.Pixels.Width, camera.Pixels.Height), PixelExtent.Validated(size.Width, size.Height))
                   .Apply(static (source, bound) => source.Fitted(bound)).As())
           let framed = camera with { Pixels = new Size(extent.Width, extent.Height) }
           from scene in room.Picture.SceneStamp.Match(Some: IO.pure, None: () => DocumentEvents.Stamp(room.Document))
           let key = new ViewportStyleKey(comparison.Comparison, comparison.ViewportId, framed, choice.Id, scene, comparison.Appearance(choice))
           let capture = new ViewportCapture(comparison.Target, framed, choice.Id)
           from texture in PictureCache.Of(room.Document).GetOrCapture(key, () =>
               from encoder in PassEncoder.Default
               from pixels in choice.Style.Match(
                   Some: style => capture.Read(room.Document, comparison.Owner, style, view => view.Upload(encoder.Textures)),
                   None: () => capture.Read(room.Document, view => view.Upload(encoder.Textures)))
               from uploaded in IO.lift(pixels)
               select uploaded)
           select new CameraFrame(texture) { ColorSpace = Some(s_srgb) };

    public static IO<(Rasm.UI.Media.ImageSource Image, MeasuredValue.Reach Reach)> Film(PictureCache cache,
        DarkroomState room, Effect effect, DifferenceGain gain, bool lightTheme, SKSizeI size)
        => from frame in IO.lift(room.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame))))
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from chain in IO.lift(room.Stack.Applied(new EffectEdit.Replace(effect)))
           from film in Differenced(cache, room.Picture, frame, new PictureKind.Film(chain, effect.Id, gain, lightTheme), extent,
               static (texture, reach) => IO.lift(() => MetalImages.Backed(texture, s_srgb).Map(image => (image, reach))))
           select film;

    public static IO<Rasm.UI.Media.ImageSource> Patch(PictureCache cache, DarkroomState room, Fin<EffectChain> stack, EffectScale scale, UnitPoint spot, SKSizeI size)
        => from frame in IO.lift(room.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame))))
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from chain in IO.lift(stack)
           let crop = PatchArea(frame.Extent, scale, spot, size)
           let key = new PictureKey(room.Picture.SourceId, room.Picture.Revision, new PictureKind.Graded(chain), crop, extent) { Scale = scale }
           from image in Backed(cache.GetOrRender(key, () => scale == EffectScale.Fine ? Native(frame, chain, crop, extent) : Proxy(frame, chain, Some(crop), extent)))
           select image;

    internal static IO<Rasm.UI.Media.ImageSource> Proof(PictureCache cache, DarkroomState room, Fin<EffectChain> stack, Effect effect, SKSizeI size,
        Option<PixelExtent> analysis = default)
        => from frame in IO.lift(room.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame))))
           from chain in IO.lift(stack)
           from place in effect.Runs && effect.Kind.Scale == EffectScale.Broad
               ? Differenced(cache, room.Picture, frame,
                   new PictureKind.Film(chain, effect.Id, DarkroomWords.FilmGain(hovered: false), LightTheme: false), frame.Extent.Fitted(analysis.IfNone(s_proxy)),
                   (_, reach) => IO.pure(reach.Peak > 0f ? reach.Place : room.View.Spot))
               : IO.pure(room.View.Spot)
           from picture in Patch(cache, room, chain, effect.Kind.Scale, place, size)
           select picture;

    public static IO<Rasm.UI.Media.ImageSource> GalleryTile(PictureCache cache, DarkroomState room,
        Fin<(EffectEdit.Insert Edit, EffectChain Stack)> candidate, SKSizeI size)
        => IO.lift(candidate).Bind(trial => Proof(cache, room, trial.Stack, trial.Edit.Effect, size, PixelExtent.Validated(size.Width, size.Height).ToOption()));

    public static IO<Rasm.UI.Media.ImageSource> Frame(PictureCache cache, DarkroomState room, Fin<EffectChain> stack, Option<UnitRect> crop, SKSizeI size)
        => from frame in IO.lift(room.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame))))
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from chain in IO.lift(stack)
           let key = new PictureKey(room.Picture.SourceId, room.Picture.Revision, new PictureKind.Graded(chain), crop.IfNone(s_whole), extent)
           from image in Backed(cache.GetOrRender(key, () => Proxy(frame, chain, crop, extent)))
           select image;

    internal static IO<Rasm.UI.Media.ImageSource> Channel(GradedFrame frame, RenderChannel channel, SKSizeI size)
        => IO.lift(PixelExtent.Validated(size.Width, size.Height)).Bind(extent => Backed(frame.Shown(channel, extent, output: Some(ColorEncoding.Srgb))));

    public static IO<Rasm.UI.Media.ImageSource> Entry(PictureCache cache, DarkroomState room, QueuedRender entry, Option<EffectChain> overrideStack, SKSizeI size,
        bool allowKept = true, Option<KeptGeneration> print = default)
        => from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           let moment = room.View.Entry.Filter(id => id == entry.Id).Map(_ => room.View.Moment).IfNone(0)
           from saved in allowKept ? print.Map(static kept => IO.pure(Some(kept))).IfNone(() => KeptFrames.At(entry.Id, moment))
               : IO.pure(Option<KeptGeneration>.None)
           from picture in saved.Match(
               Some: kept => overrideStack.Match(
                       Some: IO.pure,
                       None: () => IO.lift(entry.Stack(room.Looks, room.Stack)))
                   .Bind(chain => Backed(cache.GetOrRender(new PictureKey(entry.Id, kept.Generation, new PictureKind.Graded(chain), s_whole, extent) {
                       Moment = moment, Kept = Some(kept),
                   }, () => cache.KeptProxy(room.Document, kept, proxy => Proxy(proxy, chain, None, extent))))),
               None: () => entry.Camera(room.Document, moment)
                   .Bind(camera => Backed(Model(cache, room, entry.Id, new PictureKind.ModelCapture(camera, DisplayModeDescription.WireframeId), extent))))
           select picture;

    public static IO<Rasm.UI.Media.ImageSource> Loupe(PictureCache cache, DarkroomState room, GradedFrame frame, EffectChain stack, UnitPoint center)
        => IO.lift(PixelExtent.Validated(LoupeSide, LoupeSide)).Bind(extent => {
            UnitRect crop = Window(frame.Extent, center, LoupeSide, LoupeSide);
            return Backed(cache.GetOrRender(new PictureKey(room.Picture.SourceId, room.Picture.Revision,
                new PictureKind.Graded(stack), crop, extent) { Scale = EffectScale.Fine },
                () => Native(frame, stack, crop, extent)));
        });

    // --- [RENDERING]

    private static IO<T> Differenced<T>(PictureCache cache, PictureReading picture, GradedFrame frame, PictureKind.Film film, PixelExtent extent,
        Func<TextureLease, MeasuredValue.Reach, IO<T>> read) {
        PictureKey key = new(picture.SourceId, picture.Revision, film, s_whole, extent);
        return cache.Film(key, () => IO.lift(AvailableGrade(frame, film.Stack))
                .Bind(grade => frame.Proxy(ProxySide, proxy => proxy.Run(graph => Difference(graph, film), grade, extent)))
                .Bind(ran => Scopes.Transfer(IO.pure(ran.Picture), lease =>
                    IO.lift(ran.Measured.Find(ran.Value).Bind(static value => value is MeasuredValue.Reach reach ? Some(reach) : None)
                        .ToFin(Fault.Of(RhinoReason.Missing, ran.Value.Measurement)).Map(reach => (lease, reach))))), read);
    }

    private static Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, PixelPass.Measured Value)> Difference(EffectGraph graph, PictureKind.Film film)
        => graph.Without(film.Effect).Map(bypassed => {
            PixelPass after = Display(graph);
            PixelPass before = ReferenceEquals(graph.Root, bypassed.Root) && graph.Context.Encoding == bypassed.Context.Encoding ? after : Display(bypassed);
            Measurement.Reach reach = film.Gain switch {
                DifferenceGain.Fixed => new(before, ReachQuantile),
                DifferenceGain.Scaled scaled => new(before, scaled.Quantile, scaled.Window, scaled.Analysis, scaled.Interior),
            };
            PixelPass.Measured measured = new(after, reach);
            return ((PixelPass)new PixelPass.Positional(after, new PositionalOperation.Difference(before, film.Gain,
                (film.LightTheme ? 150f : 112f) / byte.MaxValue, Some(s_filmAlpha))), Seq(measured), measured);

            static PixelPass Display(EffectGraph picture) => new PixelPass.Retained(picture.Root.Converted(picture.Context.Encoding, ColorEncoding.Srgb));
        });

    private static Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, Unit Value)> Contours(EffectGraph graph, PictureKind.Stops stops) {
        EffectContext context = graph.Context.Shown(DisplayDevice.Srgb);
        (PixelPass light, EffectContext scene) = graph.LightStep;
        PixelPass basePicture = graph.Root.Converted(graph.Context.Encoding, context.Encoding);
        return (new PixelPass.Positional(basePicture, new PositionalOperation.Contours(light.Converted(scene.Encoding, new ColorEncoding(context.Working, new Transfer.Linear())),
            context.Working, context.Encoded(stops.Above), context.Encoded(s_white), context.Encoded(s_burn), stops.Step,
            Saturation: 0.35f, Dim: 0.82f, LineWidth: 0.62f, ZeroWidth: 1.05f, LineOpacity: 0.86f, HatchPitch: 9f, BurnOpacity: 0.55f,
            BurnStops: Some(stops.BurnStops)) {
            Hatch = HatchGeometry.Default with { Normal = UnitsNet.Angle.FromDegrees(-45d), Duty = Fraction.Clamped(0.29f), FilterWidth = 1f },
        }), Seq<PixelPass.Measured>(), unit);
    }

    private static Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, Unit Value)> Isolated(EffectGraph graph, PictureKind.Isolated isolated) {
        PixelPass original = graph.Steps.Head.Map(static step => step.Input).IfNone(graph.Root);
        var previous = isolated.Effect.Bind(id => {
            HashSet<Guid> earlier = toHashSet(isolated.Stack.Effects.TakeWhile(effect => effect.Id != id).Map(static effect => effect.Id));
            return graph.Steps.TakeWhile(step => earlier.Contains(step.Effect.Id)).Last;
        });
        return isolated.Mask.Plane(previous.Map(static step => step.Mixed).IfNone(original), previous.Map(static step => step.Context).IfNone(graph.Start))
            .Map(mask => (mask.Fold(graph.Root, (root, plane) => new PixelPass.Positional(root, new PositionalOperation.Isolation(
                plane, graph.Context.Working, graph.Context.Encoded(isolated.Outline), isolated.DimOutside ? 0.45f : 1f,
                isolated.DimOutside ? 0.48f : 1f, LineWidth: 1.1f, OutlineOpacity: 0.95f, isolated.Hatch)))
                .Converted(graph.Context.Encoding, ColorEncoding.Srgb), Seq<PixelPass.Measured>(), unit));
    }

    internal static Fin<EffectChain> AvailableGrade(GradedFrame frame, EffectChain stack) {
        HashSet<RenderChannel> channels = toHashSet(frame.Channels);
        Option<GuideRole> missing = stack.Needs.Guides.Find(guide => !channels.Contains(guide.Channel));
        return missing.IsNone ? stack : stack.Applied(stack.Effects.Filter(effect => effect.Needs.Guides.Exists(guide => !channels.Contains(guide.Channel)))
            .Map<EffectEdit>(static effect => new EffectEdit.Replace(effect with { On = false })));
    }

    private static IO<TextureLease> Proxy(GradedFrame frame, EffectChain chain, Option<UnitRect> crop, PixelExtent extent)
        => IO.lift(AvailableGrade(frame, chain)).Bind(grade => frame.Proxy(ProxySide, proxy =>
            proxy.Run(grade, extent, crop: crop.Map(area => Pixels(proxy.Extent, area)), output: Some(ColorEncoding.Srgb))
                .Map(static ran => ran.Picture)));

    private static IO<TextureLease> Native(GradedFrame frame, EffectChain chain, UnitRect crop, PixelExtent extent) {
        Rectangle area = Pixels(frame.Extent, crop);
        int pad = int.Max(extent.Width, extent.Height) / 2;
        Rectangle padded = Rectangle.Intersect(new Rectangle(0, 0, frame.Extent.Width, frame.Extent.Height), Rectangle.Inflate(area, pad, pad));
        Rectangle inner = new(area.X - padded.X, area.Y - padded.Y, area.Width, area.Height);
        return IO.lift(AvailableGrade(frame, chain)).Bind(grade => frame.Run<Unit>(static graph =>
                (graph.Root.Converted(graph.Context.Encoding, ColorEncoding.Srgb), Seq<PixelPass.Measured>(), unit),
                grade, extent, crop: Some(inner), window: Some(padded)))
            .Map(static ran => ran.Picture);
    }

    private static IO<TextureLease> Model(PictureCache cache, DarkroomState room, Guid source, PictureKind.ModelCapture model, PixelExtent extent)
        => room.Picture.SceneStamp.Match(Some: IO.pure, None: () => DocumentEvents.Stamp(room.Document))
            .Bind(stamp => cache.GetOrRender(new PictureKey(source, room.Picture.Revision, model, s_whole, extent) { Scene = stamp }, () =>
                from sized in IO.lift(model.Camera.Sized(new Size(extent.Width, extent.Height)))
                from encoder in PassEncoder.Default
                from texture in FrameOverlay.Upload(room.Document, sized, model.Mode,
                    OverlayFeatures.Edges | OverlayFeatures.Isocurves | OverlayFeatures.Curves | OverlayFeatures.SectionBoundary, encoder.Textures)
                select texture));

    private static IO<Rasm.UI.Media.ImageSource> Backed(IO<TextureLease> texture) => use(texture).Bind(lease => IO.lift(() => MetalImages.Backed(lease, s_srgb))).Bracket();

    // --- [CROPS]

    internal static UnitRect PatchArea(PixelExtent extent, EffectScale scale, UnitPoint spot, SKSizeI size) {
        float width = scale == EffectScale.Fine ? 22f : 72f;
        PixelExtent source = scale == EffectScale.Fine ? extent : extent.Fitted(s_proxy);
        return Window(source, spot, width, width * size.Height / size.Width);
    }

    private static UnitRect Window(PixelExtent extent, UnitPoint center, float width, float height) {
        int across = int.Clamp((int)float.Round(width, MidpointRounding.AwayFromZero), 1, extent.Width);
        int down = int.Clamp((int)float.Round(height, MidpointRounding.AwayFromZero), 1, extent.Height);
        int left = int.Clamp((int)((float)center.X * extent.Width) - across / 2, 0, extent.Width - across);
        int top = int.Clamp((int)((float)center.Y * extent.Height) - down / 2, 0, extent.Height - down);
        Vector2 whole = new(extent.Width, extent.Height);
        return new(UnitPoint.Clamped(new Vector2(left, top) / whole), UnitPoint.Clamped(new Vector2(left + across, top + down) / whole));
    }

    private static Rectangle Pixels(PixelExtent extent, UnitRect area) {
        int left = int.Clamp((int)float.Round(extent.Width * (float)area.Low.X, MidpointRounding.AwayFromZero), 0, extent.Width - 1);
        int top = int.Clamp((int)float.Round(extent.Height * (float)area.Low.Y, MidpointRounding.AwayFromZero), 0, extent.Height - 1);
        return Rectangle.FromLTRB(left, top,
            int.Clamp((int)float.Round(extent.Width * (float)area.High.X, MidpointRounding.AwayFromZero), left + 1, extent.Width),
            int.Clamp((int)float.Round(extent.Height * (float)area.High.Y, MidpointRounding.AwayFromZero), top + 1, extent.Height));
    }
}
