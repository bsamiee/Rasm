using System.Drawing;
using System.Globalization;
using System.Runtime.InteropServices;
using AppKit;
using CoreGraphics;
using CoreImage;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Metal.Encoding;
using Rasm.Metal.Graph;
using Rasm.Metal.PerformanceShaders;
using SixLabors.ImageSharp.Processing.Processors.Quantization;

namespace Rasm.Metal.CoreImage;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Filters {
    private const int ClusterPasses = 20;

    private static readonly Fin<int> Clusters =
        from count in Optional(new CIKMeans().Attributes[CIFilterInputKey.Count] as NSDictionary).ToFin(Fault.Of(MetalReason.Missing, CIFilterInputKey.Count))
        from most in Optional(count[CIFilterAttributes.Max] as NSNumber).ToFin(Fault.Of(MetalReason.Missing, CIFilterAttributes.Max))
        select most.Int32Value;

    // --- [PALETTES]

    internal static IO<Unit> Palettized(CommandScope scope, QuantizationScheme.Palette palette, Option<Call> dither, MPSImage input, MPSImage destination) =>
        (from extent in input.Colored
         from entries in palette.Source.Switch(
             reduced: reduced => Reduce(scope, input, extent, int.Clamp(reduced.Colors.IfNone(QuantizerConstants.MaxColors), QuantizerConstants.MinColors, QuantizerConstants.MaxColors)),
             mapped: mapped => scope.Image(mapped.Lights))
         from written in dither.Match(
             Some: call => scope.Dispatch(call, destination, [input, entries]),
             None: () => Nearest(scope, input, entries, destination))
         select written).Bracket();

    private static IO<MPSImage> Reduce(CommandScope scope, MPSImage input, PixelExtent extent, int count) =>
        from strip in IO.lift(PixelExtent.Validated(count, 1))
        from colors in scope.Scratch(extent)
        from levels in scope.Scratch(extent)
        from seeds in scope.Scratch(strip)
        from means in scope.Scratch(strip)
        from entries in scope.Scratch(strip)
        from covered in scope.Dispatch(new ColorSamples { Region = Statistics.Region(extent), Stored = true.Flag }, colors, [input])
        from levelled in scope.Dispatch(Statistics.Luminance(Statistics.Region(extent), None) with { Stored = true.Flag }, levels, [input])
        from picked in scope.Execute(new LevelPicks(extent, count), [colors, levels], [seeds])
        from clustered in Cluster(scope, colors, extent, seeds, count, means)
        from occupied in scope.Execute(new OccupiedMeans(count), [means], [entries])
        select (MPSImage)entries;

    private static IO<Unit> Nearest(CommandScope scope, MPSImage input, MPSImage entries, MPSImage destination) =>
        from image in IO.lift(() => Textured(input))
        from palette in IO.lift(() => Textured(entries))
        from written in Render(scope, () => new CIPalettize { InputImage = image, PaletteImage = palette, Perceptual = false }.OutputImage, destination, flipped: false)
        select written;

    internal static IO<Unit> Cluster(CommandScope scope, MPSImage colors, PixelExtent extent, MPSImage seeds, int count, MPSImage means) =>
        from most in IO.lift(Clusters)
        from clustered in count <= most ? Clustered(scope, colors, extent, seeds, count, means) : Iterated(scope, colors, extent, seeds, count, means)
        select clustered;

    private static IO<Unit> Clustered(CommandScope scope, MPSImage colors, PixelExtent extent, MPSImage seeds, int count, MPSImage means) =>
        from image in IO.lift(() => Textured(colors))
        from centers in IO.lift(() => Textured(seeds))
        from clustered in Render(
            scope,
            () => new CIKMeans {
                InputImage = image, InputExtent = new CGRect(0, 0, extent.Width, extent.Height), InputCount = count, InputPasses = ClusterPasses, Perceptual = false, Means = centers,
            }.OutputImage,
            means, flipped: false)
        select clustered;

    private static IO<Unit> Iterated(CommandScope scope, MPSImage colors, PixelExtent extent, MPSImage seeds, int count, MPSImage means) =>
        from moments in IO.lift(PixelExtent.Validated(count, 2))
        from labels in scope.Scratch(extent)
        from settled in toSeq(Enumerable.Range(0, ClusterPasses)).Fold(IO.pure((MPSImage)seeds), (prior, _) =>
            from current in prior
            from next in scope.Scratch(moments)
            from labelled in scope.Dispatch(new PaletteLabels(), labels, [colors, current])
            from gathered in scope.Execute(new ClusterMoments(extent, count), [colors, labels], [next])
            select (MPSImage)next)
        from copied in scope.Copy(settled, means, new Rectangle(0, 0, count, 1), Point.Empty)
        select copied;

    // --- [GLYPHS]

