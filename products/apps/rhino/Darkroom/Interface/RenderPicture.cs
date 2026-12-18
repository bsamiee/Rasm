using System.Buffers;
using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using System.Threading.Channels;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using CommunityToolkit.HighPerformance;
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
using Rasm.RhinoCommon.Display.Modes;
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
}

internal sealed record ViewportStyleKey(ViewportTarget Viewport, CameraView Camera, Guid Mode, Option<DisplayModeDefinition> Definition,
    DocumentStamp Scene, ModeTable Appearance);

// --- [CACHE] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class PictureCache : IDisposable {
    private static readonly ConditionalWeakTable<RhinoDoc, PictureCache> s_documents = [];

    private readonly IScopedAsyncCache<PictureKey, Rendered> _pictures =
        new ConcurrentLruBuilder<PictureKey, Rendered>().WithCapacity(256).AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build();

    private readonly IScopedAsyncCache<(Guid Entry, int Moment, DateTime Written), GradedFrame> _kept =
        new ConcurrentLruBuilder<(Guid, int, DateTime), GradedFrame>().WithCapacity(24).AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build();

    private readonly IScopedAsyncCache<ViewportStyleKey, TextureLease> _styles =
        new ConcurrentLruBuilder<ViewportStyleKey, TextureLease>().WithCapacity(64).AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build();

    private readonly Conduit<Unit, Unit> _changes = Conduit.make(Buffer<Unit>.Newest(1));
    private readonly Atom<(Seq<Guid> Entries, Option<NodaTime.Instant> Updated, long Revision, HashMap<Guid, CameraView> Cameras)> _prints =
        Atom((Seq<Guid>(), Option<NodaTime.Instant>.None, 0L, HashMap<Guid, CameraView>()));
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
            })))
            .Bind(static held => IO.lift(() => held.Value.Retain().ToFin(Errors.Cancelled))).Bracket();

    internal IO<T> Film<T>(PictureKey key, Func<IO<(TextureLease Texture, MeasuredValue.Reach Reach)>> render, Func<TextureLease, MeasuredValue.Reach, IO<T>> read)
        => Used(key, () => render().Map(static made => new Rendered(made.Texture, Some(made.Reach))),
            picture => IO.lift(picture.Reach.ToFin(Fault.Of(RhinoReason.Missing, key))).Bind(reach => read(picture.Texture, reach)));

    public IO<T> KeptProxy<T>(RhinoDoc doc, Guid entryId, int moment, Func<Option<GradedFrame>, IO<T>> read, DateTime? written = null)
        => (written is { } known ? IO.pure(Some(known)) : KeptFrames.Written(entryId, moment, KeptSize.Picture)).Bind(found => found.Match(
            Some: at => use(Lease(_kept, (entryId, moment, at), () => KeptFrames.Find(doc, entryId, moment, KeptSize.Picture, written: Some(at))
                    .Bind(frame => IO.lift(frame.ToFin(Fault.Of(DarkroomReason.Missing, (entryId, moment, at)))))))
                .Bind(held => read(Some(held.Value))).Bracket(),
            None: () => read(None)));

    internal IO<DarkroomState> Standing(DarkroomState room)
        => (!room.Walking && !room.MorningWall) || room.Run.Kept.IsEmpty
            ? IO.pure(room)
            : from prior in _prints.ValueIO
              let updated = room.Run.Work.Map(static work => work.UpdatedAt)
              from prints in prior.Entries == room.Run.Kept && prior.Updated == updated && prior.Revision == room.Picture.Revision
                  ? IO.pure(prior.Cameras)
                  : room.Run.Kept.MapM(static entry => KeptFrames.Metadata<CameraView>(entry, 0, KeptSize.Picture, nameof(CameraView))
                          .Map(camera => camera.Map(view => (entry, view)))
                          .IfFail(error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<(Guid, CameraView)>.None)))
                      .Bind(found => _prints.SwapIO(_ => (room.Run.Kept, updated, room.Picture.Revision, toHashMap(found.Choose(identity)))))
                      .Map(static next => next.Cameras)
              select room with { Picture = room.Picture with { Prints = prints } };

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
        _pictures.Clear();
        _kept.Clear();
        _styles.Clear();
        ignore(_changes.Complete().RunSafe());
    }

    private IO<T> Used<T>(PictureKey key, Func<IO<Rendered>> create, Func<Rendered, IO<T>> read)
        => (from held in use(Lease(_pictures, key, create))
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

    private IO<Lifetime<T>> Lease<TKey, T>(IScopedAsyncCache<TKey, T> cache, TKey key, Func<IO<T>> create) where TKey : notnull where T : class, IDisposable
        => IO.liftVAsync(async () => {
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) is not 0, this);
            Lifetime<T> held = await cache.ScopedGetOrAddAsync(key, async _ => {
                ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) is not 0, this);
                using EnvIO scope = EnvIO.New(token: Lifetime.Token);
                return new Scoped<T>(await create().RunAsync(scope).ConfigureAwait(false));
            }).ConfigureAwait(false);
            if (Volatile.Read(ref _disposed) is 0)
                return held;
            held.Dispose();
            ignore(cache.TryRemove(key));
            throw new ObjectDisposedException(nameof(PictureCache));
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
                PictureKind.Stops stops => frame.Run(graph => Contours(graph, stops), stops.Stack, extent, MTLPixelFormat.RGBA32Float)
                    .Map(static ran => new CameraFrame(ran.Picture)),
                PictureKind.Keyed keyed => frame.Run(keyed.Stack, extent, keyed.Key, keyed.Against switch {
                    CompareSide.Plain => Some<FramePicture>(EffectChain.Empty),
                    CompareSide.Prior => room.Picture.Previous.Map<FramePicture>(static prior => prior) || Some<FramePicture>(EffectChain.Empty),
                    CompareSide.Channel channel => Some<FramePicture>(channel.Source),
                    CompareSide.Model => None,
                }, output: Some(ColorEncoding.Srgb)).Map(static ran => new CameraFrame(ran.Picture)),
                PictureKind.Isolated isolated => frame.Run(graph => Isolated(graph, isolated), isolated.Stack, extent,
                    MTLPixelFormat.RGBA32Float, needs: isolated.Mask.Needs).Map(static ran => new CameraFrame(ran.Picture)),
                PictureKind.Film film => Differenced(cache, room.Picture, frame, film, extent,
                    static (texture, _) => IO.lift(() => texture.Retain().ToFin(Errors.Cancelled))).Map(static texture => new CameraFrame(texture)),
                PictureKind.ModelCapture model => Model(cache, room, room.Picture.SourceId, model, extent).Map(static texture => new CameraFrame(texture)),
            }).Map(picture => picture with { Tones = room.Picture.Tones, ColorSpace = Some(s_srgb) });

    private static IO<CameraFrame> Displayed(GradedFrame frame, EffectChain stack, PixelExtent extent)
        => frame.Run(stack, extent, format: MTLPixelFormat.RGBA32Float, output: Some(ColorEncoding.Srgb)).Map(static ran => new CameraFrame(ran.Picture));

    internal static IO<CameraFrame> Styled(DarkroomState room, CameraView camera, ViewportTarget target, Guid mode,
        Option<DisplayModeDefinition> definition, Size size)
        => StyledTexture(room, camera, target, mode, definition, size)
            .Map(static texture => new CameraFrame(texture) { ColorSpace = Some(s_srgb) });

    internal static IO<Rasm.UI.Media.ImageSource> StyleThumbnail(DarkroomState room, CameraView camera, ViewportTarget target, Guid mode,
        Option<DisplayModeDefinition> definition, SKSizeI size)
        => Backed(StyledTexture(room, camera, target, mode, definition, new Size(size.Width, size.Height)));

    private static IO<TextureLease> StyledTexture(DarkroomState room, CameraView camera, ViewportTarget target, Guid mode,
        Option<DisplayModeDefinition> definition, Size size) {
        return from extent in IO.lift(
                   from source in PixelExtent.Validated(camera.Pixels.Width, camera.Pixels.Height)
                   from bound in PixelExtent.Validated(size.Width, size.Height)
                   select source.Fitted(bound))
               let framed = camera with { Pixels = new Size(extent.Width, extent.Height) }
               from viewport in target is ViewportTarget.Id
                   ? IO.pure(target)
                   : Viewports.With(room.Document, target, static row => IO.lift<ViewportTarget>(() => new ViewportTarget.Id(
                       row.View is RhinoPageView { ActiveDetailId: var detail } && detail != Guid.Empty
                           && row.Viewport.ViewportType is ViewportType.DetailViewport ? detail : row.Viewport.Id))).OnMainThread
               from scene in room.Picture.SceneStamp.Match(Some: IO.pure, None: () => DocumentEvents.Stamp(room.Document))
               from appearance in DisplayModes.Keys(definition.Map(static style => style.Base).IfNone(mode))
               let key = new ViewportStyleKey(viewport, framed, mode, definition, scene, appearance)
               from texture in PictureCache.Of(room.Document).GetOrCapture(key, () =>
                   from picture in definition.Match(
                       Some: style => DisplayModes.Temporary(style, held => Capture(viewport, framed, held)),
                       None: () => Capture(viewport, framed, mode))
                   from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(RhinoReason.Missing, nameof(MTLDevice.SystemDefault))))
                   from encoder in PassEncoder.For(device)
                   from uploaded in IO.lift(() => encoder.Textures.Leased(picture))
                   select uploaded)
               select texture;

        unsafe IO<PixelFrame> Capture(ViewportTarget viewport, CameraView framed, Guid id)
            => new ViewportCapture(viewport, framed, id).Read(room.Document, static pixels => {
                PixelExtent extent = PixelExtent.Validated(pixels.Size.Width, pixels.Size.Height).ThrowIfFail();
                fixed (byte* start = pixels.Bytes) {
                    int stride = pixels.BottomUp ? -pixels.Stride : pixels.Stride;
                    nint first = (nint)(start + (pixels.BottomUp ? (extent.Height - 1) * (long)pixels.Stride : 0L));
                    return PixelFrame.From(first, stride, System.Drawing.Point.Empty, extent, extent,
                        PixelLayout.Bgra32, new PixelContent.Colors(AlphaConvention.Associated, Some(ColorEncoding.Srgb)));
                }
            });
    }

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

    internal static IO<Rasm.UI.Media.ImageSource> Proof(PictureCache cache, DarkroomState room, Fin<EffectChain> stack, Effect effect, SKSizeI size)
        => from frame in IO.lift(room.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame))))
           from place in effect.On && effect.Kind.Scale == EffectScale.Broad
               ? Differenced(cache, room.Picture, frame,
                   new PictureKind.Film(room.Stack, effect.Id, DarkroomWords.FilmGain(hovered: false), LightTheme: false), frame.Extent.Fitted(s_proxy),
                   (_, reach) => IO.pure(reach.Peak > 0f ? reach.Place : room.View.Spot))
               : IO.pure(room.View.Spot)
           from picture in Patch(cache, room, stack, effect.Kind.Scale, place, size)
           select picture;

    public static IO<Rasm.UI.Media.ImageSource> GalleryTile(PictureCache cache, DarkroomState room, EffectKind kind, SKSizeI size)
        => from frame in IO.lift(room.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame))))
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from trial in IO.lift(EffectRows.Tried(room.Stack, kind))
           from spot in Differenced(cache, room.Picture, frame,
               new PictureKind.Film(trial.Stack, trial.Edit.Effect.Id, DarkroomWords.FilmGain(hovered: false), LightTheme: false), extent,
               (_, reach) => IO.pure(reach.Peak > 0f ? reach.Place : room.View.Spot))
           from image in Patch(cache, room, trial.Stack, kind.Scale, spot, size)
           select image;

    public static IO<Rasm.UI.Media.ImageSource> Frame(PictureCache cache, DarkroomState room, Fin<EffectChain> stack, Option<UnitRect> crop, SKSizeI size)
        => from frame in IO.lift(room.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame))))
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from chain in IO.lift(stack)
           let key = new PictureKey(room.Picture.SourceId, room.Picture.Revision, new PictureKind.Graded(chain), crop.IfNone(s_whole), extent)
           from image in Backed(cache.GetOrRender(key, () => Proxy(frame, chain, crop, extent)))
           select image;

    public static IO<Rasm.UI.Media.ImageSource> Entry(PictureCache cache, DarkroomState room, QueuedRender entry, Option<EffectChain> overrideStack, SKSizeI size)
        => from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           let moment = room.View.Entry.Filter(id => id == entry.Id).Map(_ => room.View.Moment).IfNone(0)
           from written in KeptFrames.Written(entry.Id, moment, KeptSize.Picture)
           from picture in written.Match(
               Some: at => {
                   EffectChain chain = overrideStack.IfNone(() => entry.Stack(room.Looks, room.Stack));
                   return Backed(cache.GetOrRender(new PictureKey(entry.Id, at.Ticks, new PictureKind.Graded(chain), s_whole, extent) { Moment = moment },
                       () => cache.KeptProxy(room.Document, entry.Id, moment, saved => saved.Match(
                           Some: kept => Proxy(kept, chain, None, extent),
                           None: () => IO.fail<TextureLease>(Fault.Of(DarkroomReason.Missing, (entry.Id, moment)))), at)));
               },
               None: () => new CameraSource.Rendered(Some(entry.View)).Read(room.Document)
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
        return cache.Film(key, () => frame.Proxy(ProxySide, proxy => proxy.Run(
                    graph => Difference(graph, film), film.Stack, extent))
                .Bind(ran => Scopes.Transfer(IO.pure(ran.Picture), lease =>
                    IO.lift(ran.Measured.Find(ran.Value).Bind(static value => value is MeasuredValue.Reach reach ? Some(reach) : None)
                        .ToFin(Fault.Of(RhinoReason.Missing, ran.Value.Measurement)).Map(reach => (lease, reach))))), read);
    }

    private static Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, PixelPass.Measured Value)> Difference(EffectGraph graph, PictureKind.Film film)
        => graph.Without(film.Effect).Map(prior => {
            PixelPass before = new PixelPass.Retained(prior.Root.Converted(prior.Context.Encoding, ColorEncoding.Srgb));
            PixelPass after = new PixelPass.Retained(graph.Root.Converted(graph.Context.Encoding, ColorEncoding.Srgb));
            Measurement.Reach reach = film.Gain switch {
                DifferenceGain.Fixed => new(before, ReachQuantile),
                DifferenceGain.Scaled scaled => new(before, scaled.Quantile, scaled.Window, scaled.Analysis, scaled.Interior),
            };
            PixelPass.Measured measured = new(after, reach);
            return ((PixelPass)new PixelPass.Positional(after, new PositionalOperation.Difference(before, film.Gain,
                (film.LightTheme ? 150f : 112f) / byte.MaxValue, Some(s_filmAlpha))), Seq(measured), measured);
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

    private static Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, Unit Value)> Isolated(EffectGraph graph, PictureKind.Isolated isolated)
        => isolated.Mask.Plane(graph.Steps.Head.Map(static step => step.Input).IfNone(graph.Root), graph.Start)
            .Map(mask => (mask.Fold(graph.Root, (root, plane) => new PixelPass.Positional(root, new PositionalOperation.Isolation(
                plane, graph.Context.Working, graph.Context.Encoded(isolated.Outline), isolated.DimOutside ? 0.45f : 1f,
                isolated.DimOutside ? 0.48f : 1f, LineWidth: 1.1f, OutlineOpacity: 0.95f, isolated.Hatch)))
                .Converted(graph.Context.Encoding, ColorEncoding.Srgb), Seq<PixelPass.Measured>(), unit));

    private static IO<TextureLease> Proxy(GradedFrame frame, EffectChain chain, Option<UnitRect> crop, PixelExtent extent)
        => frame.Proxy(ProxySide, proxy => proxy.Run(chain, extent, crop: crop.Map(area => Pixels(proxy.Extent, area)), output: Some(ColorEncoding.Srgb))
            .Map(static ran => ran.Picture));

    private static IO<TextureLease> Native(GradedFrame frame, EffectChain chain, UnitRect crop, PixelExtent extent) {
        Rectangle area = Pixels(frame.Extent, crop);
        int pad = int.Max(extent.Width, extent.Height) / 2;
        Rectangle padded = Rectangle.Intersect(new Rectangle(0, 0, frame.Extent.Width, frame.Extent.Height), Rectangle.Inflate(area, pad, pad));
        Rectangle inner = new(area.X - padded.X, area.Y - padded.Y, area.Width, area.Height);
        return frame.Run<Unit>(static graph => (graph.Root.Converted(graph.Context.Encoding, ColorEncoding.Srgb), Seq<PixelPass.Measured>(), unit),
                chain, extent, crop: Some(inner), window: Some(padded))
            .Map(static ran => ran.Picture);
    }

    private static IO<TextureLease> Model(PictureCache cache, DarkroomState room, Guid source, PictureKind.ModelCapture model, PixelExtent extent)
        => DocumentEvents.Stamp(room.Document).Bind(stamp => cache.GetOrRender(new PictureKey(source, stamp.GetHashCode(), model, s_whole, extent), () =>
               from sized in IO.lift(model.Camera.Sized(new Size(extent.Width, extent.Height)))
               from rgba in FrameOverlay.Draw(room.Document, sized, model.Mode,
                   OverlayFeatures.Edges | OverlayFeatures.Isocurves | OverlayFeatures.Curves | OverlayFeatures.SectionBoundary, new OverlayFormat.Rgba())
               from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(RhinoReason.Missing, nameof(MTLDevice.SystemDefault))))
               from encoder in PassEncoder.For(device)
               from uploaded in IO.lift(() => encoder.Textures.Leased(Drawing(rgba, extent)))
               select uploaded));

    private static unsafe PixelFrame Drawing(Memory2D<byte> rgba, PixelExtent extent) {
        using MemoryHandle pixels = rgba.Pin();
        return PixelFrame.From((nint)pixels.Pointer, extent.Width * 4, System.Drawing.Point.Empty, extent, extent,
            PixelLayout.Rgba32, new PixelContent.Colors(AlphaConvention.Associated, Some(ColorEncoding.Srgb)));
    }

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
