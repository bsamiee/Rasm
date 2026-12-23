using System.Drawing;
using System.Globalization;
using System.Numerics;
using Darkroom.Looks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Traversals;
using Rhino.Render;

namespace Darkroom.Output;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class LayerReader {
    private static readonly ChannelNaming s_nuke =
        Layers("rgba", "z", "Pworld", Matrix4x4.Create(Vector4.UnitX, -Vector4.UnitZ, Vector4.UnitY, Vector4.UnitW), Matrix4x4.CreateScale(1f, 1f, -1f));

    public static readonly LayerReader Blender = new("blender",
        Layers("Combined", nameof(GuideRole.Depth), "Position", Matrix4x4.Identity, Matrix4x4.Identity), view: false);
    public static readonly LayerReader NukeWorld = new("nuke-world", s_nuke, view: false);
    public static readonly LayerReader NukeView = new("nuke-view", s_nuke, view: true);

    public ChannelNaming Naming { get; }
    public bool View { get; }

    private static ChannelNaming Layers(string beauty, string depth, string position, Matrix4x4 fromZUp, Matrix4x4 viewAxes)
        => new(beauty, role => role.Map(depth: depth, normal: nameof(GuideRole.Normal), albedo: "DiffCol", objectId: "IndexOB", materialId: "IndexMA"),
            position, nameof(FramePlaneKind.InverseDepth), fromZUp, viewAxes) { MatteLayer = static role => role.Channel.Channel.ToString() };
}

[SmartEnum<string>]
internal sealed partial class LayeredMode {
    public static readonly LayeredMode ByEffect = new("by-effect");
    public static readonly LayeredMode ByStage = new("by-stage");
    public static readonly LayeredMode MattesOnly = new("mattes-only");
}

[SmartEnum<string>]
internal sealed partial class MatteKind {
    public static readonly MatteKind Objects = new("objects", Rhino.Render.RenderWindow.StandardChannels.ObjectIds);
    public static readonly MatteKind Materials = new("materials", Rhino.Render.RenderWindow.StandardChannels.MaterialIds);

    public Rhino.Render.RenderWindow.StandardChannels Channel { get; }
}

internal closed record LayerKey {
    internal sealed record Beauty : LayerKey;
    internal sealed record Raw : LayerKey;
    internal sealed record Effect(Guid Id) : LayerKey;
    internal sealed record Stage(EffectStage Value) : LayerKey;
    internal sealed record Channel(RenderChannel Source) : LayerKey;
    internal sealed record Matte(MatteKind Kind) : LayerKey;
    internal sealed record InverseDepth : LayerKey;
    internal sealed record Position : LayerKey;

    public string Title(EffectChain stack, CultureInfo culture)
        => this switch {
            Beauty => DarkroomWords.Write(culture, "Files.Layer.Picture"),
            Raw => DarkroomWords.Write(culture, "Files.Layer.Render"),
            Effect { Id: var id } => stack.Find(id).Map(static effect => effect.Kind.Name).IfNone(() => id.ToString("D")),
            Stage { Value: var stage } => DarkroomWords.Write(culture, stage == EffectStage.SceneLight ? "Files.Layer.Light" : "Files.Layer.Print"),
            Channel { Source: RenderChannel.Standard { Channel: Rhino.Render.RenderWindow.StandardChannels.DistanceFromCamera } } =>
                DarkroomWords.Write(culture, "Files.Layer.Distance"),
            Channel { Source: RenderChannel.Standard { Channel: var standard } } => standard.ToString(),
            Channel { Source: RenderChannel.Custom { Name: var name } } => name,
            Matte { Kind: var kind } => DarkroomWords.Write(culture, kind == MatteKind.Objects ? "Files.Layer.Objects" : "Files.Layer.Materials"),
            InverseDepth => DarkroomWords.Write(culture, "Files.Layer.InverseDepth"),
            Position => DarkroomWords.Write(culture, "Files.Layer.Position"),
        };
}

internal partial record OutputTarget {
    public bool SupportsLayers => this is Exr { HasLayers: true } or Layered;

