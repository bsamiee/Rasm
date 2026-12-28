using System.Drawing;
using System.Globalization;
using System.Text;
using Darkroom.Grading;
using ImageIO;
using Rasm.Editing.Properties;
using Rasm.Imaging;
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
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.PlugIns;
using Rhino.Render;
using UniformTypeIdentifiers;

namespace Darkroom.Output.Formats;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record OutputTarget {
    public Guid Recipe { get; init; }

    private static readonly StoreCodec<CameraView> s_camera = DictionaryCodec.Info<CameraView>();
    private static readonly Seq<RenderChannel> s_standard = toSeq(MatteKind.Items)
        .Map<RenderChannel>(static matte => new RenderChannel.Standard(matte.Channel))
        .Add(new RenderChannel.Standard(RenderWindow.StandardChannels.DistanceFromCamera));

    private static readonly Seq<RenderChannel> s_auxiliary = toSeq(GuideRole.Items).Map<RenderChannel>(static role => role.Channel)
        + RenderChannel.Standards.Filter(static channel => channel.Wireframe).Map<RenderChannel>(static channel => channel);

    // --- [FORMATS]

    internal sealed record Png(bool Alpha = false) : OutputTarget, IDomains<Png> {
        public static Seq<DomainRule<Png>> Domains { get; } = [DomainRule.Of(static (Png target) => target.Depth, static target => target.OfferedDepths)];
        public OutputDepth Depth { get; init; } = OutputDepth.UInt8;
    }

    internal sealed record Tiff(OutputDepth Depth, bool Alpha = false) : OutputTarget, IDomains<Tiff> {
        public static Seq<DomainRule<Tiff>> Domains { get; } = [DomainRule.Of(static (Tiff target) => target.Depth, static target => target.OfferedDepths)];
    }

    internal sealed record Exr(OutputDepth Depth, bool Alpha = false) : OutputTarget, IDomains<Exr> {
        internal static FileExtension Suffix { get; } = FileExtension.Create(ImageFormat.Exr.Extension);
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
        public static Seq<DomainRule<Jpeg>> Domains { get; } = [DomainRule.Of(static (Jpeg target) => target.Quality, static _ => JpegCodec.Qualities)];
    }

    internal sealed record Heic(int Quality = 95) : OutputTarget, IDomains<Heic> {
        public static Seq<DomainRule<Heic>> Domains { get; } = [
            DomainRule.Of(static (Heic target) => target.Quality, static _ => JpegCodec.Qualities),
            DomainRule.Of(static (Heic target) => target.Depth, static target => target.OfferedDepths),
        ];

        public OutputDepth Depth { get; init; } = OutputDepth.UInt8;
    }

    internal sealed record GainMap(GainMapContainer Container, int Quality = 90) : OutputTarget, IDomains<GainMap> {
        public static Seq<DomainRule<GainMap>> Domains { get; } = [DomainRule.Of(static (GainMap target) => target.Quality, static _ => JpegCodec.Qualities)];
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

    private (string Suffix, Seq<OutputDepth> Depths) Capabilities
        => this switch {
            Png => (ImageFormat.Png.Extension, ImageFormat.Png.Depths),
            Tiff => (ImageFormat.Tiff.Extension, ImageFormat.Tiff.Depths.Filter(static depth => depth != OutputDepth.Bit).Strict()),
            Exr => (ImageFormat.Exr.Extension, ImageFormat.Exr.Depths),
            Dng => (ImageFormat.Dng.Extension, ImageFormat.Dng.Depths),
            Layered => (ImageFormat.Tiff.Extension, Rasm.Imaging.Files.ImageFile.Document.Depths),
            Jpeg => (ImageFormat.Jpeg.Extension, ImageFormat.Jpeg.Depths),
            Heic => (GainMapContainer.Heic.Extension, [OutputDepth.UInt8, OutputDepth.UInt10]),
            GainMap map => (map.Container.Extension, [OutputDepth.UInt16]),
            Bmp => (ImageFormat.Bmp.Extension, ImageFormat.Bmp.Depths),
            Targa => (ImageFormat.Targa.Extension, ImageFormat.Targa.Depths),
        };

    public Fin<FileExtension> Extension => FileExtension.From(Capabilities.Suffix);

