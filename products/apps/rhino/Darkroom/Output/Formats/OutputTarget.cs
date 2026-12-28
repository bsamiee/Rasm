using System.Drawing;
using System.Globalization;
using System.Text;
using Darkroom.Grading;
using ImageIO;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Metal.Frames;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Editing.Properties;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rhino.PlugIns;
using Rhino;
using UniformTypeIdentifiers;

namespace Darkroom.Output.Formats;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed partial record OutputTarget {
    public Guid Recipe { get; init; }

    private static readonly StoreCodec<CameraView> s_camera = DictionaryCodec.Info<CameraView>();

    // --- [FORMATS]

    internal sealed record Png(bool Alpha = false) : OutputTarget, IDomains<Png> {
        public static Seq<DomainRule<Png>> Domains { get; } = [DomainRule.Of(static (Png target) => target.Depth, static target => target.OfferedDepths)];
        public OutputDepth Depth { get; init; } = OutputDepth.UInt8;
    }

    internal sealed record Tiff(OutputDepth Depth, bool Alpha = false) : OutputTarget, IDomains<Tiff> {
        public static Seq<DomainRule<Tiff>> Domains { get; } = [DomainRule.Of(static (Tiff target) => target.Depth, static target => target.OfferedDepths)];
    }

    internal sealed record Exr(OutputDepth Depth, bool Alpha = false) : OutputTarget, IDomains<Exr> {
        internal static FileExtension Suffix { get; } = FileExtension.Create(ImageFile.Exr.Suffix);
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

    private (string Suffix, Seq<OutputDepth> Depths) Capabilities
        => this switch {
            Png => (RasterCodec.Png.Suffix, RasterCodec.Png.Depths),
            Tiff => (ImageFile.Tiff.Suffix, ImageFile.Tiff.Depths),
            Exr => (ImageFile.Exr.Suffix, ImageFile.Exr.Depths),
            Dng => (ImageFile.Dng.Suffix, ImageFile.Dng.Depths),
            Layered => (ImageFile.Tiff.Suffix, ImageFile.Document.Depths),
            Jpeg => (RasterCodec.Jpeg.Suffix, RasterCodec.Jpeg.Depths),
            Heic => (GainMapContainer.Heic.Extension, [OutputDepth.UInt8, OutputDepth.UInt10]),
            GainMap map => (map.Container.Extension, [OutputDepth.UInt16]),
            Bmp => (RasterCodec.Bmp.Suffix, RasterCodec.Bmp.Depths),
            Targa => (RasterCodec.Targa.Suffix, RasterCodec.Targa.Depths),
        };

    public Fin<FileExtension> Extension => FileExtension.From(Capabilities.Suffix);