    public HashSet<LayerKey> Omissions
        => this switch {
            Exr exr => exr.Omitted,
            Layered layered => layered.Omitted,
            Png or Tiff or Dng or Jpeg or Heic or GainMap or Bmp or Targa => [],
        };

    public OutputTarget ToggledLayer(LayerKey key) {
        HashSet<LayerKey> omitted = Omissions;
        HashSet<LayerKey> toggled = omitted.Contains(key) ? omitted.Remove(key) : omitted.Add(key);
        return this switch {
            Exr exr => exr with { Omitted = toggled },
            Layered layered => layered with { Omitted = toggled },
            Png or Tiff or Dng or Jpeg or Heic or GainMap or Bmp or Targa => this,
        };
    }

    private static readonly Seq<RenderChannel> s_standard = toSeq(MatteKind.Items)
        .Map<RenderChannel>(static matte => new RenderChannel.Standard(matte.Channel))
        .Add(new RenderChannel.Standard(RenderWindow.StandardChannels.DistanceFromCamera));

    private static readonly Seq<RenderChannel> s_auxiliary = toSeq(GuideRole.Items).Map<RenderChannel>(static role => role.Channel)
        + RenderChannel.Standards.Filter(static channel => channel.Wireframe).Map<RenderChannel>(static channel => channel);

    public Seq<LayerKey> Layers(EffectChain stack, Option<Seq<RenderChannel>> channels = default)
        => this switch {
            Exr { HasLayers: true } exr => Seq<LayerKey>(new LayerKey.Beauty(), new LayerKey.Raw())
                + Guides(channels.IfNone(s_standard), exr.Mattes, ids: exr.Reader.IsSome, inverse: true, position: exr.Position),
            Exr => Seq<LayerKey>(new LayerKey.Beauty()),
            Layered layered => layered.Mode.Map(
                byEffect: stack.Effects.Filter(effect => effect.Runs && effect.Kind.Stage != EffectStage.Formation && !stack.IsBase(effect))
                    .Map<LayerKey>(static effect => new LayerKey.Effect(effect.Id)),
                byStage: Seq<LayerKey>(new LayerKey.Stage(EffectStage.Display), new LayerKey.Stage(EffectStage.SceneLight)),
                mattesOnly: Seq<LayerKey>()).Add(new LayerKey.Raw())
                + Guides(channels.IfNone(s_standard), mattes: true, ids: layered.Mode != LayeredMode.MattesOnly,
                        inverse: layered.Mode != LayeredMode.MattesOnly, position: layered.Position && layered.Mode != LayeredMode.MattesOnly)
                    .Filter(key => layered.Mode != LayeredMode.MattesOnly
                        || key is LayerKey.Matte or LayerKey.Channel { Source: RenderChannel.Standard { Channel: RenderWindow.StandardChannels.DistanceFromCamera } }),
            Png or Tiff or Dng or Jpeg or Heic or GainMap or Bmp or Targa => Seq<LayerKey>(new LayerKey.Beauty()),
        };

    public Seq<LayerKey> IncludedLayers(EffectChain stack, Option<Seq<RenderChannel>> channels = default)
        => Layers(stack, channels).Filter(key => !SupportsLayers || !Omissions.Contains(key));

    internal Option<LayerKey> Cover(EffectChain stack, Seq<LayerKey> included)
        => this is Layered layered ? TiffCover(layered, stack, included.Filter(static layer => layer is LayerKey.Raw or LayerKey.Effect or LayerKey.Stage))
            || included.Head
            : included.Find(static layer => layer is LayerKey.Beauty) || included.Head;

    private static Option<LayerKey> TiffCover(Layered target, EffectChain stack, Seq<LayerKey> pictures) {
        bool display = target.Depth.Levels.IsSome;
        EffectStage preferred = display ? EffectStage.Display : EffectStage.SceneLight;
        return pictures.Filter(layer => layer switch {
            LayerKey.Stage stage => stage.Value == preferred,
            LayerKey.Effect effect => display || stack.Effects.Exists(held => held.Id == effect.Id && held.Kind.Stage == EffectStage.SceneLight),
            LayerKey.Beauty or LayerKey.Raw or LayerKey.Channel or LayerKey.Matte or LayerKey.InverseDepth or LayerKey.Position => false,
        }).Last || pictures.Last;
    }