    public string Title(CultureInfo culture)
        => this switch {
            Layered => Wording.Write(culture, "Files.Format.Layered"),
            GainMap { Container: var container } => Wording.Write(culture,
                container == GainMapContainer.Heic ? "Files.Format.HeicGainMap" : "Files.Format.JpegGainMap"),
            Targa => nameof(Targa),
            Png or Tiff or Exr or Dng or Jpeg or Heic or Bmp => GetType().Name.ToUpperInvariant(),
        };

    // --- [EDITS]

    public Seq<OutputDepth> OfferedDepths => Capabilities.Depths;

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

    public OutputTarget Retyped(OutputTarget kind)
        => Format() == kind.Format() ? this : AlphaChannel.Fold(kind.WithDepth(BitDepth), static (fitted, alpha) => fitted.WithAlpha(alpha)) with { Recipe = Recipe };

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

    internal bool UsesGrade => this is not Dng && (this is not Layered layered || layered.Mode != LayeredMode.MattesOnly);

    // --- [LAYERS]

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

    // --- [PUBLICATION]

    public Fin<StagedFile> Staged(RenderedView print, EffectChain stack, Seq<NamePart> parts = default, Option<PrintResolution> resolution = default)
        => Encoder(print, stack, resolution).Map(encoded => (encoded with { Parts = parts }).Staged(print.Frame));

    internal Fin<BlobSource> Source(RenderedView print, EffectChain stack, PrintResolution resolution)
        => Encoder(print, stack, Some(resolution)).Map<BlobSource>(encoded => new BlobSource.Writer(stream => encoded.Encode(print.Frame, stream)));

    private Fin<FrameSave.Encoded> Encoder(RenderedView print, EffectChain stack, Option<PrintResolution> stated)
        => from valid in Fault.Unless(OfferedDepths.Exists(offered => offered == BitDepth), FinishingReason.ColorDepth, BitDepth)
           from extension in Extension
           from camera in print.Window.Map(print.Camera.Cropped).IfNone(() => print.Camera)
           select new FrameSave.Encoded(extension, (_, stream) =>
               from resolution in stated.Match(Some: IO.pure, None: () => Resolution(print.Document))
               from metadata in Metadata(print.Document, Some(camera), Some(resolution))
               from written in Write(print, stack, resolution.Paper(print.Camera.Pixels).Map(static paper => paper.Width), metadata, stream)
               select written);

    private static IO<PrintResolution> Resolution(RhinoDoc doc) => RenderSettingsSource.Read(doc, static settings => IO.lift(() => PrintResolution.Of(settings)));

    private IO<Unit> Write(RenderedView print, EffectChain stack, Option<UnitsNet.Length> width, FileMetadata metadata, Stream stream) {
        IO<Unit> Encode(Rasm.Imaging.Files.ImageFile file) => file.Write(metadata, stream);
        IO<Unit> Picture(Func<PixelFrame, IO<Unit>> encode) => Rendered(print, stack, width).Bind(encode);
        return this switch {
            Exr exr => ExrDocument(print, stack, width, exr).Bind(Encode),
            Layered layered => TiffDocument(print, stack, width, layered).Bind(Encode),
            Png png => Picture(pixels => Encode(new Rasm.Imaging.Files.ImageFile.Png(pixels, png.Depth, png.Alpha))),
            Jpeg jpeg => IO.lift(JpegCodec.Validated(jpeg.Quality, JpegColor.Ratio420)).Bind(codec => Picture(pixels => Encode(new Rasm.Imaging.Files.ImageFile.Jpeg(pixels, codec)))),
            Bmp bmp => Picture(pixels => Encode(new Rasm.Imaging.Files.ImageFile.Bmp(pixels, bmp.Alpha))),
            Targa targa => Picture(pixels => Encode(new Rasm.Imaging.Files.ImageFile.Targa(pixels, targa.Alpha, targa.RunLength))),
            Tiff tiff => Picture(pixels => Encode(new Rasm.Imaging.Files.ImageFile.Tiff(pixels, tiff.Depth, tiff.Alpha))),
            Dng => IO.lift(print.Camera.Imaging).Bind(camera => Picture(pixels => Encode(new Rasm.Imaging.Files.ImageFile.Dng(pixels, metadata.Software.IfNone(nameof(DarkroomPlugIn)), None,
                camera.Focus.Map(static focus => focus.FocalLength), camera.Focus.Map(static focus => (float)focus.FNumber))))),
            GainMap map => Picture(pixels => new GainMapImage(pixels, map.Container, map.Quality).Write(metadata, stream)),
            Heic heic => Picture(pixels => ImageDestination.Write(pixels, UTTypes.Heic,
                heic.Depth == OutputDepth.UInt10 ? CGImageDestinationOptionsKeys.EncodeToIsoHdr : CGImageDestinationOptionsKeys.EncodeToSdr, heic.Quality, metadata, stream)),
        };
    }

