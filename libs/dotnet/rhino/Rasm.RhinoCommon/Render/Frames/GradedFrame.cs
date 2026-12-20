using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using CommunityToolkit.HighPerformance;
using Metal;
using Microsoft.VisualStudio.Threading;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal;
using Rasm.Metal.Frames;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FrameSample(Unicolour Color, float Stops, Option<UnitsNet.Length> Distance, Option<Guid> Object, Option<Guid> Material) {
    public Seq<Guid> ObjectCandidates { get; init; }
    public Seq<Guid> MaterialCandidates { get; init; }
    public bool SharedObjectId => ObjectCandidates.Count > 1;
    public bool SharedMaterialId => MaterialCandidates.Count > 1;

    public Option<Vector3> SceneRgb {
        get {
            (double r, double g, double b) = Color.RgbLinear.Tuple;
            Vector3 rgb = new((float)r, (float)g, (float)b);
            return Conversions.Present(Color.Alpha.A > 0d && float.IsFinite(rgb.X) && float.IsFinite(rgb.Y) && float.IsFinite(rgb.Z), rgb);
        }
    }
}

public closed record FrameKey {
    public sealed record Light(float Stops = 0f) : FrameKey;
    public sealed record Distance(UnitsNet.Length Within) : FrameKey;
    public sealed record Line(UnitLine Across) : FrameKey;
}

public readonly union FramePicture(EffectChain, RenderChannel, GradedFrame);

