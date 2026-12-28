using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A rendered frame saved with its channels. What it states is read once, and its pixels a part at a time as they are asked for")]
public sealed class FrameArchive : IRenderedFrame {
    private const int HeldHeaders = 1 << 14;

    private static readonly FileCache<FrameArchive> s_read = new(static path => IO.lift(FilePath.From(path)).Bind(Opened), HeldHeaders);

    private FrameArchive(FilePath file, UInt128 key, PixelExtent extent, Gamut working, CameraView camera, Rectangle window, Seq<RenderGuide> guides)
        => (File, Key, Extent, Working, Camera, Window, Guides) = (file, key, extent, working, camera, window, guides);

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
    internal UInt128 Key { get; }

    public IO<Size> Size => IO.pure(new Size(Extent.Width, Extent.Height));
    public IO<FrameChannels> Channels => IO.pure(FrameChannels.Of(FrameSource.ChannelsFor(Guides).Map(static channel => channel.Id).Strict(), Some(RenderChannel.Rgba.Id)));
    public Option<CameraView> View => Some(Camera);
    Option<Seq<RenderOwnerId>> IRenderedFrame.Owners => Some(Owners);

    public RenderedView Rendered(RhinoDoc doc) => new(this, doc, Camera) { Window = Some(Window), Time = Time, PreviousCamera = PreviousCamera, Stamp = Stamp };

    // --- [READING]

    public static IO<FrameArchive> Read(FilePath layers) => s_read.Read(layers.To());

    private static IO<FrameArchive> Opened(FilePath file)
        => from key in Generation(file)
           from read in PictureFile.Exr.Open(file.To(), source => IO.lift(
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
               select new FrameArchive(file, key, extent, working, camera, window, guides) { Owners = owners.IfNone([]), Stamp = stamp, PreviousCamera = previous, Time = time }))
           select read;

    private static IO<UInt128> Generation(FilePath file)
        => IO.lift(() => new FileInfo(file.To())).Map(info =>
            new XxHash128().Text(file.To()).Integer(info.Length).Integer(info.LastWriteTimeUtc.Ticks).GetCurrentHashAsUInt128());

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

    [Description("A channel, or a part of it, read once it is drawn")]
    internal Picture Deferred(RenderChannel.Standard channel, PixelContent content, Option<Rectangle> region = default)
        => Deferred(channel.Channel.ToString(), content, region, this.Plane(channel, content, region).Map(static plane => plane.Rebased()));

    [Description("Share of each pixel that belongs to the subject. Its size is the finder's own")]
    internal Picture Subject
        => Deferred(nameof(Subject), new PixelContent.Values(), None, this.Plane(RenderChannel.Rgba, FrameImaging.Light(Working)).Bind(static light => ForegroundMask.Read(light.Rebased())));

    private Picture Deferred(string plane, PixelContent content, Option<Rectangle> region, IO<PixelFrame> read)
        => new Picture.Image(new PixelSource.Deferred(new XxHash128().Integer(Key).Text(plane)
            .Optional(region, static (digest, area) => digest.Integer(area.X).Integer(area.Y).Integer(area.Width).Integer(area.Height)).GetCurrentHashAsUInt128(),
            content, read.Map(static frame => (PixelReader)frame)));

    [Description("The shot as effects read it. A frame comes from the smallest file that holds the size asked for, so a preview and the full picture read one file where they ask for one size")]
    internal static IO<Shot> Shot(FrameSequence frames, PixelExtent drawn, Func<FrameArchive, Option<PixelExtent>, Fin<(Picture Input, EffectContext Context)>> build)
        => toSeq(frames.Files).MapM(Environment.ProcessorCount, static row => row.Value.MapM(Read).Map(saved => (row.Key, Saved: toSeq(saved.OrderBy(static file => file.Extent.Width)).Strict())))
            .Map(rows => {
                HashMap<int, Seq<FrameArchive>> held = toHashMap(rows);
                return new Shot(
                    frames.Rate,
                    number => held.Find(number).Map(static saved => saved.Fold(new XxHash128(), static (digest, file) => digest.Integer(file.Key)).GetCurrentHashAsUInt128()).IfNone(UInt128.Zero),
                    (number, size) => held.Find(number)
                        .Bind(saved => saved.Find(file => size.IfNone(drawn) is var asked && file.Extent.Width >= asked.Width && file.Extent.Height >= asked.Height) || saved.Last)
                        .Match(Some: file => build(file, size), None: () => SequenceNumber.From(number).Bind(absent =>
                            Fin.Fail<(Picture Input, EffectContext Context)>(Fault.Of(RhinoReason.Missing, (nameof(FrameSequence), absent)))))) { Frames = frames.Frames };
            });

    // --- [KEEPING]

    [Description("Saves a frame with every channel an effect can ask for, and smaller copies of it beside")]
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
               from target in IO.lift(file.LongSide.Match(Some: side => Fitted(extent, side), None: () => extent))
               from picture in IO.lift(light.Reduced(target))
               from layers in IO.lift(planes.Traverse(row => row.Plane.Reduced(target, averaged: StackRun.Sampled(row.Role.Plane) == Resampling.Linear)
                   .Map(plane => new ExrLayer<PixelReader>(row.Role.Channel.Channel.ToString(), plane, ChannelNaming.Layout(row.Role.Plane)))).As())
               let fields = toMap(Seq(
                   Encoded(nameof(CameraView), Some(view.Camera with { Pixels = new Size(target.Width, target.Height) })), Encoded(nameof(RenderGuide), Some(guides)),
                   Encoded(nameof(RenderSession.DataWindow), Some(Placed(view.Window.IfNone(new Rectangle(System.Drawing.Point.Empty, size)), extent, target))),
                   Encoded(nameof(RenderOwnerId), Some(owners)), Encoded(nameof(DocumentStamp), view.Stamp),
                   Encoded(nameof(PreviousCamera), view.PreviousCamera), Encoded(nameof(Time), view.Time)).Somes())
               let layered = new PictureFile.Exr(new ExrLayer<PixelReader>(RenderChannel.Rgba.Channel.ToString(), picture, ExrChannels.Rgba).Cons(layers),
                   OutputDepth.Float32, ExrCompression.Zip, Multipart: !layers.IsEmpty)
               from written in FilePublication.Write(file.Layers, stream => layered.Write(new FileMetadata(software, clock.GetUtcNow(), density, fields), stream))
               select unit)
           select saved;

    internal static Fin<PixelExtent> Fitted(PixelExtent extent, int longSide)
        => PixelExtent.Validated(int.Min(longSide, extent.Width), int.Min(longSide, extent.Height)).Map(extent.Fitted);

    internal static Rectangle Placed(Rectangle window, PixelExtent extent, PixelExtent size)
        => Rectangle.FromLTRB(
            (int)((long)window.Left * size.Width / extent.Width), (int)((long)window.Top * size.Height / extent.Height),
            (int)(((long)window.Right * size.Width + extent.Width - 1) / extent.Width), (int)(((long)window.Bottom * size.Height + extent.Height - 1) / extent.Height));

    private static Option<(string, string)> Encoded<T>(string name, Option<T> value) => value.Map(held => (name, JsonSerializer.Serialize(held, RhinoJson.Options)));
}
