using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Darkroom.Chain;
using Darkroom.Queue;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.Render.Settings;
using Rhino;

namespace Darkroom.Output;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class LayerReader {
    public static readonly LayerReader Blender = new("blender", ChannelNaming.Blender, view: false);
    public static readonly LayerReader NukeWorld = new("nuke-world", ChannelNaming.Nuke, view: false);
    public static readonly LayerReader NukeView = new("nuke-view", ChannelNaming.Nuke, view: true);

    public ChannelNaming Naming { get; }
    public bool View { get; }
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
        source.Formed(OutputDepth.UInt8).Map(formed => (ImageFile)new ImageFile.Raster(formed.Frame, formed.Encoding, Alpha: false, new RasterCodec.Jpeg(target.Quality, JpegColor.Ratio420)))));
    public static readonly TargetFile Bmp = new("bmp", FileExtension.Create(".bmp"), [OutputDepth.UInt8], Windowed);
    public static readonly TargetFile Targa = new("targa", FileExtension.Create(".tga"), [OutputDepth.UInt8], Windowed);

    public FileExtension Extension { get; }

    public Seq<OutputDepth> Depths { get; }

    [UseDelegateFromConstructor]
    public partial IO<Unit> Write(RhinoDoc doc, SaveSource source, OutputTarget target, FileMetadata metadata, OutputPath path, bool overwrite);

    // --- [WRITES]

    private static Func<RhinoDoc, SaveSource, OutputTarget, FileMetadata, OutputPath, bool, IO<Unit>> Encoded(Func<RhinoDoc, SaveSource, OutputTarget, FileMetadata, IO<ImageFile>> still) =>
        (doc, source, target, metadata, path, overwrite) =>
            from file in still(doc, source, target, metadata)
            from written in FilePublication.Write(path, overwrite, stream => file.Write(metadata, stream))
            select written;

    private static IO<Unit> Windowed(RhinoDoc doc, SaveSource source, OutputTarget target, FileMetadata metadata, OutputPath path, bool overwrite) =>
        IO.lift(() => Path.Join(Path.GetTempPath(), $"{Guid.NewGuid():N}{Path.GetExtension(path)}")).Bind(scratch =>
            (from saved in IO.lift(() => source.Rendering.SaveRenderImageAs(scratch, target.Alpha))
             from written in FilePublication.Write(path, overwrite, stream =>
                 (from read in use(() => File.OpenRead(scratch))
                  from copied in IO.liftAsync(environment => read.CopyToAsync(stream, environment.Token).ToUnit())
                  select copied).Bracket())
             select written).Finally(IO.lift(() => File.Delete(scratch))));

    // --- [LAYERS]

    private static IO<Seq<ExrLayer<PixelFrame>>> Passes(RhinoDoc doc, SaveSource source, OutputTarget target, LayerReader reader) =>
        from beauty in source.Linear
        from channels in source.Channels(target.Position)
        from position in IO.lift(target.Position
            ? (channels.Find(static held => held.Channel == SavedChannel.Distance).ToFin(Fault.Of(DarkroomReason.Missing, nameof(SavedChannel.Distance))),
               source.Scene.Camera.ToFin(Fault.Of(DarkroomReason.Missing, "scene camera")),
               source.Scene.Meters.ToFin(Fault.Of(DarkroomReason.Missing, "scene meters")))
                .Apply((distance, camera, meters) => Seq(reader.Naming.Position(GuideRole.Depth.Measured(distance.Channel.Plane(distance.Frame), distance.Frame.Size, meters), camera)))
                .As()
            : Seq<ExrLayer<PixelPass>>())
        from layers in IO.lift(channels.Traverse(held => Layers(doc, source, reader, held.Channel, held.Frame)).As())
        from rendered in (layers.Flatten() + position).TraverseM(layer => source.Rendered(layer.Pixels).Map(frame => new ExrLayer<PixelFrame>(layer.Name, frame, layer.Channels))).As()
        select reader.Naming.Beauty(beauty, target.Alpha).Cons(rendered);

    private static Fin<Seq<ExrLayer<PixelPass>>> Layers(RhinoDoc doc, SaveSource source, LayerReader reader, SavedChannel channel, PixelFrame frame) =>
        from identities in channel.Identified(doc, source, frame)
        let named = identities.Map(static owner => (Name: Named(owner), Colors: Map((owner.Id, owner.Color))))
        let mattes = named.IsEmpty ? named : (Name: channel.Key.ToString(), Colors: toMap(identities.Map(static owner => (owner.Id, owner.Color)))).Cons(named)
        from painted in mattes.Traverse(matte => ImageFile.Matte(channel.Plane(frame), matte.Colors).Map(pixels => new ExrLayer<PixelPass>(matte.Name, pixels, ExrChannels.Rgba))).As()
        select channel.Layers(channel.PartName, channel.Plane(frame), reader, source.Scene.Camera) + painted;

    private static IO<ImageFile> Document(RhinoDoc doc, SaveSource source, OutputTarget target) =>
        from beauty in source.Formed(target.ColorDepth)
        from channels in source.Channels(target.Position)
        from planes in channels.Filter(held => target.ColorDepth.Levels.IsNone || held.Channel.Sources.IsSome)
            .TraverseM(held => Layer(doc, source, held.Channel, held.Frame, beauty.Encoding)).As()
        let layers = new DocumentLayer.Raster("RGBA", beauty.Frame, BlendingMode.Normal, 1f, Visible: true).Cons(planes)
        from flattened in IO.lift(ImageFile.Document.Composite(layers))
        from composite in flattened.Unassociated(beauty.Frame.Size)
        from document in IO.lift(ImageFile.Document.From(
            target.ColorDepth, beauty.Encoding, layers, new PixelFrame(beauty.Frame.Origin, beauty.Frame.Size, beauty.Frame.Extent, block => composite.Block.CopyTo(block))))
        select (ImageFile)document;

    private static IO<DocumentLayer> Layer(RhinoDoc doc, SaveSource source, SavedChannel channel, PixelFrame frame, Option<ColorEncoding> encoding) =>
        channel.Sources.IsNone
            ? source.Rendered(channel.Plane(frame)).Map(DocumentLayer (plane) => new DocumentLayer.Raster(channel.PartName, plane, BlendingMode.Normal, 1f, Visible: false))
            : from identities in IO.lift(channel.Identified(doc, source, frame))
              from mattes in identities.TraverseM(owner =>
                  from matte in IO.lift(ImageFile.Matte(channel.Plane(frame), Map((owner.Id, owner.Color))))
                  from painted in source.Rendered(encoding.IsSome ? matte : new PixelPass.Point(matte, ChainScene.Working.To(ChainScene.Display.Encoding)))
                  select (DocumentLayer)new DocumentLayer.Raster(Named(owner), painted, BlendingMode.Normal, 1f, Visible: true)).As()
              select (DocumentLayer)new DocumentLayer.Folder(channel.PartName, None, 1f, Visible: true, Open: false, mattes);

    private static string Named(IdentitySource source) => source.Name.IfNone(() => source.Id.ToString(CultureInfo.InvariantCulture));
}

