using System.Globalization;
using System.Numerics;
using System.Text.Json;
using System.Text.Json.Nodes;
using Darkroom.Chain;
using Darkroom.Queue;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Metal;
using Rasm.Rhino;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.Render.Settings;
using Rhino;

namespace Darkroom.Output;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class LayerReader {
    private static readonly ChannelNaming s_nuke =
        new("rgba", "z", "Pworld", Matrix4x4.Create(Vector4.UnitX, -Vector4.UnitZ, Vector4.UnitY, Vector4.UnitW), Matrix4x4.CreateScale(1f, 1f, -1f));

    public static readonly LayerReader Blender = new("blender", new ChannelNaming("Combined", "Depth", "Position", Matrix4x4.Identity, Matrix4x4.Identity), view: false);
    public static readonly LayerReader NukeWorld = new("nuke-world", s_nuke, view: false);
    public static readonly LayerReader NukeView = new("nuke-view", s_nuke, view: true);

    public ChannelNaming Naming { get; }
    public bool View { get; }
}

[RegularUnion]
internal abstract partial record OutputWrite {
    private OutputWrite(OutputPath path) => Path = path;

    public OutputPath Path { get; }

    public sealed record Published(OutputPath Path, bool Overwrite) : OutputWrite(Path);

    public sealed record Staged(OutputPath Path) : OutputWrite(Path);

