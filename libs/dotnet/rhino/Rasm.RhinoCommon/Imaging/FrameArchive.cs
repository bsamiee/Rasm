using System.Drawing;
using System.IO.Hashing;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class FrameArchive : IArchivedFrame {
    private const int HeldHeaders = 1 << 14;

    private static readonly FileCache<FrameArchive> s_read = new(static path => IO.lift(FilePath.From(path)).Bind(Opened), HeldHeaders);

    public FilePath File { get; }
    public PixelExtent Extent { get; }
    public Gamut Working { get; }
    public CameraView Camera { get; }
    public Rectangle Window { get; }
    public Seq<RenderGuide> Guides { get; }
    public Option<DocumentStamp> Stamp { get; private init; }
    public Option<NodaTime.Duration> Time { get; private init; }
    public Option<CameraView> PreviousCamera { get; private init; }
    public Seq<RenderOwnerId> Owners { get; private init; }
    public UInt128 Key { get; }
    public Seq<PlaneRole> Roles => Guides.Map(static guide => guide.Plane).Strict();

    private FrameArchive(FilePath file, UInt128 key, PixelExtent extent, Gamut working, CameraView camera, Rectangle window, Seq<RenderGuide> guides)
        => (File, Key, Extent, Working, Camera, Window, Guides) = (file, key, extent, working, camera, window, guides);

    public IO<Size> Size => IO.pure(new Size(Extent.Width, Extent.Height));
    public IO<FrameChannels> Channels => IO.pure(FrameChannels.Of(FrameSource.ChannelsFor(Guides).Map(static channel => channel.Id).Strict(), Some(RenderChannel.Rgba.Id)));
    public Option<CameraView> View => Some(Camera);
    Option<Seq<RenderOwnerId>> IRenderedFrame.Owners => Some(Owners);

    public RenderedView Rendered(RhinoDoc doc) => new(this, doc, Camera) { Window = Some(Window), Time = Time, PreviousCamera = PreviousCamera, Stamp = Stamp };

    // --- [READING]

    public static IO<FrameArchive> Read(FilePath layers) => s_read.Read(layers.To());

    private static IO<FrameArchive> Opened(FilePath file)
        => Generation(file).Bind(key => PictureFile.Exr.Open(file.To(), source => IO.lift(
               from light in source.Planes.Find(static plane => plane.Name == Some(RenderChannel.Rgba.Channel.ToString())).ToFin(Fault.Of(RhinoReason.Missing, (file, RenderChannel.Rgba.Channel)))
               from extent in light.DisplayExtent.ToFin(Fault.Of(RhinoReason.Missing, (file, nameof(ExrPlane.DisplayExtent))))
               from working in light.Content.Encoding.Map(static encoding => encoding.Gamut).ToFin(Fault.Of(RhinoReason.Missing, (file, nameof(Working))))
               let fields = source.Metadata.Fields
               from camera in Stated<CameraView>(file, fields, nameof(CameraView))
               from guides in Stated<Seq<RenderGuide>>(file, fields, nameof(RenderGuide))
               from window in Stated<Rectangle>(file, fields, nameof(RenderSession.DataWindow))
               from owners in Decoded<Seq<RenderOwnerId>>(fields, nameof(RenderOwnerId))
               from stamp in Decoded<DocumentStamp>(fields, nameof(DocumentStamp))
               from previous in Decoded<CameraView>(fields, nameof(PreviousCamera))
               from time in Decoded<NodaTime.Duration>(fields, nameof(Time))
               select new FrameArchive(file, key, extent, working, camera, window, guides) { Owners = owners.IfNone([]), Stamp = stamp, PreviousCamera = previous, Time = time })));

    private static IO<UInt128> Generation(FilePath file)
        => FileStamp.Of(file).Map(stamp => stamp.AppendDigest(new XxHash128().Text(file.To())).GetCurrentHashAsUInt128());

    private static Fin<T> Stated<T>(FilePath file, Map<string, string> fields, string key) where T : notnull
        => Decoded<T>(fields, key).Bind(found => found.ToFin(Fault.Of(RhinoReason.Missing, (file, key))));

    private static Fin<Option<T>> Decoded<T>(Map<string, string> fields, string key) where T : notnull
        => fields.Find(key).Traverse(text => RhinoJson.Decoded<T>(key, text)).As();

    internal IO<PixelFrame> Plane(RenderChannel.Standard channel, Rectangle region)
        => from current in Generation(File)
           from unchanged in IO.lift(Fault.Unless(current == Key, RhinoReason.Unreadable, File))
           from read in PictureFile.Exr.Open(File.To(), source => source.Read(Some(channel.Channel.ToString()), region))
           select read;

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => this.Samples(channel, region);

    // --- [KEEPING]

    public static IO<Unit> Keep(RenderedView view, Gamut working, TimeProvider clock, Seq<(FilePath Layers, Option<int> LongSide)> files)
        => from software in IO.lift(static () => Session.PlugIn.Map(static plugIn => plugIn.Name))
           from density in RenderSettingsSource.Read(view.Document, static settings => IO.lift(() => settings.ImageDpi))
           from frame in IO.lift(() => view.Frame.Source)
           from size in frame.Size
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from held in frame.Channels
           let guides = toSeq(RenderGuide.Items).Filter(role => held.Holds(role.Channel)).Strict()
           from owners in RenderOwnerId.Of(frame.Owners, Some(view.Document), guides.Map(static guide => guide.Channel.Channel))
           from light in frame.Stream(RenderChannel.Rgba, FrameImaging.Light(frame.Working.IfNone(working)))
           from planes in guides.MapM(role => frame.Stream(role.Channel, new PixelContent.Values()).Map(plane => (Role: role, Plane: plane)))
           from saved in files.IterM(file =>
               from target in IO.lift(file.LongSide.Match(Some: extent.Fitted, None: () => extent))
               from picture in IO.lift(light.Reduced(target))
               from layers in IO.lift(planes.Traverse(row => row.Plane.Reduced(target, averaged: StackRun.Sampled(row.Role.Plane) == Resampling.Linear)
                   .Map(plane => new ExrLayer<PixelReader>(row.Role.Channel.Channel.ToString(), plane, ChannelNaming.Layout(row.Role.Plane)))).As())
               let fields = toMap(Seq(
                   Encoded(nameof(CameraView), Some(view.Camera with { Pixels = new Size(target.Width, target.Height) })), Encoded(nameof(RenderGuide), Some(guides)),
                   Encoded(nameof(RenderSession.DataWindow), Some(extent.Scaled(view.Window.IfNone(new Rectangle(System.Drawing.Point.Empty, size)), target))),
                   Encoded(nameof(RenderOwnerId), Some(owners)), Encoded(nameof(DocumentStamp), view.Stamp),
                   Encoded(nameof(PreviousCamera), view.PreviousCamera), Encoded(nameof(Time), view.Time)).Somes())
               let layered = new PictureFile.Exr(new ExrLayer<PixelReader>(RenderChannel.Rgba.Channel.ToString(), picture, ExrChannels.Rgba).Cons(layers),
                   OutputDepth.Float32, ExrCompression.Zip, Multipart: !layers.IsEmpty)
               from written in FilePublication.Write(file.Layers, stream => layered.Write(new FileMetadata(software, clock.GetUtcNow(), density, fields), stream))
               select unit)
           select saved;

    private static Option<(string, string)> Encoded<T>(string name, Option<T> value) => value.Map(held => (name, JsonSerializer.Serialize(held, RhinoJson.Options)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FrameSequences {
    extension(FrameSequence frames) {
        public IO<FrameSequence> With(Seq<(int Number, Seq<FilePath> Files)> moments)
            => moments.MapM(Environment.ProcessorCount, static row => row.Files.MapM(FrameArchive.Read)
                .Map(saved => (row.Number, Sizes: saved.Map<IArchivedFrame>(identity)))).Map(frames.Updated);

        internal Shot Shot(PixelExtent drawn, Func<IArchivedFrame, Option<PixelExtent>, Fin<(Picture Input, EffectContext Context)>> build)
            => new(frames.Rate,
                number => frames.Archives.Find(number).Map(static saved => saved.Fold(new XxHash128(), static (digest, file) => digest.Integer(file.Key)).GetCurrentHashAsUInt128()).IfNone(UInt128.Zero),
                (number, size) => frames.Archives.Find(number)
                    .Bind(saved => saved.Find(file => size.IfNone(drawn) is var asked && file.Extent.Width >= asked.Width && file.Extent.Height >= asked.Height) || saved.Last)
                    .Match(Some: file => build(file, size), None: () => SequenceNumber.From(number).Bind(absent =>
                        Fin.Fail<(Picture Input, EffectContext Context)>(Fault.Of(RhinoReason.Missing, (nameof(FrameSequence), absent)))))) { Frames = frames.Frames };
    }

    extension(IArchivedFrame frame) {
        internal Picture Deferred(RenderChannel.Standard channel, PixelContent content, Option<Rectangle> region = default)
            => frame.Deferred(channel.Channel.ToString(), content, region, frame.Plane(channel, content, region).Map(static plane => plane.Rebased()));

        internal Picture Subject
            => frame.Deferred(nameof(FrameImaging.Subject), new PixelContent.Values(), None, frame.Plane(RenderChannel.Rgba, FrameImaging.Light(frame.Working)).Bind(static light => FrameImaging.Subject(light.Rebased())));

        private Picture.Image Deferred(string plane, PixelContent content, Option<Rectangle> region, IO<PixelFrame> read)
            => new(new PixelSource.Deferred(new XxHash128().Integer(frame.Key).Text(plane)
                .Optional(region, static (digest, area) => digest.Integer(area.X).Integer(area.Y).Integer(area.Width).Integer(area.Height)).GetCurrentHashAsUInt128(),
                content, read.Map(static pixels => (PixelReader)pixels)));
    }
}