    internal static IO<FileMetadata> Metadata(RhinoDoc doc, Option<CameraView> camera = default, Option<PrintResolution> stated = default)
        => from plugIn in IO.lift(static () => Session.PlugIn)
           from product in IO.lift(static () => Session.Product)
           from resolution in stated.Match(Some: IO.pure, None: () => Resolution(doc))
           from created in IO.lift(static () => DarkroomPlugIn.Clock.GetLocalNow())
           from encoded in IO.lift(camera.Traverse(static view => s_camera.Encode(view)
               .Map(static stored => Encoding.UTF8.GetString(stored.Bytes.Span))).As())
           let fields = toMap(Seq((nameof(PlugIn.Version), plugIn.Version), (nameof(PlugIn.Id), product.ToString("D", CultureInfo.InvariantCulture)),
               (nameof(Rhino.Render.RenderSettings.ImageUnitSystem), resolution.Unit.ToString())))
           select new FileMetadata(plugIn.Name, created, resolution.PerInch, encoded.Fold(fields, static (held, view) => held.Add(nameof(CameraView), view)));

    // --- [RENDERING]

    private IO<PixelFrame> Rendered(RenderedView print, EffectChain stack, Option<UnitsNet.Length> width) {
        EffectChain grade = UsesGrade ? stack : EffectChain.Empty;
        Option<DisplayDevice> display = this switch {
            GainMap => Some(DisplayDevice.Rec2100PqHdr),
            Heic heic => Some(heic.Depth == OutputDepth.UInt10 ? DisplayDevice.Rec2100PqHdr : DisplayDevice.Srgb),
            Targa => Some(DisplayDevice.Srgb),
            Png or Tiff or Exr or Dng or Layered or Jpeg or Bmp => None,
        };
        bool formed = BitDepth.Levels.IsSome;
        return from prepared in Prepared(print, formed ? grade : grade.Through(EffectStage.SceneLight), width, BitDepth, display)
               let graph = prepared.Graph
               from pass in IO.lift(formed ? Formed(graph.Root, graph.Context, grade.Formation) : (graph.Root, graph.Context.Encoding))
               let encoding = display.Map(static held => held.Encoding).IfNone(pass.Encoding)
               from pixels in Raster(print.Window, prepared.Pixels, pass.Pass.Converted(pass.Encoding, encoding), encoding)
               select pixels;
    }

    private static IO<(EffectGraph Graph, FramePixels Pixels)> Prepared(RenderedView print, EffectChain stack, Option<UnitsNet.Length> width, OutputDepth depth,
        Option<DisplayDevice> display = default)
        => GradeEffect.Definition.Run(Some(print.Document), stack)
            .Bind(run => (run with {
                Time = print.Time,
                Camera = print.Camera,
                PreviousCamera = print.PreviousCamera,
                PrintWidth = width,
                Depth = depth,
                Display = display.IfNone(run.Display)
            }).Prepared(print.Frame));

    private static Fin<(Picture Pass, ColorEncoding Encoding)> Formed(Picture pass, EffectContext context, ImageFormation formation)
        => context.Formed
            ? (pass, context.Encoding)
            : formation.Pass(pass, context).Bind(result => result.Match<Fin<(Picture, ColorEncoding)>>(
                Some: formed => formed switch {
                    EffectResult.Replacement picture => (picture.Pass, formation.Shown(context.Display).Encoding),
                    EffectResult.Light or EffectResult.Layer or EffectResult.Movement => Fault.Of(RhinoReason.Unsupported, formed),
                },
                None: () => (pass, context.Encoding)));

