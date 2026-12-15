using System.Numerics;
using System.Runtime.Versioning;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Foundation;
using Metal;
using Rasm.Data.Files;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FrameSample(Unicolour Color, float Stops, Option<UnitsNet.Length> Distance, Option<Guid> Object, Option<Guid> Material);

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class GradedFrame : IDisposable {

    // --- [STATE]

    private static readonly RenderChannel.Standard s_rgba = new(RenderWindow.StandardChannels.RGBA);

    private readonly StackRun _run;
    private readonly PassEncoder _encoder;
    private readonly IMTLTexture _rgba;
    private readonly Atom<PixelFrame> _light;
    private readonly Seq<(GuideRole Role, PixelFrame Frame, IMTLTexture Texture, (float Least, float Most) Range)> _guides;
    private readonly HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Guid> _owners;
    private readonly Atom<HashMap<Measurement, MeasuredValue>> _measured = Atom(HashMap<Measurement, MeasuredValue>());
    private readonly Atom<HashMap<(PixelExtent Size, Option<Guid> Shown), IMTLTexture>> _targets = Atom(HashMap<(PixelExtent Size, Option<Guid> Shown), IMTLTexture>());
    private readonly Lock _gate = new();
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private CancellationTokenSource _latest = new();

    private GradedFrame(
        StackRun run, CameraView camera, PassEncoder encoder, PixelFrame light, IMTLTexture rgba,
        Seq<(GuideRole Role, PixelFrame Frame, IMTLTexture Texture, (float Least, float Most) Range)> guides) {
        (_run, Camera, Extent, _encoder, _light, _rgba, _guides) = (run, camera, light.Size, encoder, Atom(light), rgba, guides);
        _owners = run.Document.Map(static doc => toHashMap(Seq(RenderWindow.StandardChannels.ObjectIds, RenderWindow.StandardChannels.MaterialIds)
                .Bind(channel => FrameLayers.Owners(doc, channel).Map(owner => (Key: (channel, owner.Id), owner.Owner)))
                .DistinctBy(static row => row.Key)
                .Select(static row => (row.Key, row.Owner))))
            .IfNone(static () => HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Guid>());
    }

    public CameraView Camera { get; }
    public PixelExtent Extent { get; }
    public Seq<RenderChannel> Channels => s_rgba.Cons(_guides.Map<RenderChannel>(static guide => guide.Role.Channel));
    public Atom<Seq<Measurement>> Asked { get; } = Atom(Seq<Measurement>());
    public Source<HashMap<Measurement, MeasuredValue>> Measured => HostEvent.Of(_measured).Source;

    private Seq<GuideRole> Held => _guides.Map(static guide => guide.Role);

    // --- [OPENING]

    public static IO<GradedFrame> Open(StackRun run, RenderFrame frame, CameraView camera)
        => from size in frame.Size
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from channels in frame.Channels
           from light in frame.Read(s_rgba.Channel).Map(read => Framed(read, extent, Light(run.Working)))
           from guides in toSeq(GuideRole.Items).Filter(role => channels.Holds(role.Channel)).MapM(role =>
               from read in frame.Read(role.Channel.Channel)
               from range in frame.Range(role.Channel.Channel)
               select (Role: role, Frame: Framed(read, extent, new PixelContent.Values()), Range: range))
           from graded in Made(run, camera, light, guides)
           from session in frame.SessionId.Bind(static id => id.Traverse(static found => RenderSession.Find(found)).As()).Map(static found => found.Flatten())
           from following in session.Traverse(found => found.Events.Of<RenderWindowEvent>().Within(_ => graded.Reread(frame), Delivery.Posted).Scoped(Some(graded._scope))).As()
           select graded;

    public static IO<GradedFrame> Read(StackRun run, FilePath layers)
        => from camera in IO.lift(run.Camera.ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(StackRun.Camera)))))
           from light in ImageFile.Read(layers, Some(Named(s_rgba)))
           from guides in toSeq(GuideRole.Items).Filter(role => run.Stack.Channels.Exists(channel => channel == role.Channel)).MapM(role =>
               ImageFile.Read(layers, Some(Named(role.Channel))).Map(frame => (Role: role, Frame: frame, Range: Ends(frame))))
           from graded in Made(run, camera, light, guides)
           select graded;

    private static IO<GradedFrame> Made(StackRun run, CameraView camera, PixelFrame light, Seq<(GuideRole Role, PixelFrame Frame, (float Least, float Most) Range)> guides)
        => from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(RhinoReason.Missing, nameof(MTLDevice.SystemDefault))))
           from encoder in PassEncoder.For(device)
           from rgba in IO.lift(() => Uploaded(device, light))
           from textures in IO.lift(() => guides.Traverse(guide => Uploaded(device, guide.Frame).Map(texture => (guide.Role, guide.Frame, Texture: texture, guide.Range))).As())
           select new GradedFrame(run, camera, encoder, light, rgba, textures);

    private IO<Unit> Reread(RenderFrame frame)
        => frame.Read(s_rgba.Channel).Bind(read => IO.lift(() => Framed(read, Extent, Light(_run.Working))).Bind(light => IO.lift(() => {
            _light.Swap(_ => light);
            return Replaced(_rgba, light);
        }).Map(static _ => unit)));

    // --- [PICTURES]

    public IO<IMTLTexture> Run(EffectStack stack, PixelExtent size)
        => Latest((from graph in (_run with { Stack = stack }).Graph(Extent, size, Held)
                   from target in IO.lift(() => Target(size, None))
                   from encoded in Encoded(graph.Root, target)
                   from measured in Measure(target, size, graph.Context.Encoding)
                   select encoded));

    public IO<IMTLTexture> Shown(RenderChannel channel, PixelExtent size)
        => from source in IO.lift(Plane(channel))
           from target in IO.lift(() => Target(size, Some(channel.Id)))
           from encoded in Encoded(StackRun.Scaled(source.Pass, Extent, size, source.Sampling), target)
           select encoded;

    public IO<Unit> Keep(FilePath layers, int longSide)
        => from bound in IO.lift(PixelExtent.Validated(longSide, longSide))
           let fitted = Extent.Fitted(bound)
           from light in PassEncoder.Rendered(StackRun.Scaled(PixelPass.Of(_light.Value), Extent, fitted, Sampling.Lanczos), fitted)
           from planes in _guides.MapM(guide => PassEncoder.Rendered(StackRun.Scaled(PixelPass.Of(guide.Frame), Extent, fitted, StackRun.Sampled(guide.Role)), fitted)
               .Map(frame => new ExrLayer<PixelFrame>(Named(guide.Role.Channel), frame, ExrChannels.Rgba)))
           from created in IO.lift(static () => DateTimeOffset.UtcNow)
           from software in IO.lift(static () => Session.PlugIn.Map(static plugIn => plugIn.Name))
           from density in _run.Document.Map(static doc => RenderSettingsSource.Read(doc, static scope => IO.lift(() => scope.Settings.ImageDpi)))
               .IfNone(static () => use(static () => new RenderSettings()).Map(static settings => settings.ImageDpi).Bracket())
           let metadata = new FileMetadata(software, created, density, Map((nameof(CameraView), JsonSerializer.Serialize(Camera, DictionaryCodec.Info<CameraView>()))))
           let file = new ImageFile.Exr(new ExrLayer<PixelFrame>(Named(s_rgba), light, ExrChannels.Rgba).Cons(planes), OutputDepth.Float32, ExrCompression.Zip, Multipart: false)
           from written in FilePublication.Write(layers, stream => file.Write(metadata, stream))
           select unit;

    public Option<FrameSample> At(UnitPoint point) => Sample(Texel(_light.Value, point), point);

    private FrameSample Sample(Vector4 light, UnitPoint point)
        => new(
            new Unicolour(_run.Working.Configuration, ColourSpace.RgbLinear, light.X, light.Y, light.Z, light.W),
            Vector3.Dot(_run.Working.Luminance, light.AsVector3()) switch {
                > 0f and var luminance => float.Log2(luminance / Metering.MiddleGray),
                _ => float.NegativeInfinity,
            },
            Guided(GuideRole.Depth, point).Bind(texel => texel.X switch {
                > 0f and < float.PositiveInfinity and var distance => Some(UnitsNet.Length.FromMeters(distance * LengthUnit.Scale(Camera.Unit, LengthUnit.Meters))),
                _ => None,
            }),
            Owned(GuideRole.ObjectId, RenderWindow.StandardChannels.ObjectIds, point),
            Owned(GuideRole.MaterialId, RenderWindow.StandardChannels.MaterialIds, point));

    // --- [ENCODING]

    private IO<IMTLTexture> Latest(IO<IMTLTexture> run)
        => (from latest in IO.lift(Superseded)
            from environment in IO.env
            from linked in use(() => CancellationTokenSource.CreateLinkedTokenSource(environment.Token, latest))
            from scope in use(() => EnvIO.New(token: linked.Token))
            from texture in run.Scoped(Some(scope))
            select texture).Bracket();

    private CancellationToken Superseded() {
        CancellationTokenSource fresh = new();
        Interlocked.Exchange(ref _latest, fresh).Cancel();
        return fresh.Token;
    }

    private IO<IMTLTexture> Encoded(PixelPass pass, IMTLTexture target)
        => (from buffer in use(_encoder.Encode(pass, new FrameTextures(_rgba, target, _guides.ToFrozenDictionary(static guide => guide.Role, static guide => guide.Texture))))
            from environment in IO.env
            from live in IO.lift(environment.Token.IsCancellationRequested ? Fin.Fail<Unit>(Errors.Cancelled) : unit)
            from completed in IO.lift(() => Completed(buffer))
            select target).Bracket();

    private IO<Unit> Measure(IMTLTexture target, PixelExtent size, ColorEncoding encoding)
        => from asked in IO.lift(() => Asked.Value)
           from values in asked.IsEmpty
               ? IO.pure(Seq<(Measurement, MeasuredValue)>())
               : IO.lift(() => Downloaded(target, size, encoding)).Bind(frame => asked.MapM(measurement => PassEncoder.Measure(PixelPass.Of(frame), measurement).Map(value => (measurement, value))))
           from published in IO.lift(() => _measured.Swap(_ => toHashMap(values)))
           select unit;

    private IMTLTexture Target(PixelExtent size, Option<Guid> shown) {
        lock (_gate)
            return _targets.Value.Find((size, shown)).IfNone(() => Allocated(size, shown));
    }

    private IMTLTexture Allocated(PixelExtent size, Option<Guid> shown) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA32Float, (nuint)size.Width, (nuint)size.Height, mipmapped: false);
        descriptor.Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget;
        IMTLTexture made = Optional(_encoder.Device.CreateTexture(descriptor)).ToFin(Fault.Of(RhinoReason.Declined, size)).ThrowIfFail();
        _targets.Swap(held => held.Add((size, shown), made));
        return made;
    }

    // --- [PLANES]

    private Fin<(PixelPass Pass, Sampling Sampling)> Plane(RenderChannel channel)
        => channel == s_rgba
            ? (new PixelPass.Frame(), Sampling.Lanczos)
            : _guides.Find(guide => guide.Role.Channel == channel).ToFin(Fault.Of(RhinoReason.Missing, channel)).Map(guide => (guide.Role == GuideRole.Albedo, guide.Range.Most - guide.Range.Least) switch {
                (false, > 0f) => ((PixelPass)new PixelPass.Point(new PixelPass.Guide(guide.Role), new ColorTransform.Range(Some((guide.Range.Least, 0f)), Some((guide.Range.Most, 1f)))),
                    StackRun.Sampled(guide.Role)),
                _ => (new PixelPass.Guide(guide.Role), StackRun.Sampled(guide.Role)),
            });

    private Option<Vector4> Guided(GuideRole role, UnitPoint point) => _guides.Find(guide => guide.Role == role).Map(guide => Texel(guide.Frame, point));

    private Option<Guid> Owned(GuideRole role, RenderWindow.StandardChannels channel, UnitPoint point)
        => Guided(role, point).Bind(texel => _owners.Find((channel, ushort.CreateSaturating(texel.X))));

    private static string Named(RenderChannel.Standard channel) => channel.Channel.ToString();

    private static PixelContent Light(Gamut working) => new PixelContent.Colors(AlphaConvention.Associated, new ColorEncoding(working, new Transfer.Linear()));

    private static PixelFrame Framed(Memory2D<float> read, PixelExtent extent, PixelContent content) => new(default, extent, extent, content, block => read.Span.CopyTo(block));

    private static Vector4 Texel(PixelFrame frame, UnitPoint point)
        => frame.View.Span[
            int.Clamp((int)(point.Vector.Y * frame.Size.Height), 0, frame.Size.Height - 1),
            int.Clamp((int)(point.Vector.X * frame.Size.Width), 0, frame.Size.Width - 1)];

    private static (float Least, float Most) Ends(PixelFrame frame)
        => frame.View.Span.ToArray().Cast<Vector4>().Aggregate((Least: float.PositiveInfinity, Most: float.NegativeInfinity),
            static (ends, texel) => (float.Min(ends.Least, texel.X), float.Max(ends.Most, texel.X)));

    // --- [TEXTURES]

    private static Fin<IMTLTexture> Uploaded(IMTLDevice device, PixelFrame frame) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA32Float, (nuint)frame.Size.Width, (nuint)frame.Size.Height, mipmapped: false);
        descriptor.Usage = MTLTextureUsage.ShaderRead;
        return Optional(device.CreateTexture(descriptor)).ToFin(Fault.Of(RhinoReason.Declined, frame.Size)).Map(texture => Replaced(texture, frame));
    }

    private static unsafe IMTLTexture Replaced(IMTLTexture texture, PixelFrame frame) {
        fixed (float* first = frame.Block)
            texture.ReplaceRegion(new MTLRegion(new MTLOrigin(0, 0, 0), new MTLSize(frame.Size.Width, frame.Size.Height, 1)), 0, (nint)first, (nuint)(frame.Size.Width * 4 * sizeof(float)));
        return texture;
    }

    private static unsafe PixelFrame Downloaded(IMTLTexture texture, PixelExtent size, ColorEncoding encoding)
        => new(default, size, size, new PixelContent.Colors(AlphaConvention.Associated, encoding), block => {
            fixed (float* first = block)
                texture.GetBytes((nint)first, (nuint)(size.Width * 4 * sizeof(float)), new MTLRegion(new MTLOrigin(0, 0, 0), new MTLSize(size.Width, size.Height, 1)), 0);
        });

    private static Fin<Unit> Completed(IMTLCommandBuffer buffer) {
        buffer.Commit();
        buffer.WaitUntilCompleted();
        return buffer.Status is MTLCommandBufferStatus.Completed
            ? unit
            : Fault.Of(RhinoReason.Unfinished, (typeof(GradedFrame), buffer.Status), inner: Optional(buffer.Error).Map(static error => Error.New(new NSErrorException(error))));
    }

    // --- [RELEASE]

    public void Dispose() {
        _latest.Cancel();
        _scope.Dispose();
        _targets.Value.Values.Iter(static texture => texture.Dispose());
        _guides.Iter(static guide => guide.Texture.Dispose());
        _rgba.Dispose();
    }
}
