using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Text;
using Darkroom.Looks;
using ImageIO;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Metal;
using Rasm.Metal.Frames;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing.Properties;
using Rhino;
using Rhino.PlugIns;
using Rhino.Render;
using UniformTypeIdentifiers;

namespace Darkroom.Output;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class LayerReader {
    private static readonly ChannelNaming s_nuke =
        new("rgba", "z", "Pworld", Matrix4x4.Create(Vector4.UnitX, -Vector4.UnitZ, Vector4.UnitY, Vector4.UnitW), Matrix4x4.CreateScale(1f, 1f, -1f));

    public static readonly LayerReader Blender = new("blender",
        new ChannelNaming("Combined", nameof(GuideRole.Depth), "Position", Matrix4x4.Identity, Matrix4x4.Identity), view: false);
    public static readonly LayerReader NukeWorld = new("nuke-world", s_nuke, view: false);
    public static readonly LayerReader NukeView = new("nuke-view", s_nuke, view: true);

    public ChannelNaming Naming { get; }
    public bool View { get; }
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

internal closed record OutputTarget {

    // --- [FORMATS]

    private static readonly StoreCodec<CameraView> s_camera = DictionaryCodec.Info<CameraView>();

    internal sealed record Png(bool Alpha = false) : OutputTarget, IDomains<Png> {
        public static Seq<DomainRule<Png>> Domains { get; } = [DomainRule.Of(static (Png target) => target.Depth, static target => target.OfferedDepths)];
        public OutputDepth Depth { get; init; } = OutputDepth.UInt8;
    }

    internal sealed record Tiff(OutputDepth Depth, bool Alpha = false) : OutputTarget, IDomains<Tiff> {
        public static Seq<DomainRule<Tiff>> Domains { get; } = [DomainRule.Of(static (Tiff target) => target.Depth, static target => target.OfferedDepths)];
    }

    internal sealed record Exr(OutputDepth Depth, bool Alpha = false) : OutputTarget, IDomains<Exr> {
        internal static FileExtension Suffix { get; } = FileExtension.Create(".exr");
        public static Seq<DomainRule<Exr>> Domains { get; } = [DomainRule.Of(static (Exr target) => target.Depth, static target => target.OfferedDepths)];

        public ExrCompression Codec { get; init; } = ExrCompression.Zip;
        public Option<LayerReader> Reader { get; init; }
        public bool Position { get; init; }
        public bool Mattes { get; init; } = true;
        public bool ExtraLayers { get; init; }
        public HashSet<LayerKey> Omitted { get; init; }

        public bool HasLayers => ExtraLayers || Reader.IsSome || Position;
    }

    internal sealed record Dng : OutputTarget;

    internal sealed record Layered(OutputDepth Depth, bool Position = false) : OutputTarget, IDomains<Layered> {
        public static Seq<DomainRule<Layered>> Domains { get; } = [
            DomainRule.Of(static (Layered target) => target.Depth, static target => target.OfferedDepths),
            DomainRule.Of(static (Layered target) => target.Mode, static _ => toSeq(LayeredMode.Items)),
        ];

        public LayeredMode Mode { get; init; } = LayeredMode.ByEffect;
        public HashSet<LayerKey> Omitted { get; init; }
    }

    internal sealed record Jpeg(int Quality = 95) : OutputTarget, IDomains<Jpeg> {
        public static Seq<DomainRule<Jpeg>> Domains { get; } = [DomainRule.Of(static (Jpeg target) => target.Quality, static _ => RasterCodec.Jpeg.Qualities)];
    }

    internal sealed record Heic(int Quality = 95) : OutputTarget, IDomains<Heic> {
        public static Seq<DomainRule<Heic>> Domains { get; } = [
            DomainRule.Of(static (Heic target) => target.Quality, static _ => RasterCodec.Jpeg.Qualities),
            DomainRule.Of(static (Heic target) => target.Depth, static target => target.OfferedDepths),
        ];

        public OutputDepth Depth { get; init; } = OutputDepth.UInt8;
    }

    internal sealed record GainMap(GainMapContainer Container, int Quality = 90) : OutputTarget, IDomains<GainMap> {
        public static Seq<DomainRule<GainMap>> Domains { get; } = [DomainRule.Of(static (GainMap target) => target.Quality, static _ => RasterCodec.Jpeg.Qualities)];
    }

    internal sealed record Bmp(bool Alpha = false) : OutputTarget;
    internal sealed record Targa(bool Alpha = false, bool RunLength = false) : OutputTarget;

    public static Seq<OutputTarget> Offered { get; } =
        [new Png(), new Tiff(OutputDepth.UInt8), new Exr(OutputDepth.Float16), new Dng(), new Layered(OutputDepth.UInt8), new Jpeg(), new Heic(),
            new GainMap(GainMapContainer.Heic), new GainMap(GainMapContainer.Jpeg), new Bmp(), new Targa()];

    public OutputTarget Format()
        => Offered.Find(kind => (kind, this) switch {
            (GainMap first, GainMap second) => first.Container == second.Container,
            _ => kind.GetType() == GetType(),
        }).IfNone(this);

    public Fin<FileExtension> Extension
        => FileExtension.From(this switch {
            Png => ".png",
            Tiff or Layered => ".tif",
            Exr => Exr.Suffix.To(),
            Dng => ".dng",
            Jpeg => ".jpg",
            Heic => GainMapContainer.Heic.Extension,
            GainMap { Container.Extension: var extension } => extension,
            Bmp => ".bmp",
            Targa => ".tga",
        });

    public string Title(CultureInfo culture)
        => this switch {
            Layered => DarkroomWords.Write(culture, "Files.Format.Layered"),
            GainMap { Container: var container } => DarkroomWords.Write(culture,
                container == GainMapContainer.Heic ? "Files.Format.HeicGainMap" : "Files.Format.JpegGainMap"),
            Targa => nameof(Targa),
            Png or Tiff or Exr or Dng or Jpeg or Heic or Bmp => GetType().Name.ToUpperInvariant(),
        };

    // --- [EDITS]

    public Seq<OutputDepth> OfferedDepths
        => this switch {
            Png => [OutputDepth.UInt8, OutputDepth.UInt16],
            Tiff => [OutputDepth.UInt8, OutputDepth.UInt16, .. ImageFile.Exr.Depths],
            Exr => ImageFile.Exr.Depths,
            Layered => ImageFile.Document.Depths,
            Heic => [OutputDepth.UInt8, OutputDepth.UInt10],
            Dng => [OutputDepth.Float32],
            GainMap => [OutputDepth.UInt16],
            Jpeg or Bmp or Targa => [OutputDepth.UInt8],
        };

    public OutputDepth BitDepth
        => this switch {
            Png { Depth: var depth } => depth,
            Tiff { Depth: var depth } => depth,
            Exr { Depth: var depth } => depth,
            Layered { Depth: var depth } => depth,
            Heic { Depth: var depth } => depth,
            Dng or Jpeg or GainMap or Bmp or Targa => OfferedDepths[0],
        };

    internal Option<bool> AlphaChannel
        => this switch {
            Png { Alpha: var alpha } => alpha,
            Tiff { Alpha: var alpha } => alpha,
            Exr { Alpha: var alpha } => alpha,
            Bmp { Alpha: var alpha } => alpha,
            Targa { Alpha: var alpha } => alpha,
            Dng or Layered or Jpeg or Heic or GainMap => None,
        };

    public OutputTarget Retyped(OutputTarget kind) => AlphaChannel.Fold(kind.WithDepth(BitDepth), static (fitted, alpha) => fitted.WithAlpha(alpha));

    internal OutputTarget WithAlpha(bool alpha)
        => this switch {
            Png png => png with { Alpha = alpha },
            Tiff tiff => tiff with { Alpha = alpha },
            Exr exr => exr with { Alpha = alpha },
            Bmp bmp => bmp with { Alpha = alpha },
            Targa targa => targa with { Alpha = alpha },
            Dng or Layered or Jpeg or Heic or GainMap => this,
        };

    public OutputTarget WithDepth(OutputDepth depth)
        => OfferedDepths.Exists(offered => offered == depth)
            ? this switch {
                Png png => png with { Depth = depth },
                Tiff tiff => tiff with { Depth = depth },
                Exr exr => exr with { Depth = depth },
                Layered layered => layered with { Depth = depth },
                Heic heic => heic with { Depth = depth },
                Dng or Jpeg or GainMap or Bmp or Targa => this,
            }
            : this;

    public bool SupportsLayers => this is Exr { HasLayers: true } or Layered;

    internal bool UsesGrade => this is not Dng && (this is not Layered layered || layered.Mode != LayeredMode.MattesOnly);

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

    // --- [LAYERS]

    private static readonly Seq<RenderChannel> s_standard = toSeq(MatteKind.Items)
        .Map<RenderChannel>(static matte => new RenderChannel.Standard(matte.Channel))
        .Add(new RenderChannel.Standard(Rhino.Render.RenderWindow.StandardChannels.DistanceFromCamera));

    private static readonly Seq<RenderChannel> s_wireframes = [
        new RenderChannel.Standard(Rhino.Render.RenderWindow.StandardChannels.WireframePointsRGBA),
        new RenderChannel.Standard(Rhino.Render.RenderWindow.StandardChannels.WireframeIsocurvesRGBA),
        new RenderChannel.Standard(Rhino.Render.RenderWindow.StandardChannels.WireframeCurvesRGBA),
        new RenderChannel.Standard(Rhino.Render.RenderWindow.StandardChannels.WireframeAnnotationsRGBA),
    ];

    private static readonly Seq<RenderChannel> s_auxiliary = toSeq(GuideRole.Items).Map<RenderChannel>(static role => role.Channel) + s_wireframes;

    public Seq<LayerKey> Layers(EffectChain stack, Option<Seq<RenderChannel>> channels = default)
        => this switch {
            Exr { HasLayers: true } exr => Seq<LayerKey>(new LayerKey.Beauty(), new LayerKey.Raw())
                + Guides(channels.IfNone(s_standard), exr.Mattes, ids: exr.Reader.IsSome, inverse: true, position: exr.Position),
            Exr => Seq<LayerKey>(new LayerKey.Beauty()),
            Layered layered => TiffKeys(layered, stack)
                + Guides(channels.IfNone(s_standard), mattes: true, ids: layered.Mode != LayeredMode.MattesOnly,
                        inverse: layered.Mode != LayeredMode.MattesOnly, position: layered.Position && layered.Mode != LayeredMode.MattesOnly)
                    .Filter(key => layered.Mode != LayeredMode.MattesOnly
                        || key is LayerKey.Matte or LayerKey.Channel { Source: RenderChannel.Standard { Channel: Rhino.Render.RenderWindow.StandardChannels.DistanceFromCamera } })
                    .Add(new LayerKey.Raw()),
            Png or Tiff or Dng or Jpeg or Heic or GainMap or Bmp or Targa => Seq<LayerKey>(new LayerKey.Beauty()),
        };

    public Seq<LayerKey> IncludedLayers(EffectChain stack, Option<Seq<RenderChannel>> channels = default)
        => Layers(stack, channels).Filter(key => !SupportsLayers || !Omissions.Contains(key));

    internal Seq<LayerKey> UnavailableGuides(EffectChain stack, Seq<RenderChannel> channels)
        => IncludedLayers(stack).Filter(key => Supplies(key).Exists(channel => !channels.Exists(held => held == channel)));

    private static Seq<LayerKey> Guides(Seq<RenderChannel> available, bool mattes, bool ids, bool inverse, bool position)
        => available.Bind(channel => channel switch {
            RenderChannel.Standard { Channel: Rhino.Render.RenderWindow.StandardChannels.ObjectIds or Rhino.Render.RenderWindow.StandardChannels.MaterialIds } index =>
                (ids ? Seq<LayerKey>(new LayerKey.Channel(index)) : Seq<LayerKey>())
                + toSeq(MatteKind.Items).Filter(kind => mattes && kind.Channel == index.Channel).Map<LayerKey>(static kind => new LayerKey.Matte(kind)),
            RenderChannel.Standard { Channel: Rhino.Render.RenderWindow.StandardChannels.DistanceFromCamera } depth => [new LayerKey.Channel(depth),
                .. Conversions.Present<LayerKey>(inverse, new LayerKey.InverseDepth()).ToSeq(),
                .. Conversions.Present<LayerKey>(position, new LayerKey.Position()).ToSeq()],
            RenderChannel.Standard standard when s_auxiliary.Exists(held => held == standard) => Seq<LayerKey>(new LayerKey.Channel(standard)),
            RenderChannel.Standard or RenderChannel.Custom => [],
        });

    private static Seq<Effect> Films(EffectChain stack) => stack.Effects.Filter(effect => effect.Runs && effect.Kind.Stage != EffectStage.Formation && !stack.IsBase(effect));

    public long EstimatedBytes(PixelExtent extent, EffectChain stack, Option<Seq<RenderChannel>> channels = default) {
        int color = (AlphaChannel.IfNone(this is Layered) ? 4 : 3) * BitDepth.Bits;
        Seq<LayerKey> layers = IncludedLayers(stack, channels);
        int bits = this switch {
            Exr { HasLayers: true } => layers.Sum(layer => layer switch {
                LayerKey.Beauty => color,
                LayerKey.Raw or LayerKey.Matte => 4 * BitDepth.Bits,
                LayerKey.Position => 3 * OutputDepth.Float32.Bits,
                LayerKey.Channel { Source: var source } when s_wireframes.Exists(held => held == source) => 4 * BitDepth.Bits,
                LayerKey.Channel { Source: RenderChannel.Standard { Channel: Rhino.Render.RenderWindow.StandardChannels.NormalXYZ } source } =>
                    source.Components.Count * OutputDepth.Float32.Bits,
                LayerKey.Channel { Source: RenderChannel.Standard { Channel: Rhino.Render.RenderWindow.StandardChannels.AlbedoRGB } source } =>
                    source.Components.Count * BitDepth.Bits,
                LayerKey.Channel or LayerKey.InverseDepth => OutputDepth.Float32.Bits,
                LayerKey.Stage or LayerKey.Effect => color,
            }),
            Layered => color * (1 + layers.Count),
            Bmp { Alpha: true } => 32,
            Bmp => 24,
            Png or Tiff or Exr or Dng or Jpeg or Heic or GainMap or Targa => color,
        };
        return long.CreateSaturating(((Int128)extent.Width * extent.Height * bits + 7) / 8);
    }

    // --- [PUBLICATION]

    public Fin<StagedFile> Staged(FramePrint print, EffectChain stack, Seq<NamePart> parts = default, Option<double> density = default,
        Option<UnitSystem> printUnit = default)
        => from valid in Fault.Unless(OfferedDepths.Exists(offered => offered == BitDepth), DarkroomReason.ColorDepth, BitDepth)
           from extension in Extension
           from camera in print.Window.Map(print.Camera.Cropped).IfNone(() => print.Camera)
           select new FrameSave.Encoded(extension, (_, stream) => Metadata(print.Document, Some(camera), density, printUnit)
               .Bind(metadata => Write(print, stack, metadata, stream))) { Parts = parts }.Staged(print.Frame);

    private IO<Unit> Write(FramePrint print, EffectChain stack, FileMetadata metadata, Stream stream) {
        IO<Unit> Encode(IO<ImageFile> image) => image.Bind(file => file.Write(metadata, stream));
        IO<ImageFile> Packed(RasterCodec codec) => Rendered(print, stack)
            .Map<ImageFile>(pixels => new ImageFile.Raster(pixels, AlphaChannel == Some(true), codec));

        return this switch {
            Exr exr => Encode(ExrDocument(print, stack, exr)),
            Layered layered => Encode(TiffDocument(print, stack, layered)),
            Png => Encode(Packed(new RasterCodec.Png(Wide: BitDepth == OutputDepth.UInt16))),
            Jpeg { Quality: var quality } => Encode(IO.lift(RasterCodec.Jpeg.Validated(quality, JpegColor.Ratio420)).Bind(Packed)),
            Bmp => Encode(Packed(new RasterCodec.Bmp())),
            Targa { RunLength: var runs } => Encode(Packed(new RasterCodec.Targa(runs))),
            Tiff { Alpha: var alpha } => Encode(Rendered(print, stack).Map<ImageFile>(pixels => new ImageFile.Tiff(pixels, BitDepth, alpha))),
            Dng => Encode(
                from pixels in Rendered(print, stack)
                from camera in IO.lift(print.Camera.Imaging)
                from plugIn in IO.lift(static () => Session.PlugIn)
                select (ImageFile)new ImageFile.Dng(pixels, plugIn.Name, None, camera.Focus.Map(static focus => focus.FocalLength),
                    camera.Focus.Map(static focus => (float)focus.FNumber))),
            GainMap { Container: var container, Quality: var quality } => Rendered(print, stack)
                .Bind(pixels => new GainMapImage(pixels, container, quality).Write(metadata, stream)),
            Heic heic => Rendered(print, stack)
                .Bind(pixels => ImageDestination.Write(pixels, UTTypes.Heic,
                    heic.Depth == OutputDepth.UInt10 ? CGImageDestinationOptionsKeys.EncodeToIsoHdr : CGImageDestinationOptionsKeys.EncodeToSdr, heic.Quality, metadata, stream)),
        };
    }

    internal static IO<FileMetadata> Metadata(RhinoDoc doc, Option<CameraView> camera = default, Option<double> density = default,
        Option<UnitSystem> printUnit = default)
        => from plugIn in IO.lift(static () => Session.PlugIn)
           from product in IO.lift(static () => Session.Product)
           from settings in (from dots in density from units in printUnit select (Density: dots, Unit: units)).Map(IO.pure)
               .IfNone(() => RenderSettingsSource.Read(doc, source => IO.lift(() => (Density: density.IfNone(source.ImageDpi),
                   Unit: printUnit.IfNone(source.ImageUnitSystem)))))
           from created in IO.lift(static () => DarkroomPlugIn.Clock.GetLocalNow())
           from encoded in IO.lift(camera.Traverse(static view => s_camera.Encode(view)
               .Map(static stored => Encoding.UTF8.GetString(stored.Bytes.Span))).As())
           let fields = toMap(Seq((nameof(PlugIn.Version), plugIn.Version), (nameof(PlugIn.Id), product.ToString("D", CultureInfo.InvariantCulture)),
               (nameof(RenderSettings.ImageUnitSystem), settings.Unit.ToString())))
           select new FileMetadata(plugIn.Name, created, settings.Density, encoded.Fold(fields, static (held, view) => held.Add(nameof(CameraView), view)));

    // --- [RENDERING]

    private IO<PixelFrame> Rendered(FramePrint print, EffectChain stack) {
        EffectChain grade = UsesGrade ? stack : EffectChain.Empty;
        Option<DisplayDevice> display = this switch {
            GainMap => Some(DisplayDevice.Rec2100PqHdr),
            Heic heic => Some(heic.Depth == OutputDepth.UInt10 ? DisplayDevice.Rec2100PqHdr : DisplayDevice.Srgb),
            Png or Tiff or Exr or Dng or Layered or Jpeg or Bmp or Targa => None,
        };
        bool formed = BitDepth.Levels.IsSome;
        return from prepared in Prepared(print, formed ? grade : grade.Through(EffectStage.SceneLight), BitDepth, display)
               let graph = prepared.Graph
               from pass in IO.lift(formed ? Formed(graph.Root, graph.Context, grade.Formation) : (graph.Root, graph.Context.Encoding))
               let encoding = display.Map(static held => held.Encoding).IfNone(pass.Encoding)
               from pixels in Raster(print.Window, prepared.Pixels, Converted(pass.Pass, pass.Encoding, encoding), encoding)
               select pixels;
    }

    internal IO<PixelFrame> Proof(FramePrint print, EffectChain stack, LayerKey key, Option<DifferenceGain> difference = default)
        => (this, key) switch {
            (Exr exr, LayerKey.Beauty or LayerKey.Raw) => Prepared(print, stack.Through(EffectStage.SceneLight), exr.Depth)
                .Bind(prepared => ExrPicture(print.Window, prepared.Pixels, prepared.Graph, key)),
            (Layered layered, LayerKey.Effect effect) when difference.IsSome =>
                from gain in IO.lift(difference.ToFin(Fault.Of(DarkroomReason.Missing, effect)))
                from prepared in Prepared(print, stack, layered.Depth)
                from current in IO.lift(prepared.Graph.Until(effect.Id))
                from previous in IO.lift(current.Without(effect.Id))
                from before in IO.lift(Formed(previous.Root, previous.Context, stack.Formation))
                from after in IO.lift(Formed(current.Root, current.Context, stack.Formation))
                let brighter = Converted(after.Pass, after.Encoding, ColorEncoding.Srgb)
                let reference = Converted(before.Pass, before.Encoding, ColorEncoding.Srgb)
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
            (_, LayerKey.Matte or LayerKey.InverseDepth or LayerKey.Position or LayerKey.Channel) => GuideProof(print, stack, key),
            _ => Rendered(print, stack),
        };

    private static IO<(EffectGraph Graph, FramePixels Pixels)> Prepared(FramePrint print, EffectChain stack, OutputDepth depth, Option<DisplayDevice> display = default)
        => DarkroomEffect.Definition.Run(Some(print.Document), stack)
            .Bind(run => (run with {
                Time = print.Time,
                Camera = print.Camera,
                PreviousCamera = print.PreviousCamera,
                Depth = depth,
                Display = display.IfNone(run.Display)
            }).Prepared(print.Frame));

    private static Fin<(PixelPass Pass, ColorEncoding Encoding)> Formed(PixelPass pass, EffectContext context, ImageFormation formation)
        => context.Formed
            ? (pass, context.Encoding)
            : formation.Pass(pass, context).Bind(result => result.Match<Fin<(PixelPass, ColorEncoding)>>(
                Some: formed => formed switch {
                    EffectResult.Picture picture => (picture.Pass, formation.Shown(context.Display).Encoding),
                    EffectResult.Light or EffectResult.Layer or EffectResult.Movement => Fault.Of(RhinoReason.Unsupported, formed),
                },
                None: () => (pass, context.Encoding)));

    private static PixelPass Converted(PixelPass pass, ColorEncoding source, ColorEncoding target) => source == target ? pass : new PixelPass.Point(pass, source.To(target));

    private static IO<PixelFrame> Raster(Option<Rectangle> window, FramePixels pixels, PixelPass pass, ColorEncoding encoding)
        => from bounds in IO.lift(window.Traverse(static region => PixelExtent.Validated(region.Width, region.Height)).As())
           let cropped = window.Filter(region => region != new Rectangle(System.Drawing.Point.Empty, new Size(pixels.Extent.Width, pixels.Extent.Height)))
               .Fold(pass, static (source, region) => new PixelPass.Filtered(source, new ImageFilter.Crop(region)))
           from rendered in PassEncoder.Rendered(cropped, pixels with { Extent = bounds.IfNone(pixels.Extent) })
           select rendered.As(rendered.Content.Encoded(Some(encoding)));

    private static IO<ImageFile> ExrDocument(FramePrint print, EffectChain stack, Exr exr)
        => from prepared in Prepared(print, stack.Through(EffectStage.SceneLight), exr.Depth)
           let graph = prepared.Graph
           let naming = exr.Reader.IfNone(LayerReader.Blender).Naming
           from pictures in exr.IncludedLayers(stack, Some(Seq<RenderChannel>())).MapM(key => ExrPicture(print.Window, prepared.Pixels, graph, key)
               .Map(pixels => key is LayerKey.Raw
                   ? new ExrLayer<PixelFrame>(key.Title(stack, CultureInfo.InvariantCulture), pixels, ExrChannels.Rgba)
                   : exr.HasLayers ? naming.Beauty(pixels, exr.Alpha) : new ExrLayer<PixelFrame>(None, pixels, exr.Alpha ? ExrChannels.Rgba : ExrChannels.Rgb)))
           from guides in exr.AvailableGuides(print, stack, graph.Start.Working)
           let extra = guides.Bind(static row => row.Planes.Map(static plane => plane.Layer) + row.Mattes.Map(static matte => matte.Layers).IfNone([]))
           select (ImageFile)new ImageFile.Exr(pictures + extra, exr.Depth, exr.Codec, Multipart: exr.Reader.IsSome);

    private static IO<PixelFrame> ExrPicture(Option<Rectangle> window, FramePixels pixels, EffectGraph graph, LayerKey key)
        => Raster(window, pixels, key is LayerKey.Raw ? new PixelPass.Frame() : Converted(graph.Root, graph.Context.Encoding, graph.Start.Encoding),
            graph.Start.Encoding);

    private static IO<ImageFile> TiffDocument(FramePrint print, EffectChain stack, Layered layered)
        => from prepared in Prepared(print, layered.Mode == LayeredMode.MattesOnly ? EffectChain.Empty : stack, layered.Depth)
           let graph = prepared.Graph
           let display = layered.Depth.Levels.IsSome
           let formation = stack.Formation
           let encoding = TiffEncoding(layered, formation, graph.Start.Display, graph.Start.Encoding)
           let images = TiffImages(layered, stack, graph).Filter(row => !layered.Omitted.Contains(row.Key)).Strict()
           let visible = images.Filter(row => display
                   ? (row.Key is LayerKey.Stage { Value: var stage } && stage == EffectStage.Display) || row.Key is LayerKey.Effect
                   : (row.Key is LayerKey.Stage { Value: var light } && light == EffectStage.SceneLight) || (row.Key is LayerKey.Effect && !row.Context.Formed))
               .Last.Map(static row => row.Key) || images.Last.Map(static row => row.Key)
           from pictures in images.MapM(row =>
               from pixels in TiffPicture(print, formation, prepared.Pixels, row, display, encoding)
               select (DocumentLayer)new DocumentLayer.Raster(row.Key.Title(stack, CultureInfo.InvariantCulture), pixels, BlendingMode.Normal, 1f, visible == Some(row.Key)))
           from guides in layered.AvailableGuides(print, stack, graph.Start.Working)
           from sheets in TiffGuides(guides, graph.Start.Encoding, encoding)
           from file in ImageFile.Document.From(layered.Depth, pictures + sheets, static (pass, extent) => PassEncoder.Rendered(pass, extent))
           select (ImageFile)file;

    private static Seq<(LayerKey Key, PixelPass Pass, EffectContext Context)> TiffImages(Layered target, EffectChain stack, EffectGraph graph) {
        (PixelPass light, EffectContext context) = graph.LightStep;
        HashMap<Guid, (PixelPass Pass, EffectContext Context)> steps = toHashMap(graph.Steps.Map(static step => (step.Effect.Id, (Pass: step.Mixed, step.Context))));
        return TiffKeys(target, stack).Choose(key => key switch {
            LayerKey.Effect effect => steps.Find(effect.Id).Map(step => (Key: key, step.Pass, step.Context)),
            LayerKey.Stage { Value: var stage } when stage == EffectStage.Display => Some((Key: key, Pass: graph.Root, graph.Context)),
            LayerKey.Stage => Some((Key: key, Pass: light, Context: context)),
            LayerKey.Beauty or LayerKey.Raw or LayerKey.Channel or LayerKey.Matte or LayerKey.InverseDepth or LayerKey.Position =>
                Option<(LayerKey Key, PixelPass Pass, EffectContext Context)>.None,
        })
            .Add((new LayerKey.Raw(), new PixelPass.Frame(), graph.Start));
    }

    private static Seq<LayerKey> TiffKeys(Layered target, EffectChain stack)
        => target.Mode.Map(byEffect: Films(stack).Map<LayerKey>(static effect => new LayerKey.Effect(effect.Id)),
            byStage: Seq<LayerKey>(new LayerKey.Stage(EffectStage.Display), new LayerKey.Stage(EffectStage.SceneLight)), mattesOnly: Seq<LayerKey>());

    private static ColorEncoding TiffEncoding(Layered target, ImageFormation formation, DisplayDevice display, ColorEncoding source)
        => target.Depth.Levels.IsSome ? formation.Shown(display).Encoding : source;

    private static IO<PixelFrame> TiffPicture(FramePrint print, ImageFormation formation, FramePixels source,
        (LayerKey Key, PixelPass Pass, EffectContext Context) row, bool display, ColorEncoding encoding)
        => IO.lift(((display && row.Key is LayerKey.Effect) || (row.Key is LayerKey.Stage { Value: var stage } && stage == EffectStage.Display))
               ? Formed(row.Pass, row.Context, formation) : (row.Pass, row.Context.Encoding))
            .Bind(pass => Raster(print.Window, source, Converted(pass.Pass, pass.Encoding, encoding), encoding));

    private IO<PixelFrame> GuideProof(FramePrint print, EffectChain stack, LayerKey key)
        => from run in DarkroomEffect.Definition.Run(Some(print.Document), stack)
           from guides in GuidePictures(print, run.Working, [key])
           from pixels in IO.lift(guides.Head.Bind(static row => row.Planes.Head.Map(static plane => plane.Layer)
               || row.Mattes.Bind(static matte => matte.Layers.Head)).Map(static layer => layer.Pixels).ToFin(Fault.Of(DarkroomReason.Missing, key)))
           let source = new ColorEncoding(run.Working, new Transfer.Linear())
           from shown in this is Layered layered
               ? TiffGuidePixels(pixels, source, TiffEncoding(layered, stack.Formation, run.Display, source))
               : IO.pure(pixels.Content is PixelContent.Colors { Stated.IsNone: true } ? pixels.As(pixels.Content.Encoded(source)) : pixels)
           select shown;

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

    private sealed record GuidePicturesByChannel(Seq<(ExrLayer<PixelFrame> Layer, LayerKey Key)> Planes,
        Option<(LayerKey.Matte Key, Seq<ExrLayer<PixelFrame>> Layers)> Mattes);

    private IO<Seq<GuidePicturesByChannel>> AvailableGuides(FramePrint print, EffectChain stack, Gamut working)
        => SupportsLayers ? print.Frame.Channels.Bind(available => GuidePictures(print, working, IncludedLayers(stack, Some(s_auxiliary.Filter(available.Holds)))))
            : IO.pure(Seq<GuidePicturesByChannel>());

    private IO<Seq<GuidePicturesByChannel>> GuidePictures(FramePrint print, Gamut working, Seq<LayerKey> keys) {
        LayerReader reader = this is Exr exr ? exr.Reader.IfNone(LayerReader.Blender) : LayerReader.Blender;
        Seq<RenderChannel> channels = keys.Choose(Supplies).Distinct().Strict();
        Seq<LayerKey.Matte> mattes = toSeq(keys.OfType<LayerKey.Matte>()).Strict();
        HashSet<LayerKey> selected = toHashSet(keys);
        return channels.IsEmpty ? IO.pure(Seq<GuidePicturesByChannel>()) : new FrameLayers(print.Document, print.Camera) {
            Naming = reader.Naming,
            ViewSpace = reader.View,
            Position = selected.Contains(new LayerKey.Position()),
            Mattes = mattes.Map(static matte => matte.Kind.Channel),
            Working = working,
            Region = print.Window,
        }.Read(print.Frame, Some(channels), (source, kind) => selected.Contains(PlaneKey(source, kind))).Map(rows => rows.Map(row => new GuidePicturesByChannel(
            row.Planes.Map(plane => (Layer: plane.Layer with { Pixels = Rebased(plane.Layer.Pixels) }, Key: PlaneKey(row.Source, plane.Kind))),
            mattes.Find(matte => matte.Kind.Channel == row.Source.Channel && !row.Mattes.IsEmpty)
                .Map(key => (Key: key, Layers: row.Mattes.Map(static layer => layer with { Pixels = Rebased(layer.Pixels) }))))));
    }

    private static IO<Seq<DocumentLayer>> TiffGuides(Seq<GuidePicturesByChannel> guides, ColorEncoding source, ColorEncoding encoding)
        => guides.MapM(row =>
            from mattes in row.Mattes.Traverse(matte => matte.Layers.MapM(layer => TiffGuide(layer, matte.Key, source, encoding)).Map<DocumentLayer>(layers =>
                new DocumentLayer.Folder(matte.Key.Title(EffectChain.Empty, CultureInfo.InvariantCulture), None, 1f, Visible: false, Open: false, layers))).As()
            from planes in row.Planes.MapM(plane => TiffGuide(plane.Layer, plane.Key, source, encoding))
            select planes + mattes.ToSeq()).Map(static layers => layers.Flatten());

    private static IO<DocumentLayer> TiffGuide(ExrLayer<PixelFrame> layer, LayerKey key, ColorEncoding source, ColorEncoding encoding)
        => TiffGuidePixels(layer.Pixels, source, encoding)
            .Map<DocumentLayer>(pixels => new DocumentLayer.Raster(key is LayerKey.Channel {
                Source: RenderChannel.Standard {
                    Channel: Rhino.Render.RenderWindow.StandardChannels.DistanceFromCamera
                }
            }
                ? key.Title(EffectChain.Empty, CultureInfo.InvariantCulture)
                : layer.Name.IfNone(() => key.Title(EffectChain.Empty, CultureInfo.InvariantCulture)),
                pixels, BlendingMode.Normal, 1f, Visible: false));

    private static IO<PixelFrame> TiffGuidePixels(PixelFrame source, ColorEncoding input, ColorEncoding output)
        => source.Content is not PixelContent.Colors ? IO.pure(source)
            : input == output ? IO.pure(source.As(source.Content.Encoded(output)))
            : PassEncoder.Rendered(Converted(PixelPass.Of(source), input, output), source.Size)
                .Map(pixels => pixels.As(pixels.Content.Encoded(output)));

    private static PixelFrame Rebased(PixelFrame pixels)
        => pixels.Origin == System.Drawing.Point.Empty && pixels.Size == pixels.Extent ? pixels
            : new PixelFrame(System.Drawing.Point.Empty, pixels.Size, pixels.Size, pixels.Content, block => pixels.Block.CopyTo(block));
}
