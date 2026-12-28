using System.ComponentModel;
using System.Drawing;
using System.Text;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A rendered frame saved with its channels, read from its file a part at a time")]
public sealed class FrameArchive : IRenderedFrame {
    private readonly ExrSource _layers;
    private readonly PixelExtent _extent;

    private FrameArchive(ExrSource layers, PixelExtent extent, Gamut working, CameraView camera, Rectangle window, Seq<RenderGuide> guides,
        HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> owners)
        => (_layers, _extent, Working, Camera, Window, Guides, Owners) = (layers, extent, working, camera, window, guides, owners);

    public Gamut Working { get; }
    public CameraView Camera { get; }
    public Rectangle Window { get; }
    public Seq<RenderGuide> Guides { get; }
    public Option<DocumentStamp> Stamp { get; private init; }
    public Option<NodaTime.Duration> Time { get; private init; }
    public Option<CameraView> PreviousCamera { get; private init; }
    internal HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> Owners { get; }

    public IO<Size> Size => IO.pure(new Size(_extent.Width, _extent.Height));
    public IO<FrameChannels> Channels => IO.pure(FrameChannels.Of(FrameSource.ChannelsFor(Guides).Map(static channel => channel.Id).Strict(), Some(RenderChannel.Rgba.Id)));
    public Option<CameraView> View => Some(Camera);

    public RenderedView Rendered(RhinoDoc doc) => new(this, doc, Camera) { Window = Some(Window), Time = Time, PreviousCamera = PreviousCamera };

    // --- [READING]

    public static IO<T> Open<T>(FilePath layers, Func<FrameArchive, IO<T>> read, Option<CameraView> camera = default, Option<RhinoDoc> document = default)
        => from metadata in FrameMetadata.Read(layers, camera)
           from view in IO.lift(metadata.Camera.ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(CameraView)))))
           from guides in IO.lift(metadata.Guides.ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(RenderGuide)))))
           from window in IO.lift(metadata.Region.ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(RenderSession.DataWindow)))))
           from stamp in IO.lift(metadata.Stamp)
           from previous in IO.lift(metadata.PreviousCamera)
           from time in IO.lift(metadata.Time)
           from owners in IO.lift(metadata.OwnerIds)
           from ids in owners.Match(Some: static rows => IO.pure(toHashMap(rows.Map(static row => ((row.Channel, row.Id), row.Owners)))),
               None: () => RenderOwnerId.Capture(document, guides))
           from value in Imaging.Files.ImageFile.Exr.Open(layers, source =>
               from light in IO.lift(source.Planes.Find(static plane => plane.Name == Some(RenderChannel.Rgba.Channel.ToString()))
                   .ToFin(Fault.Of(RhinoReason.Missing, (layers, RenderChannel.Rgba.Channel))))
               from extent in IO.lift(light.DisplayExtent.ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(ExrPlane.DisplayExtent)))))
               from working in IO.lift(light.Content.Encoding.Map(static encoding => encoding.Gamut).ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(StackRun.Working)))))
               from result in read(new FrameArchive(source, extent, working, view, window, guides, ids) { Stamp = stamp, Time = time, PreviousCamera = previous })
               select result)
           select value;

    internal IO<PixelFrame> Plane(RenderChannel.Standard channel, Rectangle region) => _layers.Read(Some(channel.Channel.ToString()), region);

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => from size in Size
           from area in IO.lift(RenderRegion.Within(size, region))
           from plane in Plane(new RenderChannel.Standard(channel), area)
           select new Memory2D<float>(plane.Block.ToArray(), area.Height, 4 * area.Width);

    public IO<Unit> Write(FrameSave save, FilePath path) => save.Written(this, path);

    // --- [KEEPING]

    [Description("Saves a frame with every channel an effect can ask for, and smaller copies of it beside")]
    public static IO<Unit> Keep(RenderedView view, Gamut working, TimeProvider clock, Seq<(FilePath Layers, Option<int> LongSide)> files, Option<DocumentStamp> stamp = default)
        => from software in IO.lift(static () => Session.PlugIn.Map(static plugIn => plugIn.Name))
           from density in RenderSettingsSource.Read(view.Document, static settings => IO.lift(() => settings.ImageDpi))
           from frame in IO.lift(() => view.Frame.Source)
           from size in frame.Size
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from held in frame.Channels
           let guides = toSeq(RenderGuide.Items).Filter(role => held.Holds(role.Channel)).Strict()
           from owners in frame switch {
               FrameSource source => IO.pure(source.CapturedOwnerIds),
               FrameArchive archive => IO.pure(RenderOwnerId.Of(archive.Owners)),
               _ => RenderOwnerId.Capture(Some(view.Document), guides).Map(RenderOwnerId.Of),
           }
           from light in frame.Stream(RenderChannel.Rgba, FramePlanes.Light(frame.Working.IfNone(working)))
           from planes in guides.MapM(role => frame.Stream(role.Channel, new PixelContent.Values()).Map(plane => (Role: role, Plane: plane)))
           from saved in files.IterM(file =>
               from target in IO.lift(file.LongSide.Match(Some: side => Fitted(extent, side), None: () => extent))
               from picture in IO.lift(light.Reduced(target))
               from layers in IO.lift(planes.Traverse(row => row.Plane.Reduced(target, averaged: StackRun.Sampled(row.Role.Plane) == Sampling.Linear)
                   .Map(plane => new ExrLayer<PixelStream>(row.Role.Channel.Channel.ToString(), plane, ChannelNaming.Layout(row.Role.Plane)))).As())
               from fields in IO.lift(Seq(
                   Encoded(nameof(CameraView), Some(view.Camera with { Pixels = new Size(target.Width, target.Height) })), Encoded(nameof(RenderGuide), Some(guides)),
                   Encoded(nameof(RenderSession.DataWindow), Some(Placed(view.Window.IfNone(new Rectangle(System.Drawing.Point.Empty, size)), extent, target))),
                   Encoded(nameof(FrameSource.CapturedOwnerIds), Some(owners.Strict())), Encoded(nameof(DocumentStamp), stamp),
                   Encoded(nameof(StackRun.PreviousCamera), view.PreviousCamera), Encoded(nameof(StackRun.Time), view.Time))
                   .Traverse(identity).As().Map(static entries => toMap(entries.Somes())))
               let layered = new Imaging.Files.ImageFile.Exr(new ExrLayer<PixelStream>(RenderChannel.Rgba.Channel.ToString(), picture, ExrChannels.Rgba).Cons(layers),
                   OutputDepth.Float32, ExrCompression.Zip, Multipart: !layers.IsEmpty)
               from written in FilePublication.Write(file.Layers, stream => layered.Write(new FileMetadata(software, clock.GetUtcNow(), density, fields), stream))
               select unit)
           select saved;

    private static Fin<PixelExtent> Fitted(PixelExtent extent, int longSide)
        => PixelExtent.Validated(int.Min(longSide, extent.Width), int.Min(longSide, extent.Height)).Map(extent.Fitted);

    internal static Rectangle Placed(Rectangle window, PixelExtent extent, PixelExtent size)
        => Rectangle.FromLTRB(
            (int)((long)window.Left * size.Width / extent.Width), (int)((long)window.Top * size.Height / extent.Height),
            (int)(((long)window.Right * size.Width + extent.Width - 1) / extent.Width), (int)(((long)window.Bottom * size.Height + extent.Height - 1) / extent.Height));

    private static Fin<Option<(string, string)>> Encoded<T>(string name, Option<T> value)
        => value.Traverse(held => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Encode(held).Map(encoded => (name, Encoding.UTF8.GetString(encoded.Bytes.Span)))).As();
}