    public IO<Unit> Encoded(Func<FileStream, IO<Unit>> encode) =>
        Switch(encode,
            published: static (write, output) => FilePublication.Write(output.Path, output.Overwrite, write),
            staged: static (write, output) =>
                (from stream in use(() => new FileStream(output.Path, new FileStreamOptions {
                    Mode = FileMode.CreateNew, Access = FileAccess.ReadWrite, Share = FileShare.None, Options = FileOptions.Asynchronous,
                }))
                 from written in write(stream)
                 from flushed in IO.lift(() => stream.Flush(flushToDisk: true))
                 select unit).Bracket());
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal sealed partial class TargetFile {

    // --- [ITEMS]

    public static readonly TargetFile Png = new("png", FileExtension.Create(".png"), [OutputDepth.UInt8], Encoded(static (_, source, target, _) =>
        source.Formed(target.ColorDepth).Map(formed => (ImageFile)new ImageFile.Raster(formed.Frame, formed.Encoding, target.Alpha, new RasterCodec.Png(Wide: false)))));
    public static readonly TargetFile Tiff = new("tiff", FileExtension.Create(".tif"), [OutputDepth.UInt8, OutputDepth.Float16, OutputDepth.Float32], Encoded(static (_, source, target, _) =>
        source.Formed(target.ColorDepth).Map(formed => (ImageFile)new ImageFile.Tiff(formed.Frame, target.ColorDepth, formed.Encoding, target.Alpha))));
    public static readonly TargetFile Exr = new("exr", FileExtension.Create(".exr"), [OutputDepth.Float16, OutputDepth.Float32], Encoded(static (doc, source, target, _) =>
        target.Reader.Match(
                Some: reader => Passes(doc, source, target, reader),
                None: () => source.Linear.Map(beauty => Seq(new ExrLayer<PixelFrame>(None, beauty, target.Alpha ? ExrChannels.Rgba : ExrChannels.Rgb))))
            .Map(layers => (ImageFile)new ImageFile.Exr(
                layers, target.ColorDepth, target.Codec, Some(ChainScene.Working.Gamut), Multipart: target.Reader.IsSome))));
    public static readonly TargetFile Dng = new("dng", FileExtension.Create(".dng"), [OutputDepth.Float32], Encoded(static (_, source, _, metadata) =>
        source.Linear.Map(frame => (ImageFile)new ImageFile.Dng(
            frame, ChainScene.Working.Gamut, metadata.Software, None, source.Scene.FocalLength, source.Scene.Camera.Bind(static camera => camera.Focus).Map(static focus => (float)focus.FNumber)))));
    public static readonly TargetFile Layered = new("layered", FileExtension.Create(".tif"), [OutputDepth.UInt8, OutputDepth.Float32], Encoded(static (doc, source, target, _) => Document(doc, source, target)));
    public static readonly TargetFile Jpeg = new("jpeg", FileExtension.Create(".jpg"), [OutputDepth.UInt8], Encoded(static (_, source, target, _) =>
        from formed in source.Formed(OutputDepth.UInt8)
        from codec in IO.lift(RasterCodec.Jpeg.Validated(target.Quality, JpegColor.Ratio420))
        select (ImageFile)new ImageFile.Raster(formed.Frame, formed.Encoding, Alpha: false, codec)));
    public static readonly TargetFile Bmp = new("bmp", FileExtension.Create(".bmp"), [OutputDepth.UInt8], Windowed);
    public static readonly TargetFile Targa = new("targa", FileExtension.Create(".tga"), [OutputDepth.UInt8], Windowed);

    public FileExtension Extension { get; }

    public Seq<OutputDepth> Depths { get; }

    [UseDelegateFromConstructor]
    private partial IO<Unit> Write(RhinoDoc doc, SaveSource source, OutputTarget target, FileMetadata metadata, OutputWrite output);

    public IO<Unit> Write(RhinoDoc doc, SaveSource source, OutputTarget target, FileMetadata metadata, OutputPath path, bool overwrite) =>
        Write(doc, source, target, metadata, new OutputWrite.Published(path, overwrite));

    public IO<Unit> Stage(RhinoDoc doc, SaveSource source, OutputTarget target, FileMetadata metadata, OutputPath path) =>
        Write(doc, source, target, metadata, new OutputWrite.Staged(path));

    // --- [WRITES]

    private static Func<RhinoDoc, SaveSource, OutputTarget, FileMetadata, OutputWrite, IO<Unit>> Encoded(Func<RhinoDoc, SaveSource, OutputTarget, FileMetadata, IO<ImageFile>> still) =>
        (doc, source, target, metadata, output) =>
            from file in still(doc, source, target, metadata)
            from written in output.Encoded(stream => file.Write(metadata, stream))
            select written;

    private static IO<Unit> Windowed(RhinoDoc doc, SaveSource source, OutputTarget target, FileMetadata metadata, OutputWrite output) =>
        output.Switch((source.Rendering, target.Alpha),
            published: static (held, path) => PublishedWindow(held.Rendering, held.Alpha, path),
            staged: static (held, path) =>
                from free in IO.lift(() => Fault.Unless(!Path.Exists(path.Path), RhinoReason.Taken, (string)path.Path))
                from saved in IO.lift(() => held.Rendering.SaveRenderImageAs(path.Path, held.Alpha))
                select unit);

    private static IO<Unit> PublishedWindow(Rhino.Render.RenderWindow window, bool alpha, OutputWrite.Published output) =>
        from scratch in IO.lift(() => Path.Join(Path.GetTempPath(), $"{Guid.NewGuid():N}{Path.GetExtension(output.Path)}"))
        from published in (from saved in IO.lift(() => window.SaveRenderImageAs(scratch, alpha))
                           from written in output.Encoded(stream => CopyWindow(scratch, stream))
                           select written).Finally(IO.lift(() => File.Delete(scratch)))
        select published;

    private static IO<Unit> CopyWindow(string scratch, FileStream target) =>
        IO.liftAsync(async environment => {
            FileStream source = File.OpenRead(scratch);
            await using (source.ConfigureAwait(false))
                await source.CopyToAsync(target, environment.Token).ConfigureAwait(false);
            return unit;
        });

    // --- [LAYERS]

    private static IO<Seq<ExrLayer<PixelFrame>>> Passes(RhinoDoc doc, SaveSource source, OutputTarget target, LayerReader reader) =>
        from beauty in source.Linear
        from channels in source.Channels(target.Position)
        from position in IO.lift(target.Position
            ? (channels.Find(static held => held.Channel == SavedChannel.Distance).ToFin(Fault.Of(DarkroomReason.Missing, SavedChannel.Distance)),
               source.Scene.Camera.ToFin(Fault.Of(DarkroomReason.Missing, nameof(ChainScene.Camera))),
               source.Scene.Meters.ToFin(Fault.Of(DarkroomReason.Missing, nameof(ChainScene.Meters))))
                .Apply((distance, camera, meters) => Seq(reader.Naming.Position(GuideRole.Depth.Measured(distance.Channel.Plane(distance.Frame), distance.Frame.Size, meters), camera)))
                .As()
            : Seq<ExrLayer<PixelPass>>())
        from layers in IO.lift(channels.Traverse(held => Layers(doc, source, reader, held.Channel, held.Frame)).As())
        from rendered in (layers.Flatten() + position).TraverseM(layer => source.Rendered(layer.Pixels).Map(frame => new ExrLayer<PixelFrame>(layer.Name, frame, layer.Channels))).As()
        select reader.Naming.Beauty(beauty, target.Alpha).Cons(rendered);

    private static Fin<Seq<ExrLayer<PixelPass>>> Layers(RhinoDoc doc, SaveSource source, LayerReader reader, SavedChannel channel, PixelFrame frame) =>
        from identities in channel.Identified(doc, source, frame)
        let named = Named(identities).Map(matte => (Name: $"{channel.Key}.{matte.Name}", matte.Colors))
        let mattes = named.IsEmpty ? named : (Name: channel.Key.ToString(), Colors: toMap(identities.Map(static owner => (owner.Id, owner.Color)))).Cons(named)
        from painted in mattes.Traverse(matte => ImageFile.Matte(channel.Plane(frame), matte.Colors).Map(pixels => new ExrLayer<PixelPass>(matte.Name, pixels, ExrChannels.Rgba))).As()
        select channel.Layers(channel.PartName, channel.Plane(frame), reader, source.Scene.Camera) + painted;

    private static IO<ImageFile> Document(RhinoDoc doc, SaveSource source, OutputTarget target) =>
        from beauty in source.Formed(target.ColorDepth)
        from channels in source.Channels(target.Position)
        from planes in channels.Filter(held => target.ColorDepth.Levels.IsNone || held.Channel.Sources.IsSome)
            .TraverseM(held => Layer(doc, source, held.Channel, held.Frame, beauty.Encoding)).As()
        from document in ImageFile.Document.From(
            target.ColorDepth, beauty.Encoding, new DocumentLayer.Raster("RGBA", beauty.Frame, BlendingMode.Normal, 1f, Visible: true).Cons(planes),
            static (pass, size) => PassEncoder.Rendered(new PixelPass.Positional(pass, new PositionalOperation.Unpremultiply()), size))
        select (ImageFile)document;

    private static IO<DocumentLayer> Layer(RhinoDoc doc, SaveSource source, SavedChannel channel, PixelFrame frame, Option<ColorEncoding> encoding) =>
        channel.Sources.IsNone
            ? source.Rendered(channel.Plane(frame)).Map(DocumentLayer (plane) => new DocumentLayer.Raster(channel.PartName, plane, BlendingMode.Normal, 1f, Visible: false))
            : from identities in IO.lift(channel.Identified(doc, source, frame))
              from mattes in Named(identities).TraverseM(named =>
                  from matte in IO.lift(ImageFile.Matte(channel.Plane(frame), named.Colors))
                  from painted in source.Rendered(encoding.IsSome ? matte : new PixelPass.Point(matte, ChainScene.Working.To(ChainScene.Display.Encoding)))
                  select (DocumentLayer)new DocumentLayer.Raster(named.Name, painted, BlendingMode.Normal, 1f, Visible: true)).As()
              select (DocumentLayer)new DocumentLayer.Folder(channel.PartName, None, 1f, Visible: true, Open: false, mattes);

    private static Seq<(string Name, Map<ushort, Vector3> Colors)> Named(Seq<IdentitySource> identities) =>
        toSeq(identities.GroupBy(static owner => owner.Name.IfNone(() => owner.Id.ToString(CultureInfo.InvariantCulture)), StringComparer.Ordinal))
            .Map(static group => (group.Key, toMap(group.Select(static owner => (owner.Id, owner.Color)))));
}

internal sealed record OutputTarget(TargetFile FileFormat, bool Alpha, OutputDepth ColorDepth, ExrCompression Codec, Option<LayerReader> Reader, bool Position, int Quality) {
    public static OutputTarget Default { get; } = new(TargetFile.Png, Alpha: false, OutputDepth.UInt8, ExrCompression.Zip, Reader: None, Position: false, Quality: 95);

