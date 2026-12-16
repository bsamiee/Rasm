using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;
using CommunityToolkit.HighPerformance;
using Metal;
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
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FrameSample(Unicolour Color, float Stops, Option<UnitsNet.Length> Distance, Option<Guid> Object, Option<Guid> Material);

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

    private static readonly RenderChannel.Standard s_rgba = new(RenderWindow.StandardChannels.RGBA);
    private static readonly Unicolour s_matte = new(ColourSpace.Rgb, 1d, 1d, 1d);

    private readonly StackRun _run;
    private readonly PassEncoder _encoder;
    private readonly TextureLease _rgba;
    private readonly Rectangle _window;
    private readonly Atom<PixelFrame> _light;
    private readonly Seq<(GuideRole Role, PixelFrame Frame, Lazy<(float Least, float Most)> Range)> _guides;
    private readonly FrozenDictionary<GuideRole, TextureLease> _textures;
    private readonly FrozenDictionary<GuideRole, IMTLTexture> _planes;
    private readonly FrozenDictionary<GuideRole, UInt128> _digests;
    private readonly HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> _owners;
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly Microsoft.VisualStudio.Threading.AsyncSemaphore _gate = new(1);
    private GradedFrame? _proxy;
    private int _disposed;

    private GradedFrame(StackRun run, CameraView camera, Rectangle window, PassEncoder encoder, PixelFrame light, TextureLease rgba,
        Seq<(GuideRole Role, PixelFrame Frame)> guides, FrozenDictionary<GuideRole, TextureLease> textures, Option<DocumentStamp> stamp,
        HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> owners) {
        (_run, Camera, _window, Extent, _encoder, _light, _rgba, _textures, Stamp, _owners) =
            (run with { Camera = Some(camera) }, camera, window, light.Size, encoder, Atom(light), rgba, textures, stamp, owners);
        _guides = guides.Map(static guide => (guide.Role, guide.Frame, Range: new Lazy<(float Least, float Most)>(() => RangeOf(guide.Frame)))).Strict();
        _planes = textures.ToFrozenDictionary(static row => row.Key, row => row.Value.Reading(encoder.Queue));
        _digests = guides.ToFrozenDictionary(static row => row.Role, static row => TexturePool.Digest(row.Frame));
    }

    public Option<DocumentStamp> Stamp { get; }
    public CameraView Camera { get; }
    public PixelExtent Extent { get; }
    public Seq<RenderChannel> Channels => s_rgba.Cons(_guides.Map<RenderChannel>(static guide => guide.Role.Channel));

    public Option<TextureLease> GuideTexture(GuideRole role) => _textures.TryGetValue(role, out TextureLease? held) ? held.Retain() : None;

    public Fin<FramePrint> Print
        => _run.Document.ToFin(Fault.Of(RhinoReason.Missing, nameof(StackRun.Document))).Map(doc => new FramePrint(this, doc, Camera) { Window = Some(_window) });

    IO<Size> IRenderedFrame.Size => IO.pure(new Size(Extent.Width, Extent.Height));

    IO<FrameChannels> IRenderedFrame.Channels
        => IO.pure(new FrameChannels(Channels.Map(static channel => channel.Id), toHashSet(Channels.Map(static channel => channel.Id)), Some(s_rgba.Id)));

    private Seq<GuideRole> Held => _guides.Map(static guide => guide.Role);

    // --- [OPENING]

    public static IO<GradedFrame> Open(StackRun run, RenderSession session, CameraView camera)
        => from size in session.Frame.Size
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from channels in session.Frame.Channels
           from light in session.Frame.Read(s_rgba.Channel).Map(read => FrameLayers.Framed(read, FrameLayers.Light(run.Working), extent, extent))
           from guides in toSeq(GuideRole.Items).Filter(role => channels.Holds(role.Channel)).MapM(role =>
               session.Frame.Read(role.Channel.Channel).Map(read => (role, FrameLayers.Framed(read, new PixelContent.Values(), extent, extent))))
           from graded in Scopes.Transfer(Made(run, camera, session.DataWindow, light, guides, None), frame =>
               session.Events.Of<RenderWindowEvent.ChannelChanged>().Within(_ => frame.Reread(session.Frame), Delivery.Posted)
                   .Scoped(Some(frame._scope)).Map(_ => frame))
           select graded;

    public static IO<GradedFrame> Read(StackRun run, FilePath layers)
        => from metadata in Rasm.Imaging.Files.ImageFile.Metadata(layers)
           from kept in IO.lift((run.Camera.Map(static camera => Fin.Succ(camera)).IfNone(() => Field<CameraView>(metadata, nameof(CameraView), layers)),
                   Field<Seq<GuideRole>>(metadata, nameof(GuideRole), layers),
                   Field<Rectangle>(metadata, nameof(RenderSession.DataWindow), layers))
               .Apply(static (camera, held, window) => (Camera: camera, Held: held, Window: window)).As())
           from stamp in IO.lift(metadata.Fields.Find(nameof(DocumentStamp)).Traverse(static text => Decoded<DocumentStamp>(text)).As())
           from light in Rasm.Imaging.Files.ImageFile.Read(layers, Some(Named(s_rgba)))
           from working in IO.lift(light.Content.Encoding.Map(static encoding => encoding.Gamut).ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(StackRun.Working)))))
           from guides in kept.Held.MapM(role => Rasm.Imaging.Files.ImageFile.Read(layers, Some(Named(role.Channel))).Map(frame => (role, frame)))
           from graded in Made(run with { Working = working }, kept.Camera, kept.Window, light, guides, stamp)
           select graded;

    private static IO<GradedFrame> Made(StackRun run, CameraView camera, Rectangle window, PixelFrame light, Seq<(GuideRole Role, PixelFrame Frame)> guides,
        Option<DocumentStamp> stamp, Option<HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>>> owners = default)
        => from valid in IO.lift(Fault.Unless(guides.ForAll(row => row.Frame.Size.Equals(light.Size)) && guides.Map(static row => row.Role).Distinct().Count == guides.Count,
               RhinoReason.Mismatched, light.Size))
           from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(RhinoReason.Missing, nameof(MTLDevice.SystemDefault))))
           from encoder in PassEncoder.For(device)
           from identities in owners.Map(static held => IO.pure(held)).IfNone(() => IO.lift(() => run.Document.Map(Owners).IfNone(static () =>
               HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>>())).OnMainThread)
           from graded in Scopes.Transfer(IO.lift(() => encoder.Textures.Leased(light)), rgba =>
               Scopes.Transfer(guides.Map(guide => IO.lift(() => encoder.Textures.Leased(guide.Frame))))
                   .Map(textures => new GradedFrame(run, camera, window, encoder, light, rgba, guides,
                       guides.Zip(textures).ToFrozenDictionary(static pair => pair.First.Role, static pair => pair.Second), stamp, identities)))
           select graded;

    private static HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> Owners(RhinoDoc doc) {
        Seq<Rhino.DocObjects.RhinoObject> objects = FrameLayers.Objects(doc);
        return toHashMap(Seq(RenderWindow.StandardChannels.ObjectIds, RenderWindow.StandardChannels.MaterialIds)
            .Bind(channel => FrameLayers.Owners(doc, objects, channel).Map(owner => (Key: (channel, owner.Id), owner.Owner)))
            .GroupBy(static row => row.Key, static row => row.Owner)
            .Select(static matches => (matches.Key, toSeq(matches.Distinct()).Strict())));
    }

    private static (float Least, float Most) RangeOf(PixelFrame frame) {
        float least = float.PositiveInfinity;
        float most = float.NegativeInfinity;
        foreach (Vector4 pixel in MemoryMarshal.Cast<float, Vector4>(frame.Block)) {
            least = float.MinNumber(least, pixel.X);
            most = float.MaxNumber(most, pixel.X);
        }
        return (least, most);
    }

    private IO<T> Serialized<T>(IO<T> work)
        => (from scope in IO.env
            from token in use(() => CancellationTokenSource.CreateLinkedTokenSource(scope.Token, _scope.Token))
            from entered in Scopes.Acquired(IO.liftAsync(() => _gate.EnterAsync(token.Token)))
            from result in work
            select result).Bracket();

    private IO<Unit> Reread(RenderFrame frame)
        => Serialized(from read in frame.Read(s_rgba.Channel)
                      let light = FrameLayers.Framed(read, FrameLayers.Light(_run.Working), Extent, Extent)
                      from written in IO.lift(() => TexturePool.Written(_rgba.Texture, light))
                      from replaced in _light.SwapIO(_ => light)
                      from cleared in IO.lift(() => Interlocked.Exchange(ref _proxy, null)?.Dispose())
                      select unit);

    // --- [PICTURES]

    public IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Run(
        EffectChain stack, PixelExtent size, Seq<PixelPass.Measured> measurements = default,
        MTLPixelFormat format = MTLPixelFormat.RGBA16Float, Option<Rectangle> crop = default)
        => Targeted(Pictured(stack, crop.IsSome ? Extent : size), size, measurements, format, crop);

    public IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Run(
        Func<PixelPass, EffectContext, PixelPass> build, EffectChain stack, PixelExtent size, Seq<PixelPass.Measured> measurements = default,
        MTLPixelFormat format = MTLPixelFormat.RGBA16Float)
        => Targeted((_run with { Stack = stack }).Graph(Extent, size, Held, ForegroundMask.Read(_light.Value))
            .Map(graph => build(graph.Root, graph.Context)), size, measurements, format, None);

    public IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Run(
        EffectChain stack, PixelExtent size, FrameKey key, Option<FramePicture> under, Seq<PixelPass.Measured> measurements = default,
        MTLPixelFormat format = MTLPixelFormat.RGBA32Float, Option<Rectangle> crop = default)
        => Targeted(Compared(stack, crop.IsSome ? Extent : size, key, under), size, measurements, format, crop);

    private IO<PixelPass> Compared(EffectChain stack, PixelExtent size, FrameKey key, Option<FramePicture> under)
        => from root in Pictured(stack, size)
           from mask in IO.lift(key switch {
               FrameKey.Light { Stops: var stops } => new Mask(
                   MaskOperation.Multiply,
                   new MaskKey.Luminance(_run.Working, new LevelRange(Metering.MiddleGray * float.Exp2(stops), float.PositiveInfinity)),
                   Some(StackRun.Scaled(new PixelPass.Frame(), Extent, size, Sampling.Lanczos)), Inverted: false),
               FrameKey.Distance { Within: var within } => Held.Find(static role => role == GuideRole.Depth).ToFin(Fault.Of(RhinoReason.Missing, GuideRole.Depth)).Map(role => new Mask(
                   MaskOperation.Multiply,
                   new MaskKey.Luminance(_run.Working, new LevelRange(0f, (float)within.Meters)),
                   Some(StackRun.Scaled(role.Measured(new PixelPass.Guide(role), Extent, Some((float)LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters))), Extent, size, StackRun.Sampled(role))),
                   Inverted: false)),
               FrameKey.Line { Across: var across } => new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some<PixelPass>(Halved(across, size)), Inverted: false),
           })
           from backdrop in under.Traverse(picture => Pictured(picture, size)).As()
           select backdrop.Match<PixelPass>(
               Some: held => BlendingMode.Normal.Composite(held, root, 1f, [mask]),
               None: () => BlendingMode.Normal.Composite(root, root, 1f, [mask], AlphaComposition.DestIn));

    public IO<TextureLease> Shown(RenderChannel channel, PixelExtent size, MTLPixelFormat format = MTLPixelFormat.RGBA16Float)
        => Targeted(Pictured(channel, size), size, [], format, None).Map(static run => run.Picture);

    public IO<PixelFrame> Rendered(StackRun run)
        => from light in _light.ValueIO
           from graph in (run with { Working = _run.Working, Camera = run.Camera || Some(Camera) }).Graph(Extent, Extent, Held, ForegroundMask.Read(light))
           from pixels in PassEncoder.Rendered(graph.Root, new FramePixels(Extent) { Frame = light, Guides = toHashMap(_guides.Map(static guide => (guide.Role, guide.Frame))) })
           select pixels;

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => IO.lift(() =>
            from frame in channel switch {
                RenderWindow.StandardChannels.RGBA => _light.Value,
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
           from fits in IO.lift(Fault.Unless(size == region.Size || size == new Size(Extent.Width, Extent.Height), RhinoReason.Mismatched, (size, region)))
           let source = Conversions.Present(size != region.Size, region)
           from channels in patch.Channels
           from complete in IO.lift(Fault.Unless(channels.Holds(s_rgba) && Held.ForAll(role => channels.Holds(role.Channel)),
               RhinoReason.Missing, Channels.Filter(channel => !channels.Holds(channel))))
           from extent in IO.lift(PixelExtent.Validated(region.Width, region.Height))
           let mask = feather == 0 ? Option<Mask>.None : Some(Feathered(extent, feather))
           from light in patch.Read(s_rgba.Channel, source)
           from blended in Spliced(_light.Value, light, region, extent, mask)
           from planes in _guides.MapM(guide => patch.Read(guide.Role.Channel.Channel, source)
               .Bind(read => Spliced(guide.Frame, read, region, extent, guide.Role == GuideRole.Albedo ? mask : None))
               .Map(frame => (guide.Role, frame)))
           from result in Made(_run, Camera, _window, blended, planes, stamp)
           select result;

    private static Mask Feathered(PixelExtent size, int feather) {
        float[] weights = Enumerable.Range(0, int.Min(feather, size.ShortSide / 2) + 1)
            .Select(distance => 0.5f * (1f - float.CosPi((float)distance / feather))).ToArray();
        PixelFrame matte = new(default, size, size, new PixelContent.Values(), pixels => {
            Span2D<Vector4> plane = MemoryMarshal.Cast<float, Vector4>(pixels).AsSpan2D(size.Height, size.Width);
            for (int row = 0; row < plane.Height; ++row) {
                Span<Vector4> line = plane.GetRowSpan(row);
                int inset = int.Min(feather, int.Min(row, plane.Height - row - 1));
                int edge = int.Min(inset, line.Length / 2);
                line[edge..(line.Length - edge)].Fill(new Vector4(weights[edge]));
                for (int column = 0; column < edge; ++column)
                    line[column] = line[^(column + 1)] = new Vector4(weights[column]);
            }
        });
        return new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some(PixelPass.Of(matte)), Inverted: false);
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

    public IO<GradedFrame> Proxy(int longSide)
        => Serialized(from bound in IO.lift(PixelExtent.Validated(longSide, longSide))
                      let size = Extent.Fitted(bound)
                      from held in IO.lift(() => Optional(_proxy).Filter(frame => frame._disposed == 0 && frame.Extent.Equals(size)))
                      from result in held.Map(static held => IO.pure(held)).IfNone(() => Reduced(size).Map(next => {
                          Interlocked.Exchange(ref _proxy, next)?.Dispose();
                          return next;
                      }))
                      select result);

    private IO<GradedFrame> Reduced(PixelExtent size)
        => from light in Scaled(_light.Value, size, Sampling.Lanczos)
           from planes in _guides.MapM(guide => Scaled(guide.Frame, size, StackRun.Sampled(guide.Role)).Map(frame => (guide.Role, frame)))
           let low = size.Point(new Vector2(_window.Left, _window.Top) / new Vector2(Extent.Width, Extent.Height))
           let high = size.Point(new Vector2(_window.Right, _window.Bottom) / new Vector2(Extent.Width, Extent.Height))
           let window = Rectangle.FromLTRB((int)float.Round(low.X), (int)float.Round(low.Y), (int)float.Round(high.X), (int)float.Round(high.Y))
           from reduced in Made(_run, Camera, window, light, planes, Stamp, Some(_owners))
           select reduced;

    private static IO<PixelFrame> Scaled(PixelFrame frame, PixelExtent size, Sampling sampling)
        => frame.Size.Equals(size) ? IO.pure(frame) : PassEncoder.Rendered(StackRun.Scaled(PixelPass.Of(frame), frame.Size, size, sampling), size);

    public IO<Unit> Keep(TimeProvider clock, FilePath layers, int longSide, Option<DocumentStamp> stamp = default)
        => from frame in Proxy(longSide)
           from software in IO.lift(static () => Session.PlugIn.Map(static plugIn => plugIn.Name))
           from density in _run.Document.Map(static doc => RenderSettingsSource.Read(doc, static scope => IO.lift(() => scope.Settings.ImageDpi)))
               .IfNone(static () => use(static () => new RenderSettings()).Map(static settings => settings.ImageDpi).Bracket())
           from fields in IO.lift((Field(Camera), Field(Held), Field(frame._window))
               .Apply(static (camera, held, window) => Map((nameof(CameraView), camera), (nameof(GuideRole), held), (nameof(RenderSession.DataWindow), window))).As())
           from stored in IO.lift((stamp || Stamp).Traverse(static value => Field(value)).As())
           let metadata = new FileMetadata(software, clock.GetUtcNow(), density, stored.Fold(fields, static (entries, value) => entries.Add(nameof(DocumentStamp), value)))
           let planes = frame._guides.Map(static guide => new ExrLayer<PixelFrame>(Named(guide.Role.Channel), guide.Frame, ExrChannels.Rgba))
           let file = new Imaging.Files.ImageFile.Exr(new ExrLayer<PixelFrame>(Named(s_rgba), frame._light.Value, ExrChannels.Rgba).Cons(planes), OutputDepth.Float32, ExrCompression.Zip, Multipart: false)
           from written in FilePublication.Write(layers, stream => file.Write(metadata, stream))
           select unit;

    // --- [SAMPLES]

    public Option<FrameSample> At(UnitPoint point) {
        if (Volatile.Read(ref _disposed) != 0) return None;

        Seq<Guid> Candidates(GuideRole role)
            => Guided(role, point).Bind(texel => _owners.Find((role.Channel.Channel, ushort.CreateSaturating(texel.X))))
                .IfNone(static () => Seq<Guid>());

        Seq<Guid> objects = Candidates(GuideRole.ObjectId);
        Seq<Guid> materials = Candidates(GuideRole.MaterialId);
        Option<Guid> item = objects.Count == 1 ? objects.Head : None;
        Option<Guid> material = materials.Count == 1 ? materials.Head : None;
        Option<(Guid Object, Option<Guid> Material)> picked = item.IsSome && material.IsSome
            ? None
            : _run.Document.Bind(doc => Session.Run(Picked(doc, point, objects, materials)).ToOption().Bind(identity));
        return Some(Sample(Texel(_light.Value, point), point, item || picked.Map(static hit => hit.Object), material || picked.Bind(static hit => hit.Material)));
    }

    private IO<Option<(Guid Object, Option<Guid> Material)>> Picked(RhinoDoc doc, UnitPoint point, Seq<Guid> objects, Seq<Guid> materials)
        => (from tolerances in Tolerances.Read(doc)
            let target = new ViewportTarget.Active()
            from live in new CameraSource.Port(target).Read(doc)
            let client = new System.Drawing.Point(int.Min(live.Pixels.Width - 1, (int)(point.Vector.X * live.Pixels.Width)),
                int.Min(live.Pixels.Height - 1, (int)(point.Vector.Y * live.Pixels.Height)))
            from hits in Camera.Pose.Matches(live.Pose, tolerances)
                && double.Abs(Camera.Window.Left - live.Window.Left) <= tolerances.Absolute
                && double.Abs(Camera.Window.Right - live.Window.Right) <= tolerances.Absolute
                && double.Abs(Camera.Window.Top - live.Window.Top) <= tolerances.Absolute
                && double.Abs(Camera.Window.Bottom - live.Window.Bottom) <= tolerances.Absolute
                ? Picks.Find(doc, new PickRequest(new PickRegion.At(client)) {
                    Viewport = target,
                    PickMode = Some(Rhino.Input.Custom.PickMode.Shaded),
                    SubObjectSelectionEnabled = Some(true),
                })
                : IO.pure(Seq<PickCapture>())
            select toSeq(hits.Filter(hit => objects.IsEmpty || objects.Exists(id => id == hit.ObjectId))
                    .OrderBy(hit => hit.SelectionPoint.Map(location => location.DistanceTo(Camera.Pose.Frame.Origin)).IfNone(double.PositiveInfinity)))
                .Head.Bind(hit => Optional(doc.Objects.FindId(hit.ObjectId)).Map(found =>
                    (found.Id, (hit.GeometryComponentIndex.Bind(index => Optional(found.GetRenderMaterial(index))).ToSeq() + FrameLayers.Materials(found))
                        .Map(static paint => paint.Id).Find(id => materials.IsEmpty || materials.Exists(candidate => candidate == id))))))
            .Bracket().OnMainThread;

    private FrameSample Sample(Vector4 light, UnitPoint point, Option<Guid> item, Option<Guid> material)
        => new(
            new Unicolour(_run.Working.Configuration, ColourSpace.RgbLinear, light.X, light.Y, light.Z, light.W),
            Vector3.Dot(_run.Working.Luminance, light.AsVector3()) switch {
                > 0f and var luminance => float.Log2(luminance / Metering.MiddleGray),
                _ => float.NegativeInfinity,
            },
            Guided(GuideRole.Depth, point).Bind(texel => texel.X switch {
                > 0f and < float.PositiveInfinity and var distance => Some(UnitsNet.Length.FromMeters(distance * LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters))),
                _ => None,
            }),
            item,
            material);

    // --- [ENCODING]

    private IO<(TextureLease Picture, HashMap<PixelPass.Measured, MeasuredValue> Measured)> Targeted(
        IO<PixelPass> graph, PixelExtent size, Seq<PixelPass.Measured> measurements, MTLPixelFormat format, Option<Rectangle> crop)
        => Serialized(from root in graph
                      from pass in crop.Match(
                          Some: area => IO.lift(Fault.Unless(RenderRegion.Fits(area, new Size(Extent.Width, Extent.Height)), RhinoReason.OutOfRange, (area, Extent))
                              .Bind(_ => PixelExtent.Validated(area.Width, area.Height))
                              .Map(extent => StackRun.Scaled(new PixelPass.Filtered(root, new ImageFilter.Crop(area)), extent, size, Sampling.Lanczos))),
                          None: () => IO.pure(root))
                      from result in Scopes.Transfer(
                          IO.lift(() => _encoder.Textures.Leased(new TextureShape(size, format, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget))),
                          target => Encoded(pass, target, measurements).Map(measured => (Picture: target, Measured: measured)))
                      select result);

    private IO<HashMap<PixelPass.Measured, MeasuredValue>> Encoded(PixelPass pass, TextureLease target, Seq<PixelPass.Measured> measurements)
        => (from rgba in use(IO.lift(() => _rgba.Retain().ToFin(Errors.Cancelled)))
            from guides in toSeq(_textures.Values).MapM(static lease => use(IO.lift(() => lease.Retain().ToFin(Errors.Cancelled))))
            from buffer in use(_encoder.Encode(pass, new FrameTextures(rgba.Reading(_encoder.Queue), target.Reading(_encoder.Queue), _planes) {
                Content = Some(TexturePool.Digest(_light.Value)),
                GuideContents = _digests,
            }, readings: measurements))
            from completed in PassEncoder.Completed(buffer)
            from measured in IO.lift(() => PassEncoder.Measured(buffer))
            select measured).Bracket();

    // --- [PLANES]

    private IO<PixelPass> Pictured(FramePicture picture, PixelExtent size)
        => picture switch {
            EffectChain stack => (_run with { Stack = stack }).Graph(Extent, size, Held, ForegroundMask.Read(_light.Value)).Map(static graph => graph.Root),
            GradedFrame prior => IO.lift(() => StackRun.Scaled(PixelPass.Of(prior._light.Value), prior.Extent, size, Sampling.Lanczos)),
            RenderChannel channel => IO.lift(Plane(channel)).Map(source => StackRun.Scaled(source.Pass, Extent, size, source.Sampling)),
        };

    private static PixelPass.Generated Halved(UnitLine line, PixelExtent size) {
        Vector2 start = DistanceField.Point(size, line.From);
        Vector2 along = DistanceField.Point(size, line.To) - start;
        Matrix3x2 frame = FieldPlacement.Default.Frame(size);
        return new PixelPass.Generated(size, new ProceduralField.ShapeLayer(
            new PixelPass.Generated(size, new ProceduralField.Distance(DistanceField.HalfPlane(size, start, UnitsNet.Angle.FromRadians(double.Atan2(-along.X, along.Y))), frame)),
            frame, s_matte, Some(s_matte), ColorEncoding.Srgb, 1f / size.ShortSide, 0f, 0f, 0f, Inverted: false, HashSeed.Of(NoiseSequence.Shapes, 0)));
    }

    private Fin<(PixelPass Pass, Sampling Sampling)> Plane(RenderChannel channel)
        => channel == s_rgba
            ? (new PixelPass.Frame(), Sampling.Lanczos)
            : _guides.Find(guide => guide.Role.Channel == channel).ToFin(Fault.Of(RhinoReason.Missing, channel)).Map(guide => (guide.Role == GuideRole.Albedo, guide.Range.Value.Most - guide.Range.Value.Least) switch {
                (false, > 0f) => ((PixelPass)new PixelPass.Point(new PixelPass.Guide(guide.Role), new ColorTransform.Range(Some((guide.Range.Value.Least, 0f)), Some((guide.Range.Value.Most, 1f)))),
                    StackRun.Sampled(guide.Role)),
                _ => (new PixelPass.Guide(guide.Role), StackRun.Sampled(guide.Role)),
            });

    private Option<Vector4> Guided(GuideRole role, UnitPoint point) => _guides.Find(guide => guide.Role == role).Map(guide => Texel(guide.Frame, point));

    private static string Named(RenderChannel.Standard channel) => channel.Channel.ToString();

    private static Fin<string> Field<T>(T value)
        => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Encode(value).Map(static encoded => Encoding.UTF8.GetString(encoded.Bytes.Span));

    private static Fin<T> Field<T>(FileMetadata metadata, string key, FilePath layers)
        => metadata.Fields.Find(key).ToFin(Fault.Of(RhinoReason.Missing, (layers, key)))
            .Bind(static text => Decoded<T>(text));

    private static Fin<T> Decoded<T>(string text)
        => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text)));

    private static Memory2D<float> Copied(PixelFrame frame, Rectangle window) {
        float[] samples = GC.AllocateUninitializedArray<float>(checked(window.Width * window.Height * 4));
        frame.View.Slice(window.Y, window.X, window.Height, window.Width).Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(samples.AsSpan()));
        return new Memory2D<float>(samples, window.Height, window.Width * 4);
    }

    private static Vector4 Texel(PixelFrame frame, UnitPoint point)
        => frame.View.Span[
            int.Clamp((int)(point.Vector.Y * frame.Size.Height), 0, frame.Size.Height - 1),
            int.Clamp((int)(point.Vector.X * frame.Size.Width), 0, frame.Size.Width - 1)];

    // --- [RELEASE]

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        _scope.Source.Cancel();
        Interlocked.Exchange(ref _proxy, null)?.Dispose();
        _gate.Dispose();
        _scope.Dispose();
        toSeq(_textures.Values).Iter(static lease => lease.Dispose());
        _rgba.Dispose();
    }
}