    internal static IO<Unit> Glyphs(CommandScope scope, ProceduralField.Glyphs field, MPSImage destination) =>
        from extent in destination.Colored
        let side = int.Max(1, (int)double.Ceiling(field.Cell))
        let grid = new Size(extent.Width / side, extent.Height / side)
        let text = new StringInfo(field.Characters)
        let elements = toSeq(Enumerable.Range(0, text.LengthInTextElements).Select(at => text.SubstringByTextElements(at, 1))).Strict()
        from tiled in IO.lift(Fault.Unless(
            extent.Width % side == 0 && extent.Height % side == 0 && (long)grid.Width * grid.Height >= elements.Count, MetalReason.Mismatch, (extent.Width, extent.Height, elements.Count, side)))
        from font in IO.lift(() => Fitted(field.Font, elements, side))
        from tiles in IO.lift(() => elements.Map((element, at) => Tile(element, font, new Point(at % grid.Width, grid.Height - 1 - (at / grid.Width)), side)).Traverse(identity).As())
        from written in Render(scope, () => tiles.Fold(CIImage.ClearImage, static (atlas, tile) => tile.CreateByCompositingOverImage(atlas)), destination, flipped: true)
        select written;

    private static Fin<NSFont> Fitted(GlyphFont font, Seq<string> elements, int side) =>
        from nominal in Sized(font, side)
        let most = elements.Fold((Width: 1d, Height: 1d), (held, element) =>
            new NSAttributedString(element, new NSStringAttributes { Font = nominal }).GetSize() switch { var size => (double.Max(held.Width, size.Width), double.Max(held.Height, size.Height)) })
        from fitted in Sized(font, side * double.Min(side / most.Width, side / most.Height))
        select fitted;

    private static Fin<NSFont> Sized(GlyphFont font, double size) => Optional(NSFont.FromFontName(font.Key, (NFloat)size)).ToFin(Fault.Of(MetalReason.Missing, font.Key));

    private static Fin<CIImage> Tile(string element, NSFont font, Point cell, int side) =>
        Optional(new CIAttributedTextImageGenerator {
            Text = new NSAttributedString(element, new NSStringAttributes { Font = font, ForegroundColor = NSColor.White }), ScaleFactor = 1f, Padding = 0f,
        }.OutputImage)
            .ToFin(Fault.Of(MetalReason.Refused, element))
            .Map(image => image
                .ImageByApplyingTransform(CGAffineTransform.MakeTranslation(
                    (NFloat)(((double)cell.X * side) + double.Round((side - image.Extent.Width) / 2d) - image.Extent.X), (NFloat)(((double)cell.Y * side) - image.Extent.Y)))
                .ImageByCroppingToRect(new CGRect((double)cell.X * side, (double)cell.Y * side, side, side)));

    // --- [RENDERING]

    private static readonly nint Symbols = Dlfcn.dlopen(Constants.CoreImageLibrary, 0);
    private static readonly AtomHashMap<ulong, Fin<CIContext>> Contexts = AtomHashMap<ulong, Fin<CIContext>>();

    private static Fin<CIContext> Context(IMTLDevice device) =>
        Contexts.FindOrAdd(device.RegistryId, () => Options([
            ("kCIContextWorkingColorSpace", NSNull.Null), ("kCIContextOutputColorSpace", NSNull.Null),
            ("kCIContextWorkingFormat", NSNumber.FromInt32(CIImage.FormatRGBAf)), ("kCIContextCacheIntermediates", NSNumber.FromBoolean(false)),
        ]).Map(options => CIContext.FromMetalDevice(device, options)));

    private static Fin<CIImage> Textured(MPSImage image) =>
        Options([("kCIImageColorSpace", NSNull.Null)]).Bind(options => Optional(CIImage.FromMetalTexture(image.Texture, options)).ToFin(Fault.Of(MetalReason.Refused, image.PixelFormat)));

    private static Fin<NSDictionary<NSString, NSObject>> Options(Seq<(string Symbol, NSObject Value)> entries) =>
        entries.Traverse(static entry => Optional(Dlfcn.GetStringConstant(Symbols, entry.Symbol)).ToFin(Fault.Of(MetalReason.Missing, entry.Symbol))).As()
            .Map(keys => new NSDictionary<NSString, NSObject>([.. keys], [.. entries.Map(static entry => entry.Value)]));

    private static IO<Unit> Render(CommandScope scope, Func<CIImage?> output, MPSImage destination, bool flipped) =>
        from extent in destination.Colored
        from context in IO.lift(() => Context(scope.Device))
        from image in IO.lift(() => Optional(output()).ToFin(Fault.Of(MetalReason.Refused, (extent.Width, extent.Height))))
        from started in IO.lift(() => {
            using CIRenderDestination target = new(destination.Texture, scope.Buffer.RootCommandBuffer) {
                AlphaMode = CIRenderDestinationAlphaMode.Premultiplied, ColorSpace = null, Clamped = false, Dithered = false, Flipped = flipped,
            };
            CIRenderTask? task = context.StartTaskToRender(image, new CGRect(0, 0, extent.Width, extent.Height), target, CGPoint.Empty, out NSError? error);
            return Answered(task, error, (extent.Width, extent.Height)).Map(static _ => unit);
        })
        select started;

    private static Fin<T> Answered<T>(T? answer, NSError? error, object subject) where T : class =>
        Optional(answer).ToFin(Fault.Of(MetalReason.Refused, subject, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));
}