    private static IO<PixelFrame> Raster(Option<Rectangle> window, FramePixels pixels, Picture pass, ColorEncoding encoding)
        => from bounds in IO.lift(window.Traverse(static region => PixelExtent.Validated(region.Width, region.Height)).As())
           let cropped = window.Filter(region => region != new Rectangle(System.Drawing.Point.Empty, new Size(pixels.Extent.Width, pixels.Extent.Height)))
               .Fold(pass, static (source, region) => new Picture.Filtered(source, new ImageFilter.Crop(region)))
           from renderer in GradeEffect.Renderer
           from rendered in renderer.Rendered(cropped, pixels with { Extent = bounds.IfNone(pixels.Extent) })
           select rendered.As(rendered.Content.Encoded(Some(encoding)));

    // --- [LAYER_PICTURES]

    internal IO<PixelFrame> Proof(RenderedView print, EffectChain stack, Option<UnitsNet.Length> width, LayerKey key, Option<DifferenceGain> difference = default) {
        return (this, key) switch {
            (Exr exr, LayerKey.Beauty or LayerKey.Raw) => Prepared(print, stack.Through(EffectStage.SceneLight), width, exr.Depth)
                .Bind(prepared => ExrPicture(print.Window, prepared.Pixels, prepared.Graph, key)),
            (Layered layered, LayerKey.Effect effect) when difference.IsSome =>
                from gain in IO.lift(difference.ToFin(Fault.Of(FinishingReason.Missing, effect)))
                from prepared in Prepared(print, stack, width, layered.Depth)
                from current in IO.lift(prepared.Graph.Until(effect.Id))
                from previous in IO.lift(current.Without(effect.Id))
                from before in IO.lift(Formed(previous.Root, previous.Context, stack.Formation))
                from after in IO.lift(Formed(current.Root, current.Context, stack.Formation))
                let brighter = after.Pass.Converted(after.Encoding, ColorEncoding.Srgb)
                let reference = before.Pass.Converted(before.Encoding, ColorEncoding.Srgb)
                let pass = new Picture.Positional(brighter, new PositionalOperation.Difference(new Picture.Retained(reference), gain))
                from pixels in Raster(print.Window, prepared.Pixels, pass, ColorEncoding.Srgb)
                select pixels,
            (Layered layered, LayerKey.Raw or LayerKey.Effect or LayerKey.Stage) =>
                from prepared in Prepared(print, layered.Mode == LayeredMode.MattesOnly ? EffectChain.Empty : stack, width, layered.Depth)
                let graph = prepared.Graph
                let formed = layered.Depth.Levels.IsSome
                let encoding = TiffEncoding(layered, stack.Formation, graph.Start.Display, graph.Start.Encoding)
                from row in IO.lift(TiffImages(layered, stack, graph).Find(row => row.Key == key).ToFin(Fault.Of(FinishingReason.Missing, key)))
                from pixels in TiffPicture(print, stack.Formation, prepared.Pixels, row, formed, encoding)
                select pixels,
            (_, LayerKey.Matte or LayerKey.InverseDepth or LayerKey.Position or LayerKey.Channel) => GuideProof(),
            _ => Rendered(print, stack, width),
        };

        IO<PixelFrame> GuideProof()
            => from run in GradeEffect.Definition.Run(Some(print.Document), stack)
               let working = print.Frame switch { GradedFrame kept => kept.Working, FrameSource source => source.Working, _ => run.Working }
               from guides in GuidePictures(print, working, [key])
               from pixels in IO.lift(guides.Head.Bind(static row => row.Planes.Head.Map(static plane => plane.Layer) | row.Mattes.Head)
                   .Map(static layer => layer.Pixels).ToFin(Fault.Of(FinishingReason.Missing, key)))
               let source = new ColorEncoding(working, new Transfer.Linear())
               from shown in this is Layered layered
                   ? TiffGuidePixels(pixels, source, TiffEncoding(layered, stack.Formation, run.Display, source))
                   : IO.pure(pixels.Content is PixelContent.Colors { Stated.IsNone: true } ? pixels.As(pixels.Content.Encoded(source)) : pixels)
               select shown;
    }