internal sealed record OutputTarget(TargetFile FileFormat, bool Alpha, OutputDepth ColorDepth, ExrCompression Codec, Option<LayerReader> Reader, bool Position, int Quality) {
    public static OutputTarget Default { get; } = new(TargetFile.Png, Alpha: false, OutputDepth.UInt8, ExrCompression.Zip, Reader: None, Position: false, Quality: 95);

    public OutputTarget Retyped(TargetFile file) => this with { FileFormat = file, ColorDepth = file.Depths.Exists(depth => depth == ColorDepth) ? ColorDepth : file.Depths[0] };
}

internal sealed record OutputBook(Lst<OutputTarget> Targets, OutputFolder Folder, Stem Stem, bool Overwrite) {

    // --- [STATE]

    private static readonly DictionaryCodec<OutputBook> Codec = ArchivableDictionaries.Json(nameof(OutputBook), 6, Some(new RecordUpgrade<OutputBook>(static stored =>
        from book in ArchivableDictionaries.Json<JsonObject>(nameof(OutputBook), 5).Decode(stored)
        from read in ArchivableDictionaries.Decoded(nameof(OutputBook), () => {
            foreach (JsonObject target in toSeq((book[nameof(Targets)] as JsonArray)?.OfType<JsonObject>()).Filter(static target => (string?)target[nameof(OutputTarget.Codec)] is "dwaa" or "dwab"))
                target[nameof(OutputTarget.Codec)] = ExrCompression.Zip.Key;
            return book.Deserialize<OutputBook>(ArchivableDictionaries.Options);
        })
        select read)));

    public static OutputBook Empty { get; } = new([OutputTarget.Default], new OutputFolder.BesideDocument([]), new Stem.DocumentName(), Overwrite: false);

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

    public static IO<OutputBook> Read(RhinoDoc doc) =>
        ArchivableDictionaries.Read(RenderSettingsSources.Dictionary(new RenderSettingsSource.Live(doc)), Codec).Map(static stored => stored.IfNone(Empty));

    public IO<Unit> Written(RhinoDoc doc) => ArchivableDictionaries.Write(RenderSettingsSources.Dictionary(new RenderSettingsSource.Live(doc)), Codec, this);
}
