using System.ComponentModel;
using System.IO.Hashing;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One file of a saved frame, its channels read once they are drawn")]
internal sealed record SavedFrame(FilePath File, UInt128 Key, PixelExtent Extent, CameraView Camera, Seq<RenderGuide> Guides) {
    private const int HeldHeaders = 1 << 14;

    private static readonly FileCache<FrameMetadata> s_headers = new(static path => IO.lift(FilePath.From(path)).Bind(static file => FrameMetadata.Read(file)), HeldHeaders);

    internal Option<CameraView> PreviousCamera { get; init; }
    internal HashMap<Guid, ushort> Owners { get; init; }

    [Description("The shot as effects read it. A frame comes from the smallest file that holds the size asked for, so a preview and the full picture read one file where they ask for one size")]
    internal static IO<Shot> Opened(FrameSequence frames, PixelExtent drawn, Func<SavedFrame, Option<PixelExtent>, Fin<(Picture Input, EffectContext Context)>> build)
        => toSeq(frames.Files).MapM(Environment.ProcessorCount, static row => row.Value.MapM(Of).Map(saved => (row.Key, Saved: toSeq(saved.OrderBy(static file => file.Extent.Width)).Strict())))
            .Map(rows => {
                HashMap<int, Seq<SavedFrame>> held = toHashMap(rows);
                return new Shot(
                    frames.Rate,
                    number => held.Find(number).Map(static saved => saved.Fold(new XxHash128(), static (digest, file) => digest.Integer(file.Key)).GetCurrentHashAsUInt128()).IfNone(UInt128.Zero),
                    (number, size) => held.Find(number)
                        .Bind(saved => saved.Find(file => file.Holds(size.IfNone(drawn))) || saved.Last)
                        .ToFin(Fault.Of(RhinoReason.Missing, (nameof(FrameSequence), number)))
                        .Bind(file => build(file, size)));
            });

    private static IO<SavedFrame> Of(FilePath file)
        => from header in s_headers.Read(file.To())
           from written in IO.lift(() => new FileInfo(file.To()))
           from saved in IO.lift(
               from camera in header.Camera.ToFin(Fault.Of(RhinoReason.Missing, (file, nameof(CameraView))))
               from guides in header.Guides.ToFin(Fault.Of(RhinoReason.Missing, (file, nameof(RenderGuide))))
               from extent in PixelExtent.Validated(camera.Pixels.Width, camera.Pixels.Height)
               from previous in header.PreviousCamera
               from owners in header.Owners
               select new SavedFrame(file, new XxHash128().Text(file.To()).Integer(written.Length).Integer(written.LastWriteTimeUtc.Ticks).GetCurrentHashAsUInt128(), extent, camera, guides) {
                   PreviousCamera = previous, Owners = RenderOwnerId.Unique(owners.IfNone([])),
               })
           select saved;

    internal bool Holds(PixelExtent size) => Extent.Width >= size.Width && Extent.Height >= size.Height;

    internal Picture Plane(RenderChannel.Standard channel, PixelContent content)
        => Read(channel.Channel.ToString(), content, archive => archive.Plane(channel, content).Map(static plane => plane.Rebased()));

    [Description("Share of each pixel that belongs to the subject. Its size is the finder's own")]
    internal Picture Subject(Gamut working)
        => Read(nameof(Subject), new PixelContent.Values(), archive => archive.Plane(RenderChannel.Rgba, FramePlanes.Light(working)).Bind(static light => ForegroundMask.Read(light.Rebased())));

    private Picture Read(string plane, PixelContent content, Func<FrameArchive, IO<PixelFrame>> read)
        => new Picture.Image(new ImageSource.Deferred(new XxHash128().Integer(Key).Text(plane).GetCurrentHashAsUInt128(), content, FrameArchive.Open(File, read).Map(static frame => (PixelStream)frame)));
}