    private static IO<Rasm.Imaging.Files.ImageFile> ExrDocument(RenderedView print, EffectChain stack, Option<UnitsNet.Length> width, Exr exr)
        => from prepared in Prepared(print, stack.Through(EffectStage.SceneLight), width, exr.Depth)
           let graph = prepared.Graph
           let naming = exr.Reader.IfNone(LayerReader.Blender).Naming
           from pictures in exr.IncludedLayers(stack, Some(Seq<RenderChannel>())).MapM(key => ExrPicture(print.Window, prepared.Pixels, graph, key)
               .Map(pixels => key is LayerKey.Raw
                   ? new ExrLayer<PixelFrame>(key.Title(stack, CultureInfo.InvariantCulture), pixels, ExrChannels.Rgba)
                   : exr.HasLayers ? naming.Beauty(pixels, exr.Alpha) : new ExrLayer<PixelFrame>(None, pixels, exr.Alpha ? ExrChannels.Rgba : ExrChannels.Rgb)))
           from guides in exr.AvailableGuides(print, stack, graph.Start.Working)
           let extra = guides.Bind(static row => row.Planes.Map(static plane => plane.Layer) + row.Mattes)
           select (Rasm.Imaging.Files.ImageFile)new Rasm.Imaging.Files.ImageFile.Exr((pictures + extra).Map(static layer => layer.Map<PixelStream>(static pixels => pixels)).Strict(),
               exr.Depth, exr.Codec, Multipart: exr.Reader.IsSome);

    private static IO<PixelFrame> ExrPicture(Option<Rectangle> window, FramePixels pixels, EffectGraph graph, LayerKey key)
        => Raster(window, pixels, key is LayerKey.Raw ? new Picture.Frame() : graph.Root.Converted(graph.Context.Encoding, graph.Start.Encoding),
            graph.Start.Encoding);

    private static IO<Rasm.Imaging.Files.ImageFile> TiffDocument(RenderedView print, EffectChain stack, Option<UnitsNet.Length> width, Layered layered)
        => from prepared in Prepared(print, layered.Mode == LayeredMode.MattesOnly ? EffectChain.Empty : stack, width, layered.Depth)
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
           from renderer in GradeEffect.Renderer
           from file in Rasm.Imaging.Files.ImageFile.Document.From(layered.Depth, pictures + sheets, (pass, extent) => renderer.Rendered(pass, extent))
           select (Rasm.Imaging.Files.ImageFile)file;

    private static Seq<(LayerKey Key, Picture Pass, EffectContext Context)> TiffImages(Layered target, EffectChain stack, EffectGraph graph) {
        (Picture light, EffectContext context) = graph.LightStep;
        HashMap<Guid, (Picture Pass, EffectContext Context)> steps = toHashMap(graph.Steps.Map(static step => (step.Effect.Id, (Pass: step.Mixed, step.Context))));
        return target.Layers(stack, Some(Seq<RenderChannel>())).Choose(key => key switch {
            LayerKey.Effect effect => steps.Find(effect.Id).Map(step => (Key: key, step.Pass, step.Context)),
            LayerKey.Stage { Value: var stage } when stage == EffectStage.Display => Some((Key: key, Pass: graph.Root, graph.Context)),
            LayerKey.Stage => Some((Key: key, Pass: light, Context: context)),
            LayerKey.Raw => Some((Key: key, Pass: (Picture)new Picture.Frame(), Context: graph.Start)),
            LayerKey.Beauty or LayerKey.Channel or LayerKey.Matte or LayerKey.InverseDepth or LayerKey.Position =>
                Option<(LayerKey Key, Picture Pass, EffectContext Context)>.None,
        });
    }

    private static ColorEncoding TiffEncoding(Layered target, ImageFormation formation, DisplayDevice display, ColorEncoding source)
        => target.Depth.Levels.IsSome ? formation.Shown(display).Encoding : source;

    private static IO<PixelFrame> TiffPicture(RenderedView print, ImageFormation formation, FramePixels source,
        (LayerKey Key, Picture Pass, EffectContext Context) row, bool display, ColorEncoding encoding)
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

    private IO<Seq<FrameChannelLayers>> AvailableGuides(RenderedView print, EffectChain stack, Gamut working)
        => SupportsLayers ? print.Frame.Channels.Bind(available => GuidePictures(print, working, IncludedLayers(stack, Some(s_auxiliary.Filter(available.Holds)))))
            : IO.pure(Seq<FrameChannelLayers>());

    private IO<Seq<FrameChannelLayers>> GuidePictures(RenderedView print, Gamut working, Seq<LayerKey> keys) {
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
            : MetalRenderer.Default.Bind(renderer => renderer.Rendered(Picture.Of(source).Converted(input, output), source.Size))
                .Map(pixels => pixels.As(pixels.Content.Encoded(output)));
}
