using System.Globalization;
using System.Runtime.InteropServices;
using AppKit;
using CoreGraphics;
using CoreImage;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging.Metal.Encoding;
using Rasm.Imaging.Metal.Graph;
using Rasm.Imaging.Metal.PerformanceShaders;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Metal.CoreImage;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Filters {
    internal const int MaximumClusters = 128;

    private const float ClusterPasses = 20f;

    // --- [PALETTES]

    internal static IO<Unit> Palettized(CommandScope scope, QuantizationScheme.Palette palette, MPSImage input, MPSImage destination) =>
        (from extent in input.Colored
         from entries in palette.Source.Switch(
             reduced: reduced => Reduce(scope, input, extent, int.Min(reduced.Colors.IfNone(MaximumClusters), MaximumClusters)),
             mapped: mapped => scope.Image(mapped.Lights))
         from written in Dithered(palette).Match(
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
        from covered in scope.Dispatch(new ColorSamples(SampleRegion.Of(extent), Stored: 1u), colors, [input])
        from levelled in scope.Dispatch(LuminanceSamples.Of(SampleRegion.Of(extent), None) with { Stored = 1u }, levels, [input])
        from picked in scope.Execute(new LevelPicks(extent, count), [colors, levels], [seeds])
        from clustered in Cluster(scope, colors, extent, seeds, count, means)
        from occupied in scope.Execute(new OccupiedMeans(count), [means], [entries])
        select (MPSImage)entries;

    private static Option<Call> Dithered(QuantizationScheme.Palette palette) =>
        palette.Strength is 0f
            ? None
            : palette.Method.Pattern.Match(
                Left: thresholds => Some(thresholds).Filter(static map => map is not ThresholdMap.Rounding)
                    .Map(map => Terms.Empty.Scalar(palette.Strength).Thresholds(map).Called(Calls.Named(palette, map))),
                Right: diffusion => Some(Terms.Empty.Scalar(palette.Strength).Count((uint)diffusion.Weights.Width).Count((uint)diffusion.Weights.Height).Signed(diffusion.Offset)
                    .Texture(Calls.Texels(diffusion.Weights)).Called(Calls.Named(palette, diffusion))));

    private static IO<Unit> Nearest(CommandScope scope, MPSImage input, MPSImage entries, MPSImage destination) =>
        from image in IO.lift(() => Textured(input))
        from palette in IO.lift(() => Textured(entries))
        from written in Render(scope, () => new CIPalettize { InputImage = image, PaletteImage = palette, Perceptual = false }.OutputImage, destination, flipped: false)
        select written;

    internal static IO<Unit> Cluster(CommandScope scope, MPSImage colors, PixelExtent extent, MPSImage seeds, int count, MPSImage means) =>
        from image in IO.lift(() => Textured(colors))
        from centers in IO.lift(() => Textured(seeds))
        from clustered in Render(
            scope,
            () => new CIKMeans {
                InputImage = image, InputExtent = new CGRect(0, 0, extent.Width, extent.Height), InputCount = count, InputPasses = ClusterPasses, Perceptual = false, Means = centers,
            }.OutputImage,
            means, flipped: false)
        select clustered;

    // --- [GLYPHS]

    internal static IO<Unit> Glyphs(CommandScope scope, ProceduralField.Glyphs field, MPSImage destination) =>
        from extent in destination.Colored
        let text = new StringInfo(field.Characters)
        let elements = toSeq(Enumerable.Range(0, text.LengthInTextElements).Select(at => text.SubstringByTextElements(at, 1))).Strict()
        from tiled in IO.lift(Fault.Unless(extent.Width == (long)elements.Count * extent.Height, MetalReason.Mismatch, (extent.Width, extent.Height, elements.Count)))
        from font in IO.lift(() => Fitted(field.Font, elements, extent.Height))
        from tiles in IO.lift(() => elements.Map((element, at) => Tile(element, font, at, extent.Height)).Traverse(identity).As())
        from written in Render(scope, () => tiles.Fold(CIImage.ClearImage, static (strip, tile) => tile.CreateByCompositingOverImage(strip)), destination, flipped: true)
        select written;

    private static Fin<NSFont> Fitted(GlyphFont font, Seq<string> elements, int side) =>
        from nominal in Sized(font, side)
        let most = elements.Fold((Width: 1d, Height: 1d), (held, element) =>
            new NSAttributedString(element, new NSStringAttributes { Font = nominal }).GetSize() switch { var size => (double.Max(held.Width, size.Width), double.Max(held.Height, size.Height)) })
        from fitted in Sized(font, side * double.Min(side / most.Width, side / most.Height))
        select fitted;

    private static Fin<NSFont> Sized(GlyphFont font, double size) => Optional(NSFont.FromFontName(font.Key, (NFloat)size)).ToFin(Fault.Of(MetalReason.Missing, font.Key));

    private static Fin<CIImage> Tile(string element, NSFont font, int at, int side) =>
        Optional(new CIAttributedTextImageGenerator {
            Text = new NSAttributedString(element, new NSStringAttributes { Font = font, ForegroundColor = NSColor.White }), ScaleFactor = 1f, Padding = 0f,
        }.OutputImage)
            .ToFin(Fault.Of(MetalReason.Refused, element))
            .Map(image => image
                .ImageByApplyingTransform(CGAffineTransform.MakeTranslation((NFloat)((at * (double)side) + double.Round((side - image.Extent.Width) / 2d) - image.Extent.X), -image.Extent.Y))
                .ImageByCroppingToRect(new CGRect((double)at * side, 0d, side, side)));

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

    internal static Fin<T> Answered<T>(T? answer, NSError? error, object subject) where T : class =>
        Optional(answer).ToFin(Fault.Of(MetalReason.Refused, subject, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));
}