public sealed record RenderOwnerId(RenderWindow.StandardChannels Channel, ushort Id, Seq<Guid> Owners);

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class GradedFrame : IDisposable, IRenderedFrame {

    // --- [STATE]

    private static readonly RenderChannel.Standard s_rgba = new(RenderWindow.StandardChannels.RGBA);
    private static readonly Unicolour s_matte = new(ColourSpace.Rgb, 1d, 1d, 1d);
    private const int RetainedProxySizes = 3;

    public static Seq<RenderChannel> CaptureChannels { get; } = s_rgba.Cons(toSeq(GuideRole.Items).Map<RenderChannel>(static role => role.Channel)).Strict();
    public static int KeptPixelBytes { get; } = CaptureChannels.Sum(static channel => channel.PixelBytes);

    private readonly StackRun _run;
    private readonly PassEncoder _encoder;
    private readonly TextureLease _rgba;
    private readonly Rectangle _window;
    private readonly Atom<(PixelFrame Pixels, UInt128 Digest)> _source;
    private readonly Seq<(GuideRole Role, PixelFrame Frame, Lazy<(float Least, float Most)> Range)> _guides;
    private readonly FrozenDictionary<GuideRole, TextureLease> _textures;
    private readonly FrozenDictionary<GuideRole, IMTLTexture> _planes;
    private readonly FrozenDictionary<GuideRole, UInt128> _digests;
    private readonly HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> _owners;
    private readonly HashSet<RenderWindow.StandardChannels> _identifiable;
    private readonly HashMap<Guid, ushort> _renderIds;
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly CancellationToken _closed;
    private readonly AsyncSemaphore? _updates;
    private readonly Conduit<Unit, Unit> _changes = Conduit.make(Buffer<Unit>.Newest(1));
    private readonly Microsoft.VisualStudio.Threading.AsyncLazy<Option<PixelFrame>> _clean;
    private readonly Lazy<IScopedAsyncCache<(UInt128 Source, PixelExtent Size), GradedFrame>> _proxies = new(static () =>
        new ConcurrentLruBuilder<(UInt128 Source, PixelExtent Size), GradedFrame>().WithCapacity(RetainedProxySizes)
            .AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build());
    private int _disposed;

    private GradedFrame(StackRun run, CameraView camera, Rectangle window, PassEncoder encoder, PixelFrame light, TextureLease rgba,
        Seq<(GuideRole Role, PixelFrame Frame)> guides, FrozenDictionary<GuideRole, TextureLease> textures, Option<DocumentStamp> stamp,
        HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> owners, Option<Option<PixelFrame>> clean, bool live) {
        CameraView sampled = camera with { Pixels = light.Window.Size };
        (_run, Camera, _window, Extent, _encoder, _source, _rgba, _textures, Stamp, _owners, _closed) =
            (run with { Camera = Some(sampled) }, sampled, window, light.Size, encoder, Atom((light, TexturePool.Digest(light))), rgba, textures, stamp, owners, _scope.Token);
        _updates = live ? new AsyncSemaphore(1) : null;
        Seq<(RenderWindow.StandardChannels Channel, ushort Id, Guid Owner)> unique = toSeq(owners.AsIterable())
            .Choose(static entry => entry.Value.Head.Filter(_ => entry.Value.Count is 1).Map(owner => (entry.Key.Channel, entry.Key.Id, owner))).Strict();
        _renderIds = toHashMap(unique.Map(static entry => (entry.Owner, entry.Id)));
        _identifiable = toHashSet(unique.Map(static entry => entry.Channel));
        _guides = guides.Map(guide => (guide.Role, guide.Frame, Range: new Lazy<(float Least, float Most)>(() =>
            RangeOf(guide.Frame, Conversions.Present(guide.Role == GuideRole.Depth, camera.Window.Far))))).Strict();
        _planes = textures.ToFrozenDictionary(static row => row.Key, row => row.Value.Reading(encoder.Queue));
        _digests = guides.ToFrozenDictionary(static row => row.Role, static row => TexturePool.Digest(row.Frame));
        _clean = new(() => run.Rendering || run.SourceDenoise.IsNone
            ? Task.FromResult(Option<PixelFrame>.None)
            : clean.Match(Some: Task.FromResult, None: () => Denoised(light).RunAsync(_closed).AsTask()), joinableTaskFactory: null);
    }

    public Option<DocumentStamp> Stamp { get; }
    public CameraView Camera { get; }
    public Option<NodaTime.Duration> Time => _run.Time;
    public PixelExtent Extent { get; }
    public Gamut Working => _run.Working;
    public Source<Unit> Changed => _changes.Source;
    public Seq<RenderChannel> Channels => s_rgba.Cons(_guides.Map<RenderChannel>(static guide => guide.Role.Channel));

    public Seq<RenderOwnerId> CapturedOwnerIds
        => toSeq(_owners.AsIterable()).Map(static entry => new RenderOwnerId(entry.Key.Channel, entry.Key.Id, entry.Value));

    public bool CanIdentify(GuideRole role) => _identifiable.Contains(role.Channel.Channel) && _guides.Exists(guide => guide.Role == role);

    public Option<TextureLease> GuideTexture(GuideRole role) => _textures.TryGetValue(role, out TextureLease? held) ? held.Retain() : None;

    public Option<(UnitsNet.Length Near, UnitsNet.Length Far)> DepthRange
        => from guide in _guides.Find(static guide => guide.Role == GuideRole.Depth)
           let range = guide.Range.Value
           where range is { Least: > 0f and < float.PositiveInfinity, Most: > 0f and < float.PositiveInfinity }
           let metres = LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters)
           select (UnitsNet.Length.FromMeters(range.Least * metres), UnitsNet.Length.FromMeters(range.Most * metres));

    public Fin<FramePrint> Print => _run.Document.ToFin(Fault.Of(RhinoReason.Missing, nameof(StackRun.Document))).Map(doc =>
        new FramePrint(this, doc, Camera) { Window = Some(_window), Time = Time, PreviousCamera = _run.PreviousCamera });

    IO<Size> IRenderedFrame.Size => IO.pure(new Size(Extent.Width, Extent.Height));

    IO<FrameChannels> IRenderedFrame.Channels => IO.pure(new FrameChannels(Channels.Map(static channel => channel.Id), toHashSet(Channels.Map(static channel => channel.Id)), Some(s_rgba.Id)));

    private Seq<GuideRole> Held => _guides.Map(static guide => guide.Role);

    // --- [OPENING]

    public static IO<GradedFrame> Open(StackRun run, TakeFrame take, Option<DocumentStamp> stamp = default)
        => Open(run with { Time = take.Moment.Time, PreviousCamera = take.PreviousCamera }, take.Session, take.Camera, stamp);

    public static IO<GradedFrame> Open(StackRun run, RenderSession session, CameraView camera, Option<DocumentStamp> stamp = default)
        => from size in session.Frame.Size
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from channels in session.Frame.Channels
           from light in session.Frame.ReadColor(extent, FrameLayers.Light(run.Working))
           from guides in toSeq(GuideRole.Items).Filter(role => channels.Holds(role.Channel)).MapM(role =>
               session.Frame.Read(role.Channel.Channel).Map(read => (role, FrameLayers.Framed(read, new PixelContent.Values(), extent, extent))))
           from graded in Scopes.Transfer(Made(run, camera, session.DataWindow, light, guides, stamp, live: run.Rendering), frame =>
               when(run.Rendering, frame.Follow(session).Scoped(Some(frame._scope))).As().Map(_ => frame))
           select graded;

    private IO<Unit> Follow(RenderSession session)
        => from changes in use(IO.lift(static () => Conduit.make(Buffer<Unit>.Newest(1))), static signal => signal.Complete())
           from subscribed in (session.Events.Of<RenderWindowEvent.ChannelChanged>().WithHeadless().Signal()
               + session.Events.Of<RenderWindowEvent.SessionStateChanged>().WithHeadless().Signal()).Subscribe(_ => ignore(changes.Post(unit).Run()))
           from worker in Scopes.Forked(changes.Source.ReduceIO(unit, (_, _) =>
               (Reread(session.Frame).Map(static _ => true)
                   | @catch(static error => error.Only(RhinoReason.Unavailable, RhinoReason.Missing), static _ => IO.pure(value: false)))
               .Map(static live => live ? Reduced.Continue(unit) : Reduced.Done(unit))))
           from ready in changes.Post(unit)
           select unit;

    public static IO<GradedFrame> Read(StackRun run, FilePath layers)
        => from metadata in Imaging.Files.ImageFile.Metadata(layers)
           from kept in IO.lift((run.Camera.Map(static camera => Fin.Succ(camera)).IfNone(() => Field<CameraView>(metadata, nameof(CameraView), layers)),
                   Field<Seq<GuideRole>>(metadata, nameof(GuideRole), layers),
                   Field<Rectangle>(metadata, nameof(RenderSession.DataWindow), layers))
               .Apply(static (camera, held, window) => (Camera: camera, Held: held, Window: window)).As())
           from stamp in IO.lift(metadata.Fields.Find(nameof(DocumentStamp)).Traverse(static text => Decoded<DocumentStamp>(text)).As())
           from previous in IO.lift(metadata.Fields.Find(nameof(StackRun.PreviousCamera)).Traverse(static text => Decoded<CameraView>(text)).As())
           from time in IO.lift(metadata.Fields.Find(nameof(StackRun.Time)).Traverse(static text => Decoded<NodaTime.Duration>(text)).As())
           from owners in IO.lift(metadata.Fields.Find(nameof(CapturedOwnerIds)).Traverse(static text => Decoded<Seq<RenderOwnerId>>(text)).As())
           from light in Imaging.Files.ImageFile.Read(layers, Some(Named(s_rgba)))
           from working in IO.lift(light.Content.Encoding.Map(static encoding => encoding.Gamut).ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(StackRun.Working)))))
           from guides in kept.Held.MapM(role => Imaging.Files.ImageFile.Read(layers, Some(Named(role.Channel))).Map(frame => (role, frame)))
           from graded in Made(run with { Working = working, Time = run.Time || time, PreviousCamera = run.PreviousCamera || previous }, kept.Camera, kept.Window, light, guides, stamp,
               owners.Map(static rows => toHashMap(rows.Map(static row => ((row.Channel, row.Id), row.Owners)))))
           select graded;

    private static IO<GradedFrame> Made(StackRun run, CameraView camera, Rectangle window, PixelFrame light, Seq<(GuideRole Role, PixelFrame Frame)> guides,
        Option<DocumentStamp> stamp, Option<HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>>> owners = default,
        Option<Option<PixelFrame>> clean = default, bool live = false)
        => from valid in IO.lift(Fault.Unless(RenderRegion.Fits(window, light.Window.Size)
               && guides.ForAll(row => row.Frame.Window == light.Window && row.Frame.Extent.Equals(light.Extent))
               && guides.Map(static row => row.Role).Distinct().Count == guides.Count, RhinoReason.Mismatched, (light.Window, light.Extent)))
           from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(RhinoReason.Missing, nameof(MTLDevice.SystemDefault))))
           from encoder in PassEncoder.For(device)
           from identities in owners.Map(static held => IO.pure(held)).IfNone(() => Owners(run.Document, guides.Map(static guide => guide.Role)))
           from graded in Scopes.Transfer(IO.lift(() => encoder.Textures.Leased(light)), rgba =>
               Scopes.Transfer(guides.Map(guide => IO.lift(() => encoder.Textures.Leased(guide.Frame))))
                   .Map(textures => new GradedFrame(run, camera, window, encoder, light, rgba, guides,
                       guides.Zip(textures).ToFrozenDictionary(static pair => pair.First.Role, static pair => pair.Second), stamp, identities, clean, live)))
           select graded;

    private static IO<HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>>> Owners(Option<RhinoDoc> document, Seq<GuideRole> guides)
        => IO.lift(() => {
            Seq<RenderWindow.StandardChannels> channels = guides.Filter(static role => role == GuideRole.ObjectId || role == GuideRole.MaterialId)
                .Map(static role => role.Channel.Channel).Strict();
            return document.Filter(_ => !channels.IsEmpty).Map(doc => Owners(doc, channels)).IfNone([]);
        }).OnMainThread;

    private static HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> Owners(RhinoDoc doc, Seq<RenderWindow.StandardChannels> channels) {
        Seq<Rhino.DocObjects.RhinoObject> objects = FrameLayers.Objects(doc);
        return toHashMap(channels.Bind(channel => FrameLayers.Owners(doc, objects, channel).Map(owner => (Key: (channel, owner.Id), owner.Owner)))
            .GroupBy(static row => row.Key, static row => row.Owner)
            .Select(static matches => (matches.Key, toSeq(matches.Distinct()).Strict())));
    }

    private static (float Least, float Most) RangeOf(PixelFrame frame, Option<double> far) {
        double limit = far.IfNone(double.PositiveInfinity);
        return Enumerable.Range(0, frame.Size.Width * frame.Size.Height)
            .Select(index => MemoryMarshal.Cast<float, Vector4>(frame.Block)[index].X)
            .Where(value => float.IsFinite(value) && (far.IsNone || (IsDepth(value) && value <= limit)))
            .Aggregate((Least: float.PositiveInfinity, Most: float.NegativeInfinity),
                static (range, value) => (float.Min(range.Least, value), float.Max(range.Most, value)));
    }

    private IO<T> Stable<T>(IO<T> work)
        => IO.lift(_closed.ThrowIfCancellationRequested) >> Optional(_updates).Match(
            Some: gate => (from scope in IO.env
                           from token in use(() => CancellationTokenSource.CreateLinkedTokenSource(scope.Token, _closed))
                           from entered in Scopes.Acquired(IO.liftAsync(() => gate.EnterAsync(token.Token)))
                           from result in work
                           select result).Bracket(),
            None: () => work);

    private IO<Unit> Reread(RenderFrame frame)
        => from light in frame.ReadColor(Extent, _source.Value.Pixels.Content)
           let digest = TexturePool.Digest(light)
           from refreshed in Stable(when(digest != _source.Value.Digest,
               from rgba in use(IO.lift(() => _rgba.Retain().ToFin(Errors.Cancelled)))
               from written in IO.lift(() => TexturePool.Written(rgba.Texture, light))
               from replaced in _source.SwapIO(_ => (light, digest))
               from announced in _changes.Post(unit)
               select unit).As().Bracket())
           select refreshed;

    // --- [PICTURES]

    public IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Run(
        EffectChain stack, PixelExtent size, Seq<PixelPass.Measured> measurements = default,
        MTLPixelFormat format = MTLPixelFormat.RGBA16Float, Option<Rectangle> crop = default, Option<ColorEncoding> output = default)
        => Targeted(Pictured(stack, crop.IsSome ? Extent : size, output), size, measurements, Leased(size, format), crop);

    public IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured, T Value)> Run<T>(
        Func<EffectGraph, Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, T Value)>> choose, EffectChain stack, PixelExtent size,
        MTLPixelFormat format = MTLPixelFormat.RGBA16Float, Option<Rectangle> crop = default, EffectNeeds? needs = null, Option<Rectangle> window = default) {
        IO<TextureLease> leased = Leased(size, format);
        return Stable(from extent in IO.lift(window.Match(
                              Some: area => Fault.Unless(RenderRegion.Fits(area, new Size(Extent.Width, Extent.Height)), RhinoReason.OutOfRange, (area, Extent))
                                  .Bind(_ => PixelExtent.Validated(area.Width, area.Height)),
                              None: () => crop.IsSome ? Extent : size))
                      from graph in Graph(_run with { Stack = stack }, extent, needs, window)
                      from chosen in IO.lift(choose(graph))
                      from encoded in Targeted(chosen.Output, extent, size, chosen.Readings, leased, crop)
                      select (encoded.Picture, encoded.Measured, chosen.Value));
    }

    public IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Run(
        EffectChain stack, PixelExtent size, FrameKey key, Option<FramePicture> under, Seq<PixelPass.Measured> measurements = default,
        MTLPixelFormat format = MTLPixelFormat.RGBA32Float, Option<Rectangle> crop = default, Option<ColorEncoding> output = default)
        => Targeted(Compared(stack, crop.IsSome ? Extent : size, key, under, output), size, measurements, Leased(size, format), crop);

    private IO<PixelPass> Compared(EffectChain stack, PixelExtent size, FrameKey key, Option<FramePicture> under, Option<ColorEncoding> output)
        => from graph in Graph(stack, size)
           let target = output.IfNone(graph.Context.Encoding)
           let linear = target with { Transfer = new Transfer.Linear() }
           let root = graph.Root.Converted(graph.Context.Encoding, linear)
           from mask in IO.lift(key switch {
               FrameKey.Light { Stops: var stops } => new Mask(
                   MaskOperation.Multiply,
                   new MaskKey.Luminance(_run.Working, new LevelRange(Metering.MiddleGray * float.Exp2(stops), float.PositiveInfinity)),
                   Some(StackRun.Scaled(new PixelPass.Frame(), Extent, size, Sampling.Lanczos)), Inverted: false),
               FrameKey.Distance { Within: var within } => Held.Find(static role => role == GuideRole.Depth)
                   .ToFin(Fault.Of(RhinoReason.Missing, GuideRole.Depth)).Map(role => new Mask(
                   MaskOperation.Multiply,
                   new MaskKey.Luminance(_run.Working, new LevelRange(0f, (float)within.Meters)),
                   Some(StackRun.Scaled(role.Measured(new PixelPass.Guide(role), Extent, Some((float)LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters))),
                       Extent, size, Sampling.Nearest)),
                   Inverted: false)),
               FrameKey.Line { Across: var across } => new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some(Halved(across, size)), Inverted: false),
           })
           from backdrop in under.Traverse(picture => Pictured(picture, size, Some(linear))).As()
           let combined = backdrop.Match<PixelPass>(
               Some: held => BlendingMode.Normal.Composite(held, root, 1f, [mask]),
               None: () => BlendingMode.Normal.Composite(root, root, 1f, [mask], AlphaComposition.DestIn))
           select combined.Converted(linear, target);

    public IO<TextureLease> Shown(RenderChannel channel, PixelExtent size, MTLPixelFormat format = MTLPixelFormat.RGBA16Float,
        Option<ColorEncoding> output = default, Option<Rectangle> crop = default)
        => Targeted(Pictured(channel, crop.IsSome ? Extent : size, output), size, [], Leased(size, format), crop).Map(static run => run.Picture);

    internal IO<(EffectGraph Graph, FramePixels Pixels)> Prepared(StackRun run, Option<PixelExtent> size)
        => Stable(from source in _source.ValueIO
                  let target = size.Map(Extent.Fitted).IfNone(Extent)
                  from graph in Graph(run with {
                      Working = _run.Working,
                      Camera = run.Camera || Some(Camera),
                      PreviousCamera = run.PreviousCamera || _run.PreviousCamera,
                      Time = run.Time || Time,
                  }, target)
                  select (graph, new FramePixels(target) { Frame = source.Pixels, Guides = toHashMap(_guides.Map(static guide => (guide.Role, guide.Frame))) }));

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => IO.lift(() =>
            from frame in channel switch {
                RenderWindow.StandardChannels.RGBA => _source.Value.Pixels,
                var other => _guides.Find(guide => guide.Role.Channel.Channel == other).Map(static guide => guide.Frame).ToFin(Fault.Of(RhinoReason.Missing, other)),
            }
            let window = region.IfNone(() => new Rectangle(0, 0, Extent.Width, Extent.Height))
            from valid in Fault.Unless(RenderRegion.Fits(window, frame.Window.Size), RhinoReason.OutOfRange, window)
            select Copied(frame, window));

    public IO<Unit> Write(FrameSave save, FilePath path)
        => save switch {
            FrameSave.Encoded encoded => encoded.Written(this, path),
            FrameSave.Image or FrameSave.Frame => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (save, path))),
        };

    // --- [PATCHES]

    public IO<GradedFrame> Patched(IRenderedFrame patch, Rectangle region, int feather, Option<DocumentStamp> stamp = default)
        => from valid in IO.lift(Fault.Unless(feather >= 0 && RenderRegion.Fits(region, new Size(Extent.Width, Extent.Height)),
               RhinoReason.OutOfRange, (region, Extent, feather)))
           from size in patch.Size
           from source in IO.lift(PatchWindow(patch, size, region))
           from channels in patch.Channels
           from complete in IO.lift(Fault.Unless(channels.Holds(s_rgba) && Held.ForAll(role => channels.Holds(role.Channel)),
               RhinoReason.Missing, Channels.Filter(channel => !channels.Holds(channel))))
           from extent in IO.lift(PixelExtent.Validated(region.Width, region.Height))
           from mask in IO.lift(Conversions.Present(feather > 0, feather).Traverse(width => Feathered(extent, width)).As())
           from light in patch.Read(s_rgba.Channel, source)
           from blended in Spliced(_source.Value.Pixels, light, region, extent, mask)
           from planes in _guides.MapM(guide => patch.Read(guide.Role.Channel.Channel, source)
               .Bind(read => Spliced(guide.Frame, read, region, extent, guide.Role == GuideRole.Albedo ? mask : None))
               .Map(frame => (guide.Role, frame)))
           from owners in patch is GradedFrame graded
               ? IO.pure(graded._owners.Filter((key, _) => _guides.Exists(guide => guide.Role.Channel.Channel == key.Channel)))
               : Owners(_run.Document, Held)
           from result in Made(_run, Camera, _window, blended, planes, stamp,
               Some(_owners.Union(owners, static (_, prior, added) => (prior + added).Distinct().Strict())))
           select result;

    private Fin<Option<Rectangle>> PatchWindow(IRenderedFrame patch, Size size, Rectangle region)
        => from camera in (size == region.Size, size == Camera.Pixels) switch {
            (true, _) => Camera.Cropped(region),
            (false, true) => Camera,
            _ => Fault.Of(RhinoReason.Mismatched, (size, region)),
        }
           from registered in Fault.Unless(patch is not GradedFrame graded
               || (graded.Working == Working && graded.Camera.SameFraming(camera.In(graded.Camera.Unit))),
               RhinoReason.Mismatched, (camera, region))
           select Conversions.Present(size != region.Size, region);

    private static Fin<Mask> Feathered(PixelExtent size, int feather) {
        Vector2 half = (new Vector2(size.Width, size.Height) - Vector2.One) / (2f * size.ShortSide);
        DistanceField inside = new DistanceField.Inverted(new DistanceField.Box(half, 0f));
        Matrix3x2 frame = DistanceField.Frame(size, size.Point(UnitPoint.Center.Vector), UnitsNet.Angle.Zero);
        PixelPass distance = new PixelPass.Generated(size, new ProceduralField.Focus(inside, frame, (float)feather / size.ShortSide, Power: 1, Cap: 1f));
        int steps = int.Clamp((size.ShortSide - 1) / 2, 1, feather);
        float[] weights = [.. Enumerable.Range(0, steps + 1).Select(inset => 0.5f * (1f - float.CosPi((float)inset / feather)))
            .SelectMany(static weight => Enumerable.Repeat(weight, 3))];
        return Lut1D.From(weights, Vector3.Zero, new Vector3((float)steps / feather)).Map(curve =>
            new Mask(MaskOperation.Multiply, new MaskKey.Lightness(Gamut.StandardRgb),
                Some<PixelPass>(new PixelPass.Point(distance, new ColorTransform.ChannelCurve(curve))), Inverted: false));
    }

    private static IO<PixelFrame> Spliced(PixelFrame prior, Memory2D<float> read, Rectangle area, PixelExtent size, Option<Mask> mask)
        => from valid in IO.lift(Fault.Unless(read.Height == area.Height && read.Width == (long)area.Width * 4, RhinoReason.Mismatched, (area, read.Height, read.Width)))
           let patch = FrameLayers.Framed(read, prior.Content, size, size)
           from tile in mask.Match(
               Some: matte => PassEncoder.Rendered(BlendingMode.Normal.Mixed(new PixelPass.Filtered(PixelPass.Of(prior), new ImageFilter.Crop(area)),
                   PixelPass.Of(patch), 1f, [matte]).IfNone(() => PixelPass.Of(patch)), size),
               None: () => IO.pure(patch))
           select new PixelFrame(prior.Origin, prior.Size, prior.Extent, prior.Content, pixels => {
               prior.Block.CopyTo(pixels);
               tile.View.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(pixels).AsSpan2D(prior.Size.Height, prior.Size.Width)
                   .Slice(area.Y, area.X, area.Height, area.Width));
           });

    // --- [PROXIES]

    public IO<T> Proxy<T>(int longSide, Func<GradedFrame, IO<T>> read)
        => (from bound in IO.lift(PixelExtent.Validated(longSide, longSide))
            from source in _source.ValueIO
            from held in use(IO.liftVAsync(caller => OpenProxyAsync(source, Extent.Fitted(bound), caller.Token)))
            from value in read(held.Value)
            select value).Bracket();

    private async ValueTask<Lifetime<GradedFrame>> OpenProxyAsync((PixelFrame Pixels, UInt128 Digest) source, PixelExtent size, CancellationToken cancellation) {
        cancellation.ThrowIfCancellationRequested();
        _closed.ThrowIfCancellationRequested();
        IScopedAsyncCache<(UInt128 Source, PixelExtent Size), GradedFrame> cache = _proxies.Value;
        (UInt128 Source, PixelExtent Size) key = (source.Digest, size);
        Task<Lifetime<GradedFrame>> pending = cache.ScopedGetOrAddAsync(key, async (_, light) =>
            new Scoped<GradedFrame>(await Downsized(light, size).RunAsync(_closed).ConfigureAwait(false)), source.Pixels).AsTask();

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

    private IO<GradedFrame> Downsized(PixelFrame light, PixelExtent size)
        => from raw in Resampled(light, size)
           from clean in Cleaned.Bind(found => found.Traverse(frame => Scaled(frame, size, Sampling.Lanczos)).As())
           from reduced in Made(_run, Camera, raw.Window, raw.Light, raw.Guides, Stamp, Some(_owners), Some(clean))
           select reduced;

    private IO<(Rectangle Window, PixelFrame Light, Seq<(GuideRole Role, PixelFrame Frame)> Guides)> Resampled(PixelFrame source, PixelExtent size)
        => from light in Scaled(source, size, Sampling.Lanczos)
           from planes in _guides.MapM(guide => Scaled(guide.Frame, size, StackRun.Sampled(guide.Role)).Map(frame => (guide.Role, frame)))
           let window = Rectangle.FromLTRB(
               (int)((long)_window.Left * size.Width / Extent.Width), (int)((long)_window.Top * size.Height / Extent.Height),
               (int)(((long)_window.Right * size.Width + Extent.Width - 1) / Extent.Width), (int)(((long)_window.Bottom * size.Height + Extent.Height - 1) / Extent.Height))
           select (Window: window, Light: light, Guides: planes);

    private static IO<PixelFrame> Scaled(PixelFrame frame, PixelExtent size, Sampling sampling)
        => frame.Size.Equals(size) ? IO.pure(frame) : PassEncoder.Rendered(StackRun.Scaled(PixelPass.Of(frame), frame.Size, size, sampling), size)
            .Map(rendered => rendered.As(rendered.Content.Encoded(frame.Content.Encoding)));

    public IO<Unit> Keep(TimeProvider clock, FilePath layers, int longSide, Option<DocumentStamp> stamp = default)
        => from bound in IO.lift(PixelExtent.Validated(longSide, longSide))
           from source in _source.ValueIO
           from pixels in Resampled(source.Pixels, Extent.Fitted(bound))
           from software in IO.lift(static () => Session.PlugIn.Map(static plugIn => plugIn.Name))
           from density in _run.Document.Map(static doc => RenderSettingsSource.Read(doc, static settings => IO.lift(() => settings.ImageDpi)))
               .IfNone(static () => use(static () => new RenderSettings()).Map(static settings => settings.ImageDpi).Bracket())
           from fields in IO.lift((Field(Camera with { Pixels = pixels.Light.Window.Size }), Field(Held), Field(pixels.Window), Field(CapturedOwnerIds.Strict()))
               .Apply(static (camera, held, window, owners) => Map((nameof(CameraView), camera), (nameof(GuideRole), held), (nameof(RenderSession.DataWindow), window),
                   (nameof(CapturedOwnerIds), owners))).As())
           from stored in IO.lift((stamp || Stamp).Traverse(static value => Field(value)).As())
           from previous in IO.lift(_run.PreviousCamera.Traverse(static value => Field(value)).As())
           from time in IO.lift(Time.Traverse(static value => Field(value)).As())
           let metadata = new FileMetadata(software, clock.GetUtcNow(), density, time.Fold(previous.Fold(
               stored.Fold(fields, static (entries, value) => entries.Add(nameof(DocumentStamp), value)),
               static (entries, value) => entries.Add(nameof(StackRun.PreviousCamera), value)),
               static (entries, value) => entries.Add(nameof(StackRun.Time), value)))
           let planes = pixels.Guides.Map(static guide => new ExrLayer<PixelFrame>(Named(guide.Role.Channel), guide.Frame,
               guide.Role.Channel.Channel switch {
                   RenderWindow.StandardChannels.DistanceFromCamera => ExrChannels.Z,
                   RenderWindow.StandardChannels.NormalXYZ => ExrChannels.Xyz,
                   RenderWindow.StandardChannels.AlbedoRGB => ExrChannels.Rgb,
                   RenderWindow.StandardChannels.ObjectIds or RenderWindow.StandardChannels.MaterialIds => ExrChannels.V,
                   _ => ExrChannels.Rgba,
               }))
           let file = new Imaging.Files.ImageFile.Exr(new ExrLayer<PixelFrame>(Named(s_rgba), pixels.Light, ExrChannels.Rgba).Cons(planes),
               OutputDepth.Float32, ExrCompression.Zip, Multipart: !planes.IsEmpty)
           from written in FilePublication.Write(layers, stream => file.Write(metadata, stream))
           select unit;

    // --- [SAMPLES]

    public Option<FrameSample> At(UnitPoint point)
        => Volatile.Read(ref _disposed) is 0 && _window.Contains(Pixel(Extent, point))
            ? Some(Sample(_source.Value.Pixels, point))
            : None;

    private Option<float> ViewDepthAt(UnitPoint point)
        => Volatile.Read(ref _disposed) is 0 && _window.Contains(Pixel(Extent, point))
            ? Guided(GuideRole.Depth, point).Map(static texel => texel.X).Filter(depth => IsDepth(depth) && depth <= Camera.Window.Far)
            : None;

    public Option<UnitsNet.Length> DistanceAt(UnitPoint point)
        => ViewDepthAt(point).Map(depth => UnitsNet.Length.FromMeters(depth * LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters)));

    public Option<Point3d> SurfaceAt(UnitPoint point)
        => ViewDepthAt(point).Filter(depth => depth >= Camera.Window.Near).Map(depth => {
            System.Drawing.Point pixel = Pixel(Extent, point);
            return Camera.SheetAt(depth).PointAt((pixel.X + 0.5d) / Extent.Width, 1d - (pixel.Y + 0.5d) / Extent.Height);
        });

    private Seq<Guid> Candidates(GuideRole role, UnitPoint point)
        => Guided(role, point).Bind(texel => texel.X is >= 0f and <= ushort.MaxValue && float.IsInteger(texel.X)
            ? _owners.Find((role.Channel.Channel, (ushort)texel.X)) : None).IfNone([]);

    public IO<Option<FrameSample>> ResolvedAt(UnitPoint point)
        => from held in IO.lift(() => At(point))
           from resolved in (from sample in held.Filter(static read => read.SharedObjectId || read.SharedMaterialId)
                             from doc in _run.Document
                             select (doc, sample)).Traverse(row => Picked(row.doc, point, row.sample.ObjectCandidates, row.sample.MaterialCandidates)
                                 .Map(hit => hit.Map(picked => row.sample with {
                                     Object = row.sample.Object || Conversions.Present(row.sample.SharedObjectId, picked.Object),
                                     Material = row.sample.Material || picked.Material.Filter(_ => row.sample.SharedMaterialId),
                                 }))).As()
           select resolved.Flatten() || held;

    private IO<Option<(Guid Object, Option<Guid> Material)>> Picked(RhinoDoc doc, UnitPoint point, Seq<Guid> objects, Seq<Guid> materials)
        => Viewports.With(doc, new ViewportTarget.Active(), row =>
            from tolerances in Tolerances.Read(doc, Some(Viewports.SpaceIn(Some(row.Viewport))))
            from info in use(() => new ViewportInfo(row.Viewport))
            from pose in IO.lift(CameraPose.Of(info))
            let units = Viewports.Units(doc, Some(row.Viewport))
            let camera = Camera.Unit == units ? Camera : Camera.In(units)
            let size = row.Viewport.Size
            let client = from matched in Conversions.Present(camera.Pose.Matches(pose, tolerances), camera)
                         let at = row.Viewport.WorldToClient(matched.Sheet.PointAt((float)point.X, 1d - (float)point.Y))
                         where at.IsValid && at.X >= 0d && at.X < size.Width && at.Y >= 0d && at.Y < size.Height
                         select new System.Drawing.Point((int)at.X, (int)at.Y)
            from hits in client.Match(
                Some: at => Picks.Find(doc, new PickRequest(new PickRegion.At(at)) {
                    PickMode = Some(Rhino.Input.Custom.PickMode.Shaded), SubObjectSelectionEnabled = Some(value: true),
                }),
                None: static () => IO.pure(Seq<PickCapture>()))
            select toSeq(hits.Filter(hit => objects.IsEmpty || objects.Exists(id => id == hit.ObjectId))
                    .OrderBy(hit => hit.SelectionPoint.Map(location => location.DistanceTo(camera.Pose.Frame.Origin)).IfNone(double.PositiveInfinity)))
                .Head.Bind(hit => Optional(doc.Objects.FindId(hit.ObjectId)).Map(found =>
                    (found.Id, (hit.GeometryComponentIndex.Bind(index => Optional(found.GetRenderMaterial(index))).ToSeq() + FrameLayers.Materials(found))
                        .Map(static paint => paint.Id).Find(id => materials.IsEmpty || materials.Exists(candidate => candidate == id))))))
            .OnMainThread;

    private FrameSample Sample(PixelFrame frame, UnitPoint point) {
        Vector4 light = Texel(frame, point);
        Vector3 color = light.W > 0f && frame.Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Associated
            ? light.AsVector3() / light.W : light.AsVector3();
        Seq<Guid> objects = Candidates(GuideRole.ObjectId, point);
        Seq<Guid> materials = Candidates(GuideRole.MaterialId, point);
        return new FrameSample(
            new Unicolour(_run.Working.Configuration, ColourSpace.RgbLinear, color.X, color.Y, color.Z, light.W),
            Vector3.Dot(_run.Working.Luminance, color) switch {
                > 0f and var luminance => float.Log2(luminance / Metering.MiddleGray),
                _ => float.NegativeInfinity,
            },
            DistanceAt(point), objects.Count is 1 ? objects.Head : None, materials.Count is 1 ? materials.Head : None) {
            ObjectCandidates = objects,
            MaterialCandidates = materials,
        };
    }

    private static bool IsDepth(float distance) => distance is > 0f and < 1e9f;

    // --- [ENCODING]

    private IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Targeted(
        IO<PixelPass> graph, PixelExtent size, Seq<PixelPass.Measured> measurements, IO<TextureLease> leased, Option<Rectangle> crop)
        => Stable(graph.Bind(root => Targeted(root, crop.IsSome ? Extent : size, size, measurements, leased, crop)));

    private IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Targeted(
        PixelPass root, PixelExtent source, PixelExtent size, Seq<PixelPass.Measured> measurements, IO<TextureLease> leased, Option<Rectangle> crop)
        => crop.Match(
                Some: area => IO.lift(Fault.Unless(RenderRegion.Fits(area, new Size(source.Width, source.Height)), RhinoReason.OutOfRange, (area, source))
                    .Bind(_ => PixelExtent.Validated(area.Width, area.Height))
                    .Map(extent => StackRun.Scaled(new PixelPass.Filtered(root, new ImageFilter.Crop(area)), extent, size, Sampling.Lanczos))),
                None: () => IO.pure(StackRun.Scaled(root, source, size, Sampling.Lanczos)))
            .Bind(pass => Scopes.Transfer(leased, target => Encoded(pass, target, measurements).Map(measured => (Picture: target, Measured: measured))));

    private IO<TextureLease> Leased(PixelExtent size, MTLPixelFormat format)
        => IO.pure(new TextureShape(size, format, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget))
            .Bind(shape => IO.lift(_encoder.Textures.Leased(shape)));

    private IO<HashMap<PixelPass.Measured, MeasuredValue>> Encoded(PixelPass pass, TextureLease target, Seq<PixelPass.Measured> measurements)
        => (from rgba in use(IO.lift(() => _rgba.Retain().ToFin(Errors.Cancelled)))
            from guides in toSeq(_textures.Values).MapM(static lease => use(IO.lift(() => lease.Retain().ToFin(Errors.Cancelled))))
            from buffer in use(_encoder.Encode(pass, new FrameTextures(rgba.Reading(_encoder.Queue), target.Reading(_encoder.Queue), _planes) {
                Content = Some(_source.Value.Digest),
                GuideContents = _digests,
            }, readings: measurements))
            from completed in PassEncoder.Completed(buffer)
            from measured in IO.lift(() => PassEncoder.Measured(buffer))
            select measured).Bracket();

    // --- [PLANES]

    private IO<EffectGraph> Graph(EffectChain stack, PixelExtent size)
        => Graph(_run with { Stack = stack }, size);

    private IO<EffectGraph> Graph(StackRun run, PixelExtent size, EffectNeeds? needs = null, Option<Rectangle> window = default)
        => (!run.Rendering && run.Stack.Effects.Exists(static effect => effect.Runs)
               && !run.Stack.Effects.Exists(static effect => effect is Effect<Denoise>)
               ? Cleaned.Map(static frame => frame.Map(PixelPass.Of))
               : IO.pure(Option<PixelPass>.None))
           .Bind(scene => (run with { OwnerIds = Some(_renderIds) }).Graph(Extent, size, Held, ForegroundMask.Read(_source.Value.Pixels), needs, window, scene));

    private IO<Option<PixelFrame>> Cleaned => IO.liftAsync(caller => _clean.GetValueAsync(caller.Token));

    private IO<Option<PixelFrame>> Denoised(PixelFrame light)
        => _run.SourceDenoise.Filter(_ => !_run.Rendering).Traverse(denoise => Denoised(light, denoise)).As().Map(static frame => frame.Flatten())
            | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled),
                error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<PixelFrame>.None));

    private IO<Option<PixelFrame>> Denoised(PixelFrame light, Denoise denoise)
        => from guides in IO.pure(_guides.Filter(guide => denoise.Guides.Roles.Exists(role => role == guide.Role)).Strict())
           let context = new EffectContext(Extent, Working, _run.Display) {
               Guides = toHashMap(guides.Map(guide => (guide.Role, guide.Role.Measured(new PixelPass.Guide(guide.Role), Extent, None)))),
           }
           from result in IO.lift(denoise.Pass(new PixelPass.Frame(), context))
           from filtered in result.Bind(static effect => effect is EffectResult.Picture picture ? Some(picture.Pass) : None)
               .Traverse(pass => PassEncoder.Rendered(pass, new FramePixels(Extent) {
                   Frame = light, Guides = toHashMap(guides.Map(static guide => (guide.Role, guide.Frame))),
               }).Map(frame => frame.As(frame.Content.Encoded(light.Content.Encoding)))).As()
           select filtered;

    private IO<PixelPass> Pictured(FramePicture picture, PixelExtent size, Option<ColorEncoding> output = default)
        => picture switch {
            EffectChain stack => Graph(stack, size).Map(graph => output.Fold(graph.Root, (pass, target) => pass.Converted(graph.Context.Encoding, target))),
            GradedFrame prior => prior._source.ValueIO.Map(source => StackRun.Scaled(output.Fold(PixelPass.Of(source.Pixels), (_, target) => PixelPass.Of(source.Pixels, target)),
                prior.Extent, size, Sampling.Lanczos)),
            RenderChannel channel => IO.lift(Plane(channel)).Map(source => StackRun.Scaled(
                output.Fold(source.Pass, (pass, target) => pass.Converted(
                    channel == s_rgba || channel == GuideRole.Albedo.Channel ? new ColorEncoding(Working, new Transfer.Linear()) : ColorEncoding.Srgb, target)),
                Extent, size, source.Sampling)),
        };

    private static PixelPass Halved(UnitLine line, PixelExtent size) {
        Vector2 start = DistanceField.Point(size, line.From);
        Vector2 along = DistanceField.Point(size, line.To) - start;
        DistanceField boundary = DistanceField.HalfPlane(size, start, UnitsNet.Angle.FromRadians(double.Atan2(-along.X, along.Y)));
        ShapeStyle matte = ShapeStyle.Default with { Outline = s_matte, Fill = s_matte };
        return matte.Drawn(boundary, new EffectContext(size, ColorEncoding.Srgb.Gamut, DisplayDevice.Srgb) { Signal = ColorEncoding.Srgb.Transfer }, seed: 0);
    }

    private Fin<(PixelPass Pass, Sampling Sampling)> Plane(RenderChannel channel)
        => channel == s_rgba
            ? (new PixelPass.Frame(), Sampling.Lanczos)
            : _guides.Find(guide => guide.Role.Channel == channel).ToFin(Fault.Of(RhinoReason.Missing, channel))
                .Map(guide => (Visualized(guide.Role, guide.Range), StackRun.Sampled(guide.Role)));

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

    private Option<Vector4> Guided(GuideRole role, UnitPoint point) => _guides.Find(guide => guide.Role == role).Map(guide => Texel(guide.Frame, point));

    private static string Named(RenderChannel.Standard channel) => channel.Channel.ToString();

    private static Fin<string> Field<T>(T value) => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Encode(value).Map(static encoded => Encoding.UTF8.GetString(encoded.Bytes.Span));

    private static Fin<T> Field<T>(FileMetadata metadata, string key, FilePath layers)
        => metadata.Fields.Find(key).ToFin(Fault.Of(RhinoReason.Missing, (layers, key)))
            .Bind(static text => Decoded<T>(text));

    private static Fin<T> Decoded<T>(string text) => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text)));

    private static Memory2D<float> Copied(PixelFrame frame, Rectangle window) {
        float[] samples = GC.AllocateUninitializedArray<float>(checked(window.Width * window.Height * 4));
        frame.View.Slice(window.Y, window.X, window.Height, window.Width).Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(samples.AsSpan()));
        return new Memory2D<float>(samples, window.Height, window.Width * 4);
    }

    private static Vector4 Texel(PixelFrame frame, UnitPoint point) {
        System.Drawing.Point pixel = Pixel(frame.Size, point);
        return frame.View.Span[pixel.Y, pixel.X];
    }

    private static System.Drawing.Point Pixel(PixelExtent size, UnitPoint point)
        => new(int.Clamp((int)((float)point.X * size.Width), 0, size.Width - 1),
            int.Clamp((int)((float)point.Y * size.Height), 0, size.Height - 1));

    // --- [RELEASE]

    public void Dispose() => ignore(Interlocked.Exchange(ref _disposed, 1) is 0 ? Release() : unit);

    private Unit Release() {
        _scope.Source.Cancel();
        ignore(_changes.Complete().RunSafe());
        Conversions.Present(_proxies.IsValueCreated, _proxies).Iter(static cache => cache.Value.Clear());
        _scope.Dispose();
        _updates?.Dispose();
        toSeq(_textures.Values).Iter(static lease => lease.Dispose());
        _rgba.Dispose();
        return unit;
    }
}