    internal Seq<LayerKey> UnavailableGuides(EffectChain stack, Seq<RenderChannel> channels)
        => IncludedLayers(stack).Filter(key => Supplies(key).Exists(channel => !channels.Exists(held => held == channel)));

    private static Seq<LayerKey> Guides(Seq<RenderChannel> available, bool mattes, bool ids, bool inverse, bool position)
        => available.Bind(channel => channel switch {
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.ObjectIds or RenderWindow.StandardChannels.MaterialIds } index =>
                (ids ? Seq<LayerKey>(new LayerKey.Channel(index)) : Seq<LayerKey>())
                + toSeq(MatteKind.Items).Filter(kind => mattes && kind.Channel == index.Channel).Map<LayerKey>(static kind => new LayerKey.Matte(kind)),
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.DistanceFromCamera } depth => [new LayerKey.Channel(depth),
                .. Conversions.Present<LayerKey>(inverse, new LayerKey.InverseDepth()).ToSeq(),
                .. Conversions.Present<LayerKey>(position, new LayerKey.Position()).ToSeq()],
            RenderChannel.Standard standard when s_auxiliary.Exists(held => held == standard) => Seq<LayerKey>(new LayerKey.Channel(standard)),
            RenderChannel.Standard or RenderChannel.Custom => [],
        });

    public long EstimatedBytes(PixelExtent extent, EffectChain stack, Option<Seq<RenderChannel>> channels = default) {
        int color = (AlphaChannel.IfNone(this is Layered) ? 4 : 3) * BitDepth.Bits;
        Seq<LayerKey> layers = IncludedLayers(stack, channels);
        int bits = this switch {
            Exr { HasLayers: true } => layers.Sum(layer => layer switch {
                LayerKey.Beauty => color,
                LayerKey.Raw or LayerKey.Matte => 4 * BitDepth.Bits,
                LayerKey.Position => 3 * OutputDepth.Float32.Bits,
                LayerKey.Channel { Source: RenderChannel.Standard source } => source.PixelBytes / sizeof(float)
                    * (source.Wireframe || source.Channel is RenderWindow.StandardChannels.AlbedoRGB ? BitDepth : OutputDepth.Float32).Bits,
                LayerKey.Channel or LayerKey.InverseDepth => OutputDepth.Float32.Bits,
                LayerKey.Stage or LayerKey.Effect => color,
            }),
            Layered => color * (1 + layers.Count),
            Png or Tiff or Exr or Dng or Jpeg or Heic or GainMap or Bmp or Targa => color,
        };
        return long.CreateSaturating(((Int128)extent.Width * extent.Height * bits + 7) / 8);
    }

    internal IO<PixelFrame> Proof(FramePrint print, EffectChain stack, LayerKey key, Option<DifferenceGain> difference = default) {
        return (this, key) switch {
            (Exr exr, LayerKey.Beauty or LayerKey.Raw) => Prepared(print, stack.Through(EffectStage.SceneLight), exr.Depth)
                .Bind(prepared => ExrPicture(print.Window, prepared.Pixels, prepared.Graph, key)),
            (Layered layered, LayerKey.Effect effect) when difference.IsSome =>
                from gain in IO.lift(difference.ToFin(Fault.Of(DarkroomReason.Missing, effect)))
                from prepared in Prepared(print, stack, layered.Depth)
                from current in IO.lift(prepared.Graph.Until(effect.Id))
                from previous in IO.lift(current.Without(effect.Id))
                from before in IO.lift(Formed(previous.Root, previous.Context, stack.Formation))
                from after in IO.lift(Formed(current.Root, current.Context, stack.Formation))
                let brighter = after.Pass.Converted(after.Encoding, ColorEncoding.Srgb)
                let reference = before.Pass.Converted(before.Encoding, ColorEncoding.Srgb)
                let pass = new PixelPass.Positional(brighter, new PositionalOperation.Difference(new PixelPass.Retained(reference), gain))
                from pixels in Raster(print.Window, prepared.Pixels, pass, ColorEncoding.Srgb)
                select pixels,
            (Layered layered, LayerKey.Raw or LayerKey.Effect or LayerKey.Stage) =>
                from prepared in Prepared(print, layered.Mode == LayeredMode.MattesOnly ? EffectChain.Empty : stack, layered.Depth)
                let graph = prepared.Graph
                let formed = layered.Depth.Levels.IsSome
                let encoding = TiffEncoding(layered, stack.Formation, graph.Start.Display, graph.Start.Encoding)
                from row in IO.lift(TiffImages(layered, stack, graph).Find(row => row.Key == key).ToFin(Fault.Of(DarkroomReason.Missing, key)))
                from pixels in TiffPicture(print, stack.Formation, prepared.Pixels, row, formed, encoding)
                select pixels,
            (_, LayerKey.Matte or LayerKey.InverseDepth or LayerKey.Position or LayerKey.Channel) => GuideProof(),
            _ => Rendered(print, stack),
        };

        IO<PixelFrame> GuideProof()
            => from run in DarkroomEffect.Definition.Run(Some(print.Document), stack)
               let working = print.Frame switch { GradedFrame kept => kept.Working, FrameSource source => source.Working, _ => run.Working }
               from guides in GuidePictures(print, working, [key])
               from pixels in IO.lift(guides.Head.Bind(static row => row.Planes.Head.Map(static plane => plane.Layer) | row.Mattes.Head)
                   .Map(static layer => layer.Pixels).ToFin(Fault.Of(DarkroomReason.Missing, key)))
               let source = new ColorEncoding(working, new Transfer.Linear())
               from shown in this is Layered layered
                   ? TiffGuidePixels(pixels, source, TiffEncoding(layered, stack.Formation, run.Display, source))
                   : IO.pure(pixels.Content is PixelContent.Colors { Stated.IsNone: true } ? pixels.As(pixels.Content.Encoded(source)) : pixels)
               select shown;
    }

    private static IO<Rasm.Imaging.Files.ImageFile> ExrDocument(FramePrint print, EffectChain stack, Exr exr)
        => from prepared in Prepared(print, stack.Through(EffectStage.SceneLight), exr.Depth)
           let graph = prepared.Graph
           let naming = exr.Reader.IfNone(LayerReader.Blender).Naming
           from pictures in exr.IncludedLayers(stack, Some(Seq<RenderChannel>())).MapM(key => ExrPicture(print.Window, prepared.Pixels, graph, key)
               .Map(pixels => key is LayerKey.Raw
                   ? new ExrLayer<PixelFrame>(key.Title(stack, CultureInfo.InvariantCulture), pixels, ExrChannels.Rgba)
                   : exr.HasLayers ? naming.Beauty(pixels, exr.Alpha) : new ExrLayer<PixelFrame>(None, pixels, exr.Alpha ? ExrChannels.Rgba : ExrChannels.Rgb)))
           from guides in exr.AvailableGuides(print, stack, graph.Start.Working)
           let extra = guides.Bind(static row => row.Planes.Map(static plane => plane.Layer) + row.Mattes)
           select (Rasm.Imaging.Files.ImageFile)new Rasm.Imaging.Files.ImageFile.Exr(pictures + extra, exr.Depth, exr.Codec, Multipart: exr.Reader.IsSome);

    private static IO<PixelFrame> ExrPicture(Option<Rectangle> window, FramePixels pixels, EffectGraph graph, LayerKey key)
        => Raster(window, pixels, key is LayerKey.Raw ? new PixelPass.Frame() : graph.Root.Converted(graph.Context.Encoding, graph.Start.Encoding),
            graph.Start.Encoding);

    private static IO<Rasm.Imaging.Files.ImageFile> TiffDocument(FramePrint print, EffectChain stack, Layered layered)
        => from prepared in Prepared(print, layered.Mode == LayeredMode.MattesOnly ? EffectChain.Empty : stack, layered.Depth)
           let graph = prepared.Graph
           let display = layered.Depth.Levels.IsSome
           let formation = stack.Formation
           let encoding = TiffEncoding(layered, formation, graph.Start.Display, graph.Start.Encoding)
           let images = TiffImages(layered, stack, graph).Filter(row => !layered.Omitted.Contains(row.Key)).Strict()
           let visible = TiffCover(layered, stack, images.Map(static row => row.Key))
           from pictures in images.MapM(row =>
               from pixels in TiffPicture(print, formation, prepared.Pixels, row, display, encoding)
               select (DocumentLayer)new DocumentLayer.Raster(row.Key.Title(stack, CultureInfo.InvariantCulture), pixels, BlendingMode.Normal, 1f, visible == Some(row.Key)))
           from guides in layered.AvailableGuides(print, stack, graph.Start.Working)
           from sheets in TiffGuides(guides, graph.Start.Encoding, encoding)
           from file in Rasm.Imaging.Files.ImageFile.Document.From(layered.Depth, pictures + sheets, static (pass, extent) => PassEncoder.Rendered(pass, extent))
           select (Rasm.Imaging.Files.ImageFile)file;

    private static Seq<(LayerKey Key, PixelPass Pass, EffectContext Context)> TiffImages(Layered target, EffectChain stack, EffectGraph graph) {
        (PixelPass light, EffectContext context) = graph.LightStep;
        HashMap<Guid, (PixelPass Pass, EffectContext Context)> steps = toHashMap(graph.Steps.Map(static step => (step.Effect.Id, (Pass: step.Mixed, step.Context))));
        return target.Layers(stack, Some(Seq<RenderChannel>())).Choose(key => key switch {
            LayerKey.Effect effect => steps.Find(effect.Id).Map(step => (Key: key, step.Pass, step.Context)),
            LayerKey.Stage { Value: var stage } when stage == EffectStage.Display => Some((Key: key, Pass: graph.Root, graph.Context)),
            LayerKey.Stage => Some((Key: key, Pass: light, Context: context)),
            LayerKey.Raw => Some((Key: key, Pass: (PixelPass)new PixelPass.Frame(), Context: graph.Start)),
            LayerKey.Beauty or LayerKey.Channel or LayerKey.Matte or LayerKey.InverseDepth or LayerKey.Position =>
                Option<(LayerKey Key, PixelPass Pass, EffectContext Context)>.None,
        });
    }

    private static ColorEncoding TiffEncoding(Layered target, ImageFormation formation, DisplayDevice display, ColorEncoding source)
        => target.Depth.Levels.IsSome ? formation.Shown(display).Encoding : source;

    private static IO<PixelFrame> TiffPicture(FramePrint print, ImageFormation formation, FramePixels source,
        (LayerKey Key, PixelPass Pass, EffectContext Context) row, bool display, ColorEncoding encoding)
        => IO.lift(((display && row.Key is LayerKey.Effect) || (row.Key is LayerKey.Stage { Value: var stage } && stage == EffectStage.Display))
               ? Formed(row.Pass, row.Context, formation) : (row.Pass, row.Context.Encoding))
            .Bind(pass => Raster(print.Window, source, pass.Pass.Converted(pass.Encoding, encoding), encoding));

    private static Option<RenderChannel> Supplies(LayerKey key) => key switch {
        LayerKey.Channel channel => Some(channel.Source),
        LayerKey.Matte matte => Some<RenderChannel>(new RenderChannel.Standard(matte.Kind.Channel)),
        LayerKey.Position or LayerKey.InverseDepth => Some<RenderChannel>(GuideRole.Depth.Channel),
        LayerKey.Beauty or LayerKey.Raw or LayerKey.Effect or LayerKey.Stage => None,
    };

    private static LayerKey PlaneKey(RenderChannel.Standard source, FramePlaneKind kind)
        => kind switch {
            FramePlaneKind.InverseDepth => new LayerKey.InverseDepth(),
            FramePlaneKind.Position => new LayerKey.Position(),
            FramePlaneKind.Sample => new LayerKey.Channel(source),
            _ => throw new ArgumentOutOfRangeException(nameof(kind), kind, message: null),
        };

    private IO<Seq<FrameChannelLayers>> AvailableGuides(FramePrint print, EffectChain stack, Gamut working)
        => SupportsLayers ? print.Frame.Channels.Bind(available => GuidePictures(print, working, IncludedLayers(stack, Some(s_auxiliary.Filter(available.Holds)))))
            : IO.pure(Seq<FrameChannelLayers>());

    private IO<Seq<FrameChannelLayers>> GuidePictures(FramePrint print, Gamut working, Seq<LayerKey> keys) {
        LayerReader reader = this is Exr exr ? exr.Reader.IfNone(LayerReader.Blender) : LayerReader.Blender;
        Seq<RenderChannel> channels = keys.Choose(Supplies).Distinct().Strict();
        Seq<LayerKey.Matte> mattes = toSeq(keys.OfType<LayerKey.Matte>()).Strict();
        HashSet<LayerKey> selected = toHashSet(keys);
        return channels.IsEmpty ? IO.pure(Seq<FrameChannelLayers>()) : new FrameLayers(print.Document, print.Camera) {
            Naming = reader.Naming,
            ViewSpace = reader.View,
            Position = selected.Contains(new LayerKey.Position()),
            Mattes = mattes.Map(static matte => matte.Kind.Channel),
            Working = working,
            Region = print.Window,
        }.Read(print.Frame, Some(channels), (source, kind) => selected.Contains(PlaneKey(source, kind))).Map(static rows => rows.Map(static row => row with {
            Planes = row.Planes.Map(static plane => plane with { Layer = plane.Layer with { Pixels = plane.Layer.Pixels.Rebased() } }),
            Mattes = row.Mattes.Map(static layer => layer with { Pixels = layer.Pixels.Rebased() }),
        }));
    }

    private static IO<Seq<DocumentLayer>> TiffGuides(Seq<FrameChannelLayers> guides, ColorEncoding source, ColorEncoding encoding)
        => guides.MapM(row =>
            from mattes in toSeq(MatteKind.Items).Find(kind => !row.Mattes.IsEmpty && kind.Channel == row.Source.Channel)
                .Map(static kind => new LayerKey.Matte(kind)).Traverse(matte => row.Mattes.MapM(layer => TiffGuide(layer, matte, source, encoding)).Map<DocumentLayer>(layers =>
                    new DocumentLayer.Folder(matte.Title(EffectChain.Empty, CultureInfo.InvariantCulture), None, 1f, Visible: false, Open: false, layers))).As()
            from planes in row.Planes.MapM(plane => TiffGuide(plane.Layer, PlaneKey(row.Source, plane.Kind), source, encoding))
            select planes + mattes.ToSeq()).Map(static layers => layers.Flatten());

    private static IO<DocumentLayer> TiffGuide(ExrLayer<PixelFrame> layer, LayerKey key, ColorEncoding source, ColorEncoding encoding)
        => TiffGuidePixels(layer.Pixels, source, encoding)
            .Map<DocumentLayer>(pixels => new DocumentLayer.Raster(key is LayerKey.Channel {
                Source: RenderChannel.Standard {
                    Channel: RenderWindow.StandardChannels.DistanceFromCamera
                }
            }
                ? key.Title(EffectChain.Empty, CultureInfo.InvariantCulture)
                : layer.Name.IfNone(() => key.Title(EffectChain.Empty, CultureInfo.InvariantCulture)),
                pixels, BlendingMode.Normal, 1f, Visible: false));

    private static IO<PixelFrame> TiffGuidePixels(PixelFrame source, ColorEncoding input, ColorEncoding output)
        => source.Content is not PixelContent.Colors ? IO.pure(source)
            : input == output ? IO.pure(source.As(source.Content.Encoded(output)))
            : PassEncoder.Rendered(PixelPass.Of(source).Converted(input, output), source.Size)
                .Map(pixels => pixels.As(pixels.Content.Encoded(output)));

}