    public OutputTarget Retyped(TargetFile file) => this with { FileFormat = file, ColorDepth = file.Depths.Exists(depth => depth == ColorDepth) ? ColorDepth : file.Depths[0] };

    public static void Upgrade(JsonObject stored) {
        if ((string?)stored[nameof(Codec)] is "dwaa" or "dwab")
            stored[nameof(Codec)] = ExrCompression.Zip.Key;
    }
}

internal sealed record OutputCapture(Lst<OutputTarget> Targets, OutputFolder Folder, Stem Stem, bool Overwrite) {

    // --- [STATE]

    private static readonly DictionaryCodec<OutputCapture> s_codec = ArchivableDictionaries.Json(nameof(OutputCapture), 7, Some(new RecordUpgrade<OutputCapture>(static stored =>
        ArchivableDictionaries.Json<OutputCapture>("OutputBook", 6).Decode(stored)
        | (from capture in ArchivableDictionaries.Json<JsonObject>("OutputBook", 5).Decode(stored)
           from read in ArchivableDictionaries.Decoded(nameof(OutputCapture), () => {
               foreach (JsonObject target in toSeq((capture[nameof(Targets)] as JsonArray)?.OfType<JsonObject>()))
                   OutputTarget.Upgrade(target);
               return capture.Deserialize<OutputCapture>(ArchivableDictionaries.Options);
           })
           select read))));

    public static OutputCapture Empty { get; } = new([OutputTarget.Default], new OutputFolder.BesideDocument([]), new Stem.DocumentName(), Overwrite: false);

    // --- [NAMES]

    public Seq<QueueOutput<Unit>> Names(Seq<NamePart> scope) =>
        toHashMap(Targets.Index().DistinctBy(static held => held.Item.FileFormat.Extension).Select(static held => (held.Item.FileFormat.Extension, held.Index))) switch {
            var first => toSeq(Targets).Map((target, index) => new QueueOutput<Unit>(target, new OutputName(
                scope,
                new OutputVersioning.Next(),
                first[target.FileFormat.Extension] < index ? [NamePart.Ordinal(index + 1)] : [],
                None,
                target.FileFormat.Extension), unit)),
        };

    // --- [ARCHIVES]

    public static IO<OutputCapture> Read(RhinoDoc doc) =>
        ArchivableDictionaries.Read(RenderSettingsSources.Dictionary(new RenderSettingsSource.Live(doc)), s_codec).Map(static stored => stored.IfNone(Empty));

    public IO<Unit> Written(RhinoDoc doc) => ArchivableDictionaries.Write(RenderSettingsSources.Dictionary(new RenderSettingsSource.Live(doc)), s_codec, this);
}