    public string Title(CultureInfo culture)
        => this switch {
            Layered => DarkroomWords.Write(culture, "Files.Format.Layered"),
            GainMap { Container: var container } => DarkroomWords.Write(culture,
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

    // --- [PUBLICATION]

    public Fin<StagedFile> Staged(FramePrint print, EffectChain stack, Seq<NamePart> parts = default, Option<double> density = default)
        => Encoder(print, stack, density, None).Map(encoded => (encoded with { Parts = parts }).Staged(print.Frame));

    internal Fin<BlobSource> Source(FramePrint print, EffectChain stack, Option<double> density, UnitSystem printUnit)
        => Encoder(print, stack, density, Some(printUnit)).Map<BlobSource>(encoded => new BlobSource.Writer(stream => encoded.Encode(print.Frame, stream)));

    private Fin<FrameSave.Encoded> Encoder(FramePrint print, EffectChain stack, Option<double> density, Option<UnitSystem> printUnit)
        => from valid in Fault.Unless(OfferedDepths.Exists(offered => offered == BitDepth), DarkroomReason.ColorDepth, BitDepth)
           from extension in Extension
           from camera in print.Window.Map(print.Camera.Cropped).IfNone(() => print.Camera)
           select new FrameSave.Encoded(extension, (_, stream) => Metadata(print.Document, Some(camera), density, printUnit)
               .Bind(metadata => Write(print, stack, metadata, stream)));

    private IO<Unit> Write(FramePrint print, EffectChain stack, FileMetadata metadata, Stream stream) {
        IO<Unit> Encode(ImageFile file) => file.Write(metadata, stream);
        IO<Unit> Picture(Func<PixelFrame, IO<Unit>> encode) => Rendered(print, stack).Bind(encode);
        IO<Unit> Rasterized(RasterCodec codec) => Picture(pixels => Encode(new ImageFile.Raster(pixels, AlphaChannel == Some(value: true), codec)));
        return this switch {
            Exr exr => ExrDocument(print, stack, exr).Bind(Encode),
            Layered layered => TiffDocument(print, stack, layered).Bind(Encode),
            Png png => Rasterized(new RasterCodec.Png(Wide: png.Depth == OutputDepth.UInt16)),
            Jpeg jpeg => IO.lift(RasterCodec.Jpeg.Validated(jpeg.Quality, JpegColor.Ratio420)).Bind(Rasterized),
            Bmp => Rasterized(new RasterCodec.Bmp()),
            Targa targa => Rasterized(new RasterCodec.Targa(targa.RunLength)),
            Tiff tiff => Picture(pixels => Encode(new ImageFile.Tiff(pixels, tiff.Depth, tiff.Alpha))),
            Dng => IO.lift(print.Camera.Imaging).Bind(camera => Picture(pixels => Encode(new ImageFile.Dng(pixels, metadata.Software.IfNone(nameof(DarkroomPlugIn)), None,
                camera.Focus.Map(static focus => focus.FocalLength), camera.Focus.Map(static focus => (float)focus.FNumber))))),
            GainMap map => Picture(pixels => new GainMapImage(pixels, map.Container, map.Quality).Write(metadata, stream)),
            Heic heic => Picture(pixels => ImageDestination.Write(pixels, UTTypes.Heic,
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
               (nameof(Rhino.Render.RenderSettings.ImageUnitSystem), settings.Unit.ToString())))
           select new FileMetadata(plugIn.Name, created, settings.Density, encoded.Fold(fields, static (held, view) => held.Add(nameof(CameraView), view)));

    // --- [RENDERING]

    private IO<PixelFrame> Rendered(FramePrint print, EffectChain stack) {
        EffectChain grade = UsesGrade ? stack : EffectChain.Empty;
        Option<DisplayDevice> display = this switch {
            GainMap => Some(DisplayDevice.Rec2100PqHdr),
            Heic heic => Some(heic.Depth == OutputDepth.UInt10 ? DisplayDevice.Rec2100PqHdr : DisplayDevice.Srgb),
            Targa => Some(DisplayDevice.Srgb with { Encoding = RasterCodec.Targa.Encoding }),
            Png or Tiff or Exr or Dng or Layered or Jpeg or Bmp => None,
        };
        bool formed = BitDepth.Levels.IsSome;
        return from prepared in Prepared(print, formed ? grade : grade.Through(EffectStage.SceneLight), BitDepth, display)
               let graph = prepared.Graph
               from pass in IO.lift(formed ? Formed(graph.Root, graph.Context, grade.Formation) : (graph.Root, graph.Context.Encoding))
               let encoding = display.Map(static held => held.Encoding).IfNone(pass.Encoding)
               from pixels in Raster(print.Window, prepared.Pixels, pass.Pass.Converted(pass.Encoding, encoding), encoding)
               select pixels;
    }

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

    private static IO<PixelFrame> Raster(Option<Rectangle> window, FramePixels pixels, PixelPass pass, ColorEncoding encoding)
        => from bounds in IO.lift(window.Traverse(static region => PixelExtent.Validated(region.Width, region.Height)).As())
           let cropped = window.Filter(region => region != new Rectangle(System.Drawing.Point.Empty, new Size(pixels.Extent.Width, pixels.Extent.Height)))
               .Fold(pass, static (source, region) => new PixelPass.Filtered(source, new ImageFilter.Crop(region)))
           from rendered in PassEncoder.Rendered(cropped, pixels with { Extent = bounds.IfNone(pixels.Extent) })
           select rendered.As(rendered.Content.Encoded(Some(encoding)));
}
