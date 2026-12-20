using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Warping;
using Rasm.Metal;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Editing.Values;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record FrameSource(PixelFrame Light, Seq<(GuideRole Role, PixelFrame Frame)> Guides, Rectangle Window,
    HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> Owners = default) {

    // --- [PLANES]

    internal UInt128 Digest => TexturePool.Digest(Light);
    internal Seq<GuideRole> Roles => Guides.Map(static guide => guide.Role);
    internal HashMap<GuideRole, PixelFrame> Planes { get; } = toHashMap(Guides);
    internal Seq<RenderOwnerId> CapturedOwnerIds => toSeq(Owners.AsIterable()).Map(static row => new RenderOwnerId(row.Key.Channel, row.Key.Id, row.Value));
    internal Seq<RenderChannel> Channels => RenderChannel.Rgba.Cons(Roles.Map<RenderChannel>(static role => role.Channel));

    internal FrameChannels Available {
        get {
            Seq<Guid> channels = Channels.Map(static channel => channel.Id).Strict();
            return new FrameChannels(channels, toHashSet(channels), Some(RenderChannel.Rgba.Id));
        }
    }

    internal FramePixels Pixels(PixelExtent target) => new(target) { Frame = Light, Guides = Planes };

    internal static IO<FrameSource> Capture(IRenderedFrame frame, Gamut working, Seq<GuideRole> requested, Option<Rectangle> window = default, Option<RhinoDoc> document = default)
        => (frame is RenderFrame live ? live.Capture(FrameLayers.Light(working), requested, window) :
            from size in frame.Size
            from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
            from channels in frame.Channels
            from light in frame.Read(RenderChannel.Rgba.Channel).Map(read => FrameLayers.Framed(read, FrameLayers.Light(working), extent, extent))
            from guides in requested.Filter(role => channels.Holds(role.Channel)).MapM(role =>
                frame.Read(role.Channel.Channel).Map(read => (role, FrameLayers.Framed(read, new PixelContent.Values(), extent, extent))))
            select new FrameSource(light, guides, window.IfNone(light.Window)))
            .Bind(source => RenderOwnerId.Capture(document, source.Roles).Map(owners => source with { Owners = owners }));

    internal Fin<PixelFrame> Plane(RenderWindow.StandardChannels channel)
        => channel == RenderChannel.Rgba.Channel
            ? Light : Guides.Find(guide => guide.Role.Channel.Channel == channel).Map(static guide => guide.Frame).ToFin(Fault.Of(RhinoReason.Missing, channel));

    internal Fin<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region)
        => from frame in Plane(channel)
           let window = region.IfNone(() => new Rectangle(System.Drawing.Point.Empty, frame.Window.Size))
           from valid in Fault.Unless(RenderRegion.Fits(window, frame.Window.Size), RhinoReason.OutOfRange, window)
           select Copied(frame, window);

    private static Memory2D<float> Copied(PixelFrame frame, Rectangle window) {
        float[] samples = GC.AllocateUninitializedArray<float>(checked(window.Width * window.Height * 4));
        frame.View.Slice(window.Y, window.X, window.Height, window.Width).Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(samples.AsSpan()));
        return new Memory2D<float>(samples, window.Height, window.Width * 4);
    }

    // --- [SIZING]

    internal IO<FrameSource> Resized(PixelExtent size)
        => size == Light.Size ? IO.pure(this) :
           from light in Scaled(Light, size, Sampling.Lanczos)
           from guides in Guides.MapM(guide => Scaled(guide.Frame, size, StackRun.Sampled(guide.Role)).Map(frame => (guide.Role, frame)))
           let extent = Light.Size
           select new FrameSource(light, guides, Rectangle.FromLTRB(
               (int)((long)Window.Left * size.Width / extent.Width), (int)((long)Window.Top * size.Height / extent.Height),
               (int)(((long)Window.Right * size.Width + extent.Width - 1) / extent.Width), (int)(((long)Window.Bottom * size.Height + extent.Height - 1) / extent.Height)), Owners);

    internal static IO<PixelFrame> Scaled(PixelFrame frame, PixelExtent size, Sampling sampling)
        => frame.Size == size ? IO.pure(frame) : PassEncoder.Rendered(StackRun.Scaled(PixelPass.Of(frame), frame.Size, size, sampling), size)
            .Map(rendered => rendered.As(rendered.Content.Encoded(frame.Content.Encoding)));

    // --- [PATCHES]

    internal IO<FrameSource> Patched(IRenderedFrame patch, Rectangle area, Option<Rectangle> source, int feather, Option<RhinoDoc> document)
        => from captured in IO.lift(() => Optional(patch as GradedFrame).Map(static frame => frame.Source))
           from channels in captured.Match(Some: static held => IO.pure(held.Available), None: () => patch.Channels)
           let missing = Channels.Filter(channel => !channels.Holds(channel))
           from complete in IO.lift(Fault.Unless(missing.IsEmpty, RhinoReason.Missing, missing))
           from extent in IO.lift(PixelExtent.Validated(area.Width, area.Height))
           from mask in IO.lift(Conversions.Present(feather > 0, feather).Traverse(width => Feathered(extent, width)).As())
           let read = fun((RenderWindow.StandardChannels channel) => captured.Match(Some: held => IO.lift(() => held.Read(channel, source)), None: () => patch.Read(channel, source)))
           from light in read(RenderChannel.Rgba.Channel)
           from blended in Spliced(Light, light, area, extent, mask)
           from guides in Guides.MapM(guide => read(guide.Role.Channel.Channel)
               .Bind(block => Spliced(guide.Frame, block, area, extent, guide.Role == GuideRole.Albedo ? mask : None))
               .Map(frame => (guide.Role, frame)))
           from owners in captured.Match(
               Some: held => IO.pure(held.Owners.Filter((key, _) => Roles.Exists(role => role.Channel.Channel == key.Channel))),
               None: () => RenderOwnerId.Capture(document, Roles))
           select new FrameSource(blended, guides, Window, Owners.Union(owners, static (_, earlier, added) => (earlier + added).Distinct().Strict()));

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
           from tile in mask.Traverse(matte => {
               PixelPass patch = PixelPass.Of(FrameLayers.Framed(read, prior.Content, size, size));
               PixelPass original = new PixelPass.Filtered(PixelPass.Of(prior), new ImageFilter.Crop(area));
               return PassEncoder.Rendered(BlendingMode.Normal.Mixed(original, patch, 1f, [matte]).IfNone(patch), size);
           }).As()
           select new PixelFrame(prior.Origin, prior.Size, prior.Extent, prior.Content, pixels => {
               prior.Block.CopyTo(pixels);
               ReadOnlySpan2D<float> patch = tile.ValueUnsafe() is { } blended ? blended.Block.AsSpan2D(area.Height, area.Width * 4) : read.Span;
               patch.CopyTo(pixels.AsSpan2D(prior.Size.Height, prior.Size.Width * 4).Slice(area.Y, area.X * 4, area.Height, area.Width * 4));
           });

    // --- [ARCHIVES]

    internal static IO<(StackRun Run, CameraView Camera, FrameSource Source, Option<DocumentStamp> Stamp)> Open(StackRun run, FilePath layers)
        => from metadata in Imaging.Files.ImageFile.Metadata(layers)
           from camera in IO.lift(run.Camera.Map(Fin.Succ).IfNone(() => Required<CameraView>(metadata, nameof(CameraView), layers)))
           from roles in IO.lift(Required<Seq<GuideRole>>(metadata, nameof(GuideRole), layers))
           from window in IO.lift(Required<Rectangle>(metadata, nameof(RenderSession.DataWindow), layers))
           from stamp in IO.lift(Field<DocumentStamp>(metadata, nameof(DocumentStamp)))
           from previous in IO.lift(Field<CameraView>(metadata, nameof(StackRun.PreviousCamera)))
           from time in IO.lift(Field<NodaTime.Duration>(metadata, nameof(StackRun.Time)))
           from owners in IO.lift(Field<Seq<RenderOwnerId>>(metadata, nameof(GradedFrame.CapturedOwnerIds)))
           from light in Imaging.Files.ImageFile.Read(layers, Some(RenderChannel.Rgba.Channel.ToString()))
           from working in IO.lift(light.Content.Encoding.Map(static encoding => encoding.Gamut).ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(StackRun.Working)))))
           from guides in roles.MapM(role => Imaging.Files.ImageFile.Read(layers, Some(role.Channel.Channel.ToString())).Map(frame => (role, frame)))
           from ids in owners.Match(Some: static rows => IO.pure(toHashMap(rows.Map(static row => ((row.Channel, row.Id), row.Owners)))),
               None: () => RenderOwnerId.Capture(run.Document, roles))
           select (run with { Working = working, Time = run.Time || time, PreviousCamera = run.PreviousCamera || previous }, camera, new FrameSource(light, guides, window, ids), stamp);

    internal IO<Unit> Keep(TimeProvider clock, FilePath layers, StackRun run, CameraView camera, Option<DocumentStamp> stamp)
        => from software in IO.lift(static () => Session.PlugIn.Map(static plugIn => plugIn.Name))
           from density in run.Document.Map(static doc => RenderSettingsSource.Read(doc, static settings => IO.lift(() => settings.ImageDpi)))
               .IfNone(static () => use(static () => new RenderSettings()).Map(static settings => settings.ImageDpi).Bracket())
           from fields in IO.lift(Seq(
               Encoded(nameof(CameraView), Some(camera with { Pixels = Light.Window.Size })), Encoded(nameof(GuideRole), Some(Roles)),
               Encoded(nameof(RenderSession.DataWindow), Some(Window)), Encoded(nameof(GradedFrame.CapturedOwnerIds), Some(CapturedOwnerIds.Strict())),
               Encoded(nameof(DocumentStamp), stamp), Encoded(nameof(StackRun.PreviousCamera), run.PreviousCamera), Encoded(nameof(StackRun.Time), run.Time))
               .Traverse(identity).As().Map(static entries => toMap(entries.Somes())))
           let metadata = new FileMetadata(software, clock.GetUtcNow(), density, fields)
           let color = new ExrLayer<PixelFrame>(RenderChannel.Rgba.Channel.ToString(), Light, ExrChannels.Rgba)
           let planes = Guides.Map(static guide => new ExrLayer<PixelFrame>(guide.Role.Channel.Channel.ToString(), guide.Frame, ChannelNaming.Layout(guide.Role)))
           let file = new Imaging.Files.ImageFile.Exr(color.Cons(planes), OutputDepth.Float32, ExrCompression.Zip, Multipart: !planes.IsEmpty)
           from written in FilePublication.Write(layers, stream => file.Write(metadata, stream))
           select unit;

    private static Fin<Option<(string, string)>> Encoded<T>(string name, Option<T> value)
        => value.Traverse(held => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Encode(held).Map(encoded => (name, Encoding.UTF8.GetString(encoded.Bytes.Span)))).As();

    private static Fin<T> Required<T>(FileMetadata metadata, string key, FilePath layers)
        => Field<T>(metadata, key).Bind(value => value.ToFin(Fault.Of(RhinoReason.Missing, (layers, key))));

    private static Fin<Option<T>> Field<T>(FileMetadata metadata, string key)
        => metadata.Fields.Find(key).Traverse(static text => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text)))).As();
}
