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
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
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
using Rasm.RhinoCommon.Widgets;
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

public union FramePicture(EffectChain, RenderChannel);

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class GradedFrame : IDisposable, IRenderedFrame {

    // --- [STATE]

    private static readonly RenderChannel.Standard s_rgba = new(RenderWindow.StandardChannels.RGBA);
    private static readonly Unicolour s_matte = new(ColourSpace.Rgb, 1d, 1d, 1d);

    private readonly StackRun _run;
    private readonly PassEncoder _encoder;
    private readonly IMTLTexture _rgba;
    private readonly Rectangle _window;
    private readonly Atom<PixelFrame> _light;
    private readonly Seq<(GuideRole Role, PixelFrame Frame, IMTLTexture Texture, (float Least, float Most) Range)> _guides;
    private readonly HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Guid> _owners;
    private readonly Atom<HashMap<Measurement, MeasuredValue>> _measured = Atom(HashMap<Measurement, MeasuredValue>());
    private readonly Atom<HashMap<(PixelExtent Size, Option<Guid> Shown), IMTLTexture>> _targets = Atom(HashMap<(PixelExtent Size, Option<Guid> Shown), IMTLTexture>());
    private readonly Atom<HashMap<(PixelExtent Size, Option<Guid> Shown), CancellationTokenSource>> _runs = Atom(HashMap<(PixelExtent Size, Option<Guid> Shown), CancellationTokenSource>());
    private readonly Lock _gate = new();
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);

    private GradedFrame(
        StackRun run, CameraView camera, Rectangle window, PassEncoder encoder, PixelFrame light, IMTLTexture rgba,
        Seq<(GuideRole Role, PixelFrame Frame, IMTLTexture Texture, (float Least, float Most) Range)> guides) {
        (_run, Camera, _window, Extent, _encoder, _light, _rgba, _guides) = (run, camera, window, light.Size, encoder, Atom(light), rgba, guides);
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

    public Fin<FramePrint> Print => _run.Document.ToFin(Fault.Of(RhinoReason.Missing, nameof(StackRun.Document))).Map(doc => new FramePrint(this, doc, Camera) { Window = Some(_window) });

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
               from read in session.Frame.Read(role.Channel.Channel)
               from range in session.Frame.Range(role.Channel.Channel)
               select (Role: role, Frame: FrameLayers.Framed(read, new PixelContent.Values(), extent, extent), Range: range))
           from graded in Made(run, camera, session.DataWindow, light, guides)
           from following in session.Events.Of<RenderWindowEvent>().Within(_ => graded.Reread(session.Frame), Delivery.Posted).Scoped(Some(graded._scope))
           select graded;

    public static IO<GradedFrame> Read(StackRun run, FilePath layers)
        => from metadata in ImageFile.Metadata(layers)
           from kept in IO.lift((run.Camera.Map(static camera => Fin.Succ(camera)).IfNone(() => Field<CameraView>(metadata, nameof(CameraView), layers)),
                   Field<Seq<GuideRole>>(metadata, nameof(GuideRole), layers),
                   Field<Rectangle>(metadata, nameof(RenderSession.DataWindow), layers))
               .Apply(static (camera, held, window) => (Camera: camera, Held: held, Window: window))
               .As())
           from light in ImageFile.Read(layers, Some(Named(s_rgba)))
           from working in IO.lift(light.Content.Encoding.Map(static encoding => encoding.Gamut).ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(StackRun.Working)))))
           from guides in kept.Held.MapM(role => ImageFile.Read(layers, Some(Named(role.Channel))).Map(frame => (Role: role, Frame: frame, Range: Ends(frame))))
           from graded in Made(run with { Working = working }, kept.Camera, kept.Window, light, guides)
           select graded;

    private static IO<GradedFrame> Made(
        StackRun run, CameraView camera, Rectangle window, PixelFrame light, Seq<(GuideRole Role, PixelFrame Frame, (float Least, float Most) Range)> guides)
        => from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(RhinoReason.Missing, nameof(MTLDevice.SystemDefault))))
           from encoder in PassEncoder.For(device)
           from rgba in IO.lift(() => Uploaded(device, light))
           from textures in IO.lift(() => guides.Traverse(guide => Uploaded(device, guide.Frame).Map(texture => (guide.Role, guide.Frame, Texture: texture, guide.Range))).As())
           select new GradedFrame(run, camera, window, encoder, light, rgba, textures);

    private IO<Unit> Reread(RenderFrame frame)
        => frame.Read(s_rgba.Channel).Map(read => FrameLayers.Framed(read, FrameLayers.Light(_run.Working), Extent, Extent)).Bind(light => IO.lift(() => {
            _light.Swap(_ => light);
            return Replaced(_rgba, light);
        }).Map(static _ => unit));

    // --- [PICTURES]

    public IO<PictureTexture> Run(EffectChain stack, PixelExtent size)
        => Latest(size, None, target =>
            from root in Pictured(stack, size)
            from asked in IO.lift(() => Asked.Value)
            from measured in Encoded(root, target, asked)
            from published in IO.lift(() => _measured.Swap(_ => measured))
            select unit);

    public IO<PictureTexture> Run(EffectChain stack, PixelExtent size, FrameKey key, Option<FramePicture> under)
        => Latest(size, None, target =>
            from root in Pictured(stack, size)
            from mask in IO.lift(Masked(key, size))
            from backdrop in under.Traverse(picture => Pictured(picture, size)).As()
            from encoded in Encoded(
                backdrop.Match(
                    Some: held => BlendingMode.Normal.Composite(held, root, 1f, [mask]),
                    None: () => BlendingMode.Normal.Composite(root, root, 1f, [mask], AlphaComposition.DestIn)),
                target,
                [])
            select unit);

    public IO<PictureTexture> Shown(RenderChannel channel, PixelExtent size)
        => Latest(size, Some(channel.Id), target => Pictured(channel, size).Bind(pass => Encoded(pass, target, [])).Map(static _ => unit));

    public IO<PixelFrame> Rendered(StackRun run)
        => from graph in (run with { Working = _run.Working, Camera = run.Camera || Some(Camera) }).Graph(Extent, Extent, Held)
           from rendered in PassEncoder.Rendered(graph.Root, new FramePixels(Extent) { Frame = _light.Value, Guides = toHashMap(_guides.Map(static guide => (guide.Role, guide.Frame))) })
           select rendered;

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => IO.lift(() =>
            from frame in channel switch {
                RenderWindow.StandardChannels.RGBA => Fin.Succ(_light.Value),
                var other => _guides.Find(guide => guide.Role.Channel.Channel == other).Map(static guide => guide.Frame).ToFin(Fault.Of(RhinoReason.Missing, other)),
            }
            select Copied(frame, region.IfNone(() => new Rectangle(0, 0, Extent.Width, Extent.Height))));

    public IO<Unit> Write(FrameSave save, FilePath path)
        => save switch {
            FrameSave.Encoded encoded => encoded.Written(this, path),
            FrameSave.Image or FrameSave.Frame => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (save, path))),
        };

    public IO<Unit> Keep(FilePath layers, int longSide)
        => from bound in IO.lift(PixelExtent.Validated(longSide, longSide))
           let fitted = Extent.Fitted(bound)
           let low = fitted.Point(new Vector2(_window.Left, _window.Top) / new Vector2(Extent.Width, Extent.Height))
           let high = fitted.Point(new Vector2(_window.Right, _window.Bottom) / new Vector2(Extent.Width, Extent.Height))
           from light in PassEncoder.Rendered(StackRun.Scaled(PixelPass.Of(_light.Value), Extent, fitted, Sampling.Lanczos), fitted)
           from planes in _guides.MapM(guide => PassEncoder.Rendered(StackRun.Scaled(PixelPass.Of(guide.Frame), Extent, fitted, StackRun.Sampled(guide.Role)), fitted)
               .Map(frame => new ExrLayer<PixelFrame>(Named(guide.Role.Channel), frame, ExrChannels.Rgba)))
           from created in IO.lift(static () => DateTimeOffset.UtcNow)
           from software in IO.lift(static () => Session.PlugIn.Map(static plugIn => plugIn.Name))
           from density in _run.Document.Map(static doc => RenderSettingsSource.Read(doc, static scope => IO.lift(() => scope.Settings.ImageDpi)))
               .IfNone(static () => use(static () => new RenderSettings()).Map(static settings => settings.ImageDpi).Bracket())
           from fields in IO.lift((Field(Camera), Field(Held), Field(Rectangle.FromLTRB((int)float.Round(low.X), (int)float.Round(low.Y), (int)float.Round(high.X), (int)float.Round(high.Y))))
               .Apply(static (camera, held, window) => Map((nameof(CameraView), camera), (nameof(GuideRole), held), (nameof(RenderSession.DataWindow), window)))
               .As())
           let metadata = new FileMetadata(software, created, density, fields)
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

    private IO<PictureTexture> Latest(PixelExtent size, Option<Guid> shown, Func<IMTLTexture, IO<Unit>> encode)
        => (from environment in IO.env
            from running in use(() => Superseding((size, shown), CancellationTokenSource.CreateLinkedTokenSource(environment.Token)), running => Released((size, shown), running))
            from scope in use(() => EnvIO.New(token: running.Token))
            from target in IO.lift(() => Target(size, shown))
            from encoded in encode(target).Scoped(Some(scope))
            select (PictureTexture)new PictureTexture.Borrowed(target)).Bracket();

    private CancellationTokenSource Superseding((PixelExtent Size, Option<Guid> Shown) key, CancellationTokenSource running) {
        lock (_gate) {
            _runs.Value.Find(key).Iter(static older => older.Cancel());
            _runs.Swap(held => held.AddOrUpdate(key, running));
        }
        return running;
    }

    private void Released((PixelExtent Size, Option<Guid> Shown) key, CancellationTokenSource running) {
        lock (_gate) {
            _runs.Swap(held => held.Find(key).Exists(current => ReferenceEquals(current, running)) switch {
                true => held.Remove(key),
                false => held,
            });
            running.Dispose();
        }
    }

    private IO<HashMap<Measurement, MeasuredValue>> Encoded(PixelPass pass, IMTLTexture target, Seq<Measurement> asked)
        => (from buffer in use(_encoder.Encode(
                pass, new FrameTextures(_rgba, target, _guides.ToFrozenDictionary(static guide => guide.Role, static guide => guide.Texture)), measurements: asked))
            from environment in IO.env
            from live in IO.lift(environment.Token.IsCancellationRequested ? Fin.Fail<Unit>(Errors.Cancelled) : unit)
            from completed in IO.lift(() => StackRun.Completed(buffer, typeof(GradedFrame)))
            from measured in IO.lift(() => PassEncoder.Measured(buffer))
            select measured).Bracket();

    private Fin<IMTLTexture> Target(PixelExtent size, Option<Guid> shown) {
        lock (_gate)
            return _targets.Value.Find((size, shown)).Map(static held => Fin.Succ(held)).IfNone(() => Allocated(size, shown));
    }

    private Fin<IMTLTexture> Allocated(PixelExtent size, Option<Guid> shown) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA32Float, (nuint)size.Width, (nuint)size.Height, mipmapped: false);
        descriptor.Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget;
        return Optional(_encoder.Device.CreateTexture(descriptor)).ToFin(Fault.Of(RhinoReason.Declined, size)).Map(made => _targets.Swap(held => held.Add((size, shown), made))[(size, shown)]);
    }

    // --- [PLANES]

    private IO<PixelPass> Pictured(FramePicture picture, PixelExtent size)
        => picture switch {
            EffectChain stack => (_run with { Stack = stack }).Graph(Extent, size, Held).Map(static graph => graph.Root),
            RenderChannel channel => IO.lift(Plane(channel)).Map(source => StackRun.Scaled(source.Pass, Extent, size, source.Sampling)),
        };

    private Fin<Mask> Masked(FrameKey key, PixelExtent size)
        => key switch {
            FrameKey.Light { Stops: var stops } => Fin.Succ(new Mask(
                MaskOperation.Multiply,
                new MaskKey.Luminance(_run.Working, new LevelRange(Metering.MiddleGray * float.Exp2(stops), float.PositiveInfinity)),
                Some(StackRun.Scaled(new PixelPass.Frame(), Extent, size, Sampling.Lanczos)),
                Inverted: false)),
            FrameKey.Distance { Within: var within } => Held.Find(static role => role == GuideRole.Depth).ToFin(Fault.Of(RhinoReason.Missing, GuideRole.Depth)).Map(role => new Mask(
                MaskOperation.Multiply,
                new MaskKey.Luminance(_run.Working, new LevelRange(0f, (float)within.Meters)),
                Some(StackRun.Scaled(role.Measured(new PixelPass.Guide(role), Extent, Some((float)LengthUnit.Scale(Camera.Unit, LengthUnit.Meters))), Extent, size, StackRun.Sampled(role))),
                Inverted: false)),
            FrameKey.Line { Across: var across } => Fin.Succ(new Mask(MaskOperation.Multiply, new MaskKey.Alpha(), Some(Halved(across, size)), Inverted: false)),
        };

    private static PixelPass Halved(UnitLine line, PixelExtent size) {
        Vector2 scale = new Vector2(size.Width, -size.Height) / size.ShortSide;
        Vector2 along = (line.To.Vector - line.From.Vector) * scale;
        float angle = float.Atan2(along.Y, along.X);
        float reach = (float)(size.Width + size.Height) / size.ShortSide;
        Vector2 center = ((((line.From.Vector + line.To.Vector) / 2f) - UnitPoint.Center.Vector) * scale) + (new Vector2(-float.Sin(angle), float.Cos(angle)) * reach);
        Matrix3x2 frame = FieldPlacement.Default.Frame(size);
        return new PixelPass.Generated(size, new ProceduralField.ShapeLayer(
            new PixelPass.Generated(size, new ProceduralField.Distance(new DistanceField.Placed(new DistanceField.Box(new Vector2(reach), 0f), center, UnitsNet.Angle.FromRadians(angle)), frame)),
            frame, s_matte, Some(s_matte), ColorEncoding.Srgb, 1f / size.ShortSide, 0f, 0f, 0f, Inverted: false, HashSeed.Of(NoiseSequence.Shapes, 0)));
    }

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

    private static Fin<string> Field<T>(T value) => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Encode(value).Map(static encoded => Encoding.UTF8.GetString(encoded.Bytes.Span));

    private static Fin<T> Field<T>(FileMetadata metadata, string key, FilePath layers)
        => metadata.Fields.Find(key).ToFin(Fault.Of(RhinoReason.Missing, (layers, key)))
            .Bind(static text => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text))));

    private static Memory2D<float> Copied(PixelFrame frame, Rectangle window) {
        float[] samples = GC.AllocateUninitializedArray<float>(checked(window.Width * window.Height * 4));
        frame.View.Slice(window.Y, window.X, window.Height, window.Width).Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(samples.AsSpan()));
        return samples.AsMemory2D(window.Height, window.Width * 4);
    }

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

    // --- [RELEASE]

    public void Dispose() {
        lock (_gate)
            _runs.Value.Values.Iter(static running => running.Cancel());
        _scope.Dispose();
        _targets.Value.Values.Iter(static texture => texture.Dispose());
        _guides.Iter(static guide => guide.Texture.Dispose());
        _rgba.Dispose();
    }
}
