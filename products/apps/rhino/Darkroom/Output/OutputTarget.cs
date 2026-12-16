using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Looks;
using Rasm.Data.Files;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Metal;
using Rasm.Metal.Frames;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Traversals;
using Rasm.UI.Editing.Properties;
using Rhino;
using Rhino.PlugIns;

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

internal closed record OutputTarget {
    internal sealed record Png(bool Alpha = false) : OutputTarget, IDomains<Png> {
        public static Seq<OutputDepth> Depths { get; } = [OutputDepth.UInt8, OutputDepth.UInt16];
        public static Seq<DomainRule<Png>> Domains { get; } = [DomainRule.Of(static (Png target) => target.Depth, static _ => Depths)];

        public OutputDepth Depth { get; init; } = OutputDepth.UInt8;
    }

    internal sealed record Tiff(OutputDepth Depth, bool Alpha = false) : OutputTarget, IDomains<Tiff> {
        public static Seq<OutputDepth> Depths { get; } = [OutputDepth.UInt8, OutputDepth.UInt16, OutputDepth.Float16, OutputDepth.Float32];
        public static Seq<DomainRule<Tiff>> Domains { get; } = [DomainRule.Of(static (Tiff target) => target.Depth, static _ => Depths)];
    }

    internal sealed record Exr(OutputDepth Depth, bool Alpha = false) : OutputTarget, IDomains<Exr> {
        public static Seq<DomainRule<Exr>> Domains { get; } = [DomainRule.Of(static (Exr target) => target.Depth, static _ => ImageFile.Exr.Depths)];

        public ExrCompression Codec { get; init; } = ExrCompression.Zip;
        public Option<LayerReader> Reader { get; init; }
        public bool Position { get; init; }
        public bool Mattes { get; init; } = true;
    }

    internal sealed record Dng : OutputTarget;

    internal sealed record Layered(OutputDepth Depth, bool Position = false) : OutputTarget, IDomains<Layered> {
        public static Seq<DomainRule<Layered>> Domains { get; } = [DomainRule.Of(static (Layered target) => target.Depth, static _ => ImageFile.Document.Depths)];
    }

    internal sealed record Jpeg(int Quality = 95) : OutputTarget, IDomains<Jpeg> {
        public static Seq<DomainRule<Jpeg>> Domains { get; } = [DomainRule.Of(static (Jpeg target) => target.Quality, static _ => RasterCodec.Jpeg.Qualities)];
    }
    internal sealed record GainMap(GainMapContainer Container, int Quality = 90) : OutputTarget, IDomains<GainMap> {
        public static Seq<DomainRule<GainMap>> Domains { get; } = [DomainRule.Of(static (GainMap target) => target.Quality, static _ => RasterCodec.Jpeg.Qualities)];
    }

    internal sealed record Bmp(bool Alpha = false) : OutputTarget;
    internal sealed record Targa(bool Alpha = false, bool RunLength = false) : OutputTarget;

    public static Seq<OutputTarget> Offered { get; } =
        [new Png(), new Tiff(OutputDepth.UInt8), new Exr(OutputDepth.Float16), new Dng(), new Layered(OutputDepth.UInt8), new Jpeg(), new GainMap(GainMapContainer.Heic), new Bmp(), new Targa()];

    public FileExtension Extension
        => FileExtension.Create(this switch {
            Png => ".png",
            Tiff or Layered => ".tif",
            Exr => ".exr",
            Dng => ".dng",
            Jpeg => ".jpg",
            GainMap { Container.Extension: var extension } => extension,
            Bmp => ".bmp",
            Targa => ".tga",
        });

    private (Option<OutputDepth> Depth, Option<bool> Alpha) Settings
        => this switch {
            Png { Depth: var depth, Alpha: var alpha } => (depth, alpha),
            Tiff { Depth: var depth, Alpha: var alpha } => (depth, alpha),
            Exr { Depth: var depth, Alpha: var alpha } => (depth, alpha),
            Layered { Depth: var depth } => (depth, None),
            Bmp { Alpha: var alpha } => (None, alpha),
            Targa { Alpha: var alpha } => (None, alpha),
            Dng or Jpeg or GainMap => (None, None),
        };

    // --- [EDITS]

    public OutputTarget Retyped(OutputTarget kind)
        => (kind, Settings) switch {
            (Png png, var (depth, alpha)) => png with { Depth = Kept(Png.Depths, depth), Alpha = alpha.IfNone(png.Alpha) },
            (Tiff tiff, var (depth, alpha)) => tiff with { Depth = Kept(Tiff.Depths, depth), Alpha = alpha.IfNone(tiff.Alpha) },
            (Exr exr, var (depth, alpha)) => exr with { Depth = Kept(ImageFile.Exr.Depths, depth), Alpha = alpha.IfNone(exr.Alpha) },
            (Layered layered, var (depth, _)) => layered with { Depth = Kept(ImageFile.Document.Depths, depth) },
            (Bmp bmp, var (_, alpha)) => bmp with { Alpha = alpha.IfNone(bmp.Alpha) },
            (Targa targa, var (_, alpha)) => targa with { Alpha = alpha.IfNone(targa.Alpha) },
            (Dng or Jpeg or GainMap, _) => kind,
        };

    private static OutputDepth Kept(Seq<OutputDepth> offered, Option<OutputDepth> depth) => depth.Filter(held => offered.Exists(item => item == held)).IfNone(() => offered[0]);

    // --- [FILES]

    public IO<StagedFile> Staged(FramePrint print, EffectChain stack, Seq<NamePart> parts = default) => IO.pure((Saved(print, stack) with { Parts = parts }).Staged(print.Frame));

    private FrameSave.Encoded Saved(FramePrint print, EffectChain stack)
        => this switch {
            Png { Depth: var depth, Alpha: var alpha } => Encoded(print,
                from fitted in Fitted(Png.Depths, depth)
                from rendered in Rendered(print, stack, depth)
                select (ImageFile)new ImageFile.Raster(rendered.Frame, alpha, new RasterCodec.Png(Wide: depth == OutputDepth.UInt16))),
            Tiff { Depth: var depth, Alpha: var alpha } => Encoded(print,
                from fitted in Fitted(Tiff.Depths, depth)
                from rendered in Rendered(print, stack, depth)
                select (ImageFile)new ImageFile.Tiff(rendered.Frame, depth, alpha)),
            Exr exr => Encoded(print,
                from fitted in Fitted(ImageFile.Exr.Depths, exr.Depth)
                from rendered in Rendered(print, stack, exr.Depth)
                from layers in exr.Reader.Match(
                    Some: reader => new FrameLayers(print.Document, print.Camera) {
                        Naming = reader.Naming, ViewSpace = reader.View, Position = exr.Position, Mattes = exr.Mattes, Region = print.Window, Working = rendered.Run.Working,
                    }.Read(print.Frame).Map(planes => reader.Naming.Beauty(rendered.Frame, exr.Alpha).Cons(planes)),
                    None: () => IO.pure(Seq(new ExrLayer<PixelFrame>(None, rendered.Frame, exr.Alpha switch { true => ExrChannels.Rgba, false => ExrChannels.Rgb }))))
                select (ImageFile)new ImageFile.Exr(layers, exr.Depth, exr.Codec, Multipart: exr.Reader.IsSome)),
            Dng => Encoded(print,
                from rendered in Rendered(print, stack, OutputDepth.Float32)
                from camera in IO.lift(print.Camera.Imaging)
                from plugIn in IO.lift(static () => Session.PlugIn)
                select (ImageFile)new ImageFile.Dng(
                    rendered.Frame, plugIn.Name, None, camera.Focus.Map(static focus => focus.FocalLength), camera.Focus.Map(static focus => (float)focus.FNumber))),
            Layered { Depth: var depth, Position: var position } => Encoded(print,
                from fitted in Fitted(ImageFile.Document.Depths, depth)
                from rendered in Rendered(print, stack, depth)
                from layers in new FrameLayers(print.Document, print.Camera) {
                    Naming = LayerReader.Blender.Naming, Position = position, Mattes = true, Region = print.Window, Working = rendered.Run.Working,
                }.Read(print.Frame)
                from folders in toSeq(layers
                        .Choose(static layer => layer.Name.Bind(name => name.Split('.', 2) switch {
                            [var channel, var owner] => Some((Channel: channel, Owner: owner, layer.Pixels)),
                            _ => None,
                        }))
                        .GroupBy(static matte => matte.Channel, StringComparer.Ordinal))
                    .MapM(channel => toSeq(channel)
                        .MapM(matte => Shown(matte.Pixels, rendered.Frame.Content.Encoding, rendered.Run.Working)
                            .Map(DocumentLayer (shown) => new DocumentLayer.Raster(matte.Owner, shown, BlendingMode.Normal, 1f, Visible: true)))
                        .Map(DocumentLayer (owners) => new DocumentLayer.Folder(channel.Key, None, 1f, Visible: false, Open: false, owners)))
                from steps in depth.Levels.Map(_ => Stepped(print, stack, depth)).IfNone(() => IO.pure(Seq<DocumentLayer>()))
                let planes = depth.Levels.Map(static _ => Seq<DocumentLayer>()).IfNone(() => layers
                    .Choose(static layer => layer.Name
                        .Filter(static name => !name.Contains('.', StringComparison.Ordinal))
                        .Map(DocumentLayer (name) => new DocumentLayer.Raster(name, layer.Pixels, BlendingMode.Normal, 1f, Visible: false))))
                from document in ImageFile.Document.From(
                    depth,
                    [.. steps, new DocumentLayer.Raster(nameof(Rhino.Render.RenderWindow.StandardChannels.RGBA), rendered.Frame, BlendingMode.Normal, 1f, Visible: true), .. planes, .. folders],
                    static (pass, extent) => PassEncoder.Rendered(pass, extent))
                select (ImageFile)document),
            Jpeg { Quality: var quality } => Encoded(print,
                from rendered in Rendered(print, stack, OutputDepth.UInt8)
                from codec in IO.lift(RasterCodec.Jpeg.Validated(quality, JpegColor.Ratio420))
                select (ImageFile)new ImageFile.Raster(rendered.Frame, Alpha: false, codec)),
            GainMap { Container: var container, Quality: var quality } => new(Extension, (_, stream) =>
                from rendered in Rendered(print, stack, OutputDepth.UInt16, DisplayDevice.Rec2100PqHdr)
                from metadata in Metadata(print.Document)
                from written in new GainMapImage(rendered.Frame, container, quality).Write(metadata, stream)
                select written),
            Bmp { Alpha: var alpha } => Encoded(print,
                Rendered(print, stack, OutputDepth.UInt8).Map(ImageFile (rendered) => new ImageFile.Raster(rendered.Frame, alpha, new RasterCodec.Bmp()))),
            Targa { Alpha: var alpha, RunLength: var runLength } => Encoded(print,
                Rendered(print, stack, OutputDepth.UInt8).Map(ImageFile (rendered) => new ImageFile.Raster(rendered.Frame, alpha, new RasterCodec.Targa(runLength)))),
        };

    private FrameSave.Encoded Encoded(FramePrint print, IO<ImageFile> image)
        => new(Extension, (_, stream) =>
            from file in image
            from metadata in Metadata(print.Document)
            from written in file.Write(metadata, stream)
            select written);

    internal static IO<FileMetadata> Metadata(RhinoDoc doc)
        => from plugIn in IO.lift(static () => Session.PlugIn)
           from density in RenderSettingsSource.Read(doc, static scope => IO.lift(() => scope.Settings.ImageDpi))
           from created in IO.lift(static () => DarkroomPlugIn.Clock.GetLocalNow())
           select new FileMetadata(plugIn.Name, created, density,
               toMap(Seq((nameof(PlugIn.Version), plugIn.Version), (nameof(PlugIn.Id), plugIn.Id.ToString("D", CultureInfo.InvariantCulture)))));

    // --- [PIXELS]

    private static IO<Unit> Fitted(Seq<OutputDepth> offered, OutputDepth depth)
        => IO.lift(() => Fault.Unless(offered.Exists(item => item == depth), DarkroomReason.ColorDepth, depth));

    private static IO<(StackRun Run, PixelFrame Frame)> Rendered(FramePrint print, EffectChain stack, OutputDepth depth, Option<DisplayDevice> display = default)
        => from run in DarkroomEffect.Definition.Run(Some(print.Document), depth.Levels.Map(_ => stack).IfNone(EffectChain.Empty))
           let framed = run with { Time = print.Time, Camera = print.Camera, Depth = depth, Rendering = true, Display = display.IfNone(run.Display) }
           from pixels in print.Frame.Rendered(framed)
           from cropped in IO.lift(print.Window.Match(Some: window => Cropped(pixels, window), None: () => pixels))
           select (framed, cropped);

    private static IO<Seq<DocumentLayer>> Stepped(FramePrint print, EffectChain stack, OutputDepth depth)
        => stack.Effects
            .Map(static (effect, index) => (Effect: effect, Index: index))
            .Filter(static row => row.Effect.On)
            .Init
            .MapM(row => IO.lift(EffectChain.Validated(stack.Effects.Take(row.Index + 1), stack.Unread))
                .Bind(cut => Rendered(print, cut, depth))
                .Map(DocumentLayer (rendered) => new DocumentLayer.Raster(row.Effect.Kind.Name, rendered.Frame, BlendingMode.Normal, 1f, Visible: true)))
            .Map(static steps => steps switch {
                { IsEmpty: true } => Seq<DocumentLayer>(),
                _ => Seq<DocumentLayer>(new DocumentLayer.Folder("Steps", None, 1f, Visible: false, Open: true, steps)),
            });

    private static Fin<PixelFrame> Cropped(PixelFrame pixels, Rectangle window)
        => PixelExtent.Validated(window.Width, window.Height).Map(size => new PixelFrame(window.Location, size, pixels.Extent, pixels.Content,
            block => pixels.View.Slice(window.Y, window.X, size.Height, size.Width).Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(block))));

    private static IO<PixelFrame> Shown(PixelFrame light, Option<ColorEncoding> encoding, Gamut working)
        => encoding.Match(
            Some: stated => PassEncoder.Rendered(new PixelPass.Point(PixelPass.Of(light), new ColorEncoding(working, new Transfer.Linear()).To(stated)), light.Size)
                .Map(shown => new PixelFrame(light.Origin, light.Size, light.Extent, shown.Content.Encoded(stated), block => shown.Block.CopyTo(block))),
            None: () => IO.pure(light));
}
