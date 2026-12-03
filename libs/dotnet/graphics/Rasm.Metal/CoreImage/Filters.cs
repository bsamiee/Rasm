using System.Drawing;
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
         from entries in palette.Source.Switch((Scope: scope, Input: input, Extent: extent),
             reduced: static (state, reduced) => Reduce(state.Scope, state.Input, state.Extent, reduced.Count),
             mapped: static (state, mapped) => state.Scope.Image(mapped.Lights))
         from written in dither.Match(
             Some: call => scope.Dispatch(call with { Taps = call.Taps + ((long)entries.Width * (long)entries.Height) }, destination, [input, entries]),
             None: () => Nearest(scope, input, entries, destination))
         select written).Bracket();

    internal static IO<(MPSImage Colors, MPSImage Means)> ClusterMeans(CommandScope scope, MPSImage input, PixelExtent extent, SampleRegion region, int count, bool stored) =>
        from strip in IO.lift(PixelExtent.Validated(count, 1))
        from colors in scope.Scratch(extent)
        from levels in scope.Scratch(extent)
        from seeds in scope.Scratch(strip)
        from means in scope.Scratch(strip)
        from covered in scope.Dispatch(new ColorSamples { Region = region, Stored = stored.Flag }, colors, [input])
        from levelled in scope.Dispatch(Statistics.Luminance(region, None) with { Stored = stored.Flag }, levels, [input])
        from picked in scope.Execute(new LevelPicks(extent, count), [colors, levels], [seeds])
        from clustered in Cluster(scope, colors, extent, seeds, count, means)
        select ((MPSImage)colors, (MPSImage)means);

    private static IO<MPSImage> Reduce(CommandScope scope, MPSImage input, PixelExtent extent, int count) =>
        from strip in IO.lift(PixelExtent.Validated(count, 1))
        from clustered in ClusterMeans(scope, input, extent, Statistics.Region(extent), count, stored: true)
        from entries in scope.Scratch(strip)
        from occupied in scope.Execute(new OccupiedMeans(count), [clustered.Means], [entries])
        select (MPSImage)entries;

    private static IO<Unit> Nearest(CommandScope scope, MPSImage input, MPSImage entries, MPSImage destination) =>
        from image in Textured(input)
        from palette in Textured(entries)
        from filter in use(() => new CIPalettize { InputImage = image, PaletteImage = palette, Perceptual = false })
        from output in Output(filter, filter.Name)
        from written in Render(scope, output, destination, flipped: false)
        select written;

    internal static IO<Unit> Cluster(CommandScope scope, MPSImage colors, PixelExtent extent, MPSImage seeds, int count, MPSImage means) =>
        from most in IO.lift(Clusters)
        from clustered in count <= most ? Clustered(scope, colors, extent, seeds, count, means) : Iterated(scope, colors, extent, seeds, count, means)
        select clustered;

    private static IO<Unit> Clustered(CommandScope scope, MPSImage colors, PixelExtent extent, MPSImage seeds, int count, MPSImage means) =>
        from image in Textured(colors)
        from centers in Textured(seeds)
        from filter in use(() => new CIKMeans {
            InputImage = image, InputExtent = new CGRect(0, 0, extent.Width, extent.Height), InputCount = count, InputPasses = ClusterPasses, Perceptual = false, Means = centers,
        })
        from output in Output(filter, filter.Name)
        from clustered in Render(scope, output, means, flipped: false)
        select clustered;

    private static IO<Unit> Iterated(CommandScope scope, MPSImage colors, PixelExtent extent, MPSImage seeds, int count, MPSImage means) =>
        from moments in IO.lift(PixelExtent.Validated(count, 2))
        from labels in scope.Scratch(extent)
        from settled in toSeq(Enumerable.Range(0, ClusterPasses)).Fold(IO.pure(seeds), (prior, _) =>
            from current in prior
            from next in scope.Scratch(moments)
            from labelled in scope.Dispatch(new PaletteLabels(), labels, [colors, current], count)
            from gathered in scope.Execute(new ClusterMoments(extent, count), [colors, labels], [next])
            select (MPSImage)next)
        from copied in scope.Copy(settled, means, new Rectangle(0, 0, count, 1), Point.Empty)
        select copied;

    // --- [GLYPHS]

    internal static IO<Unit> Glyphs(CommandScope scope, ProceduralField.Glyphs field, MPSImage destination) =>
        (from extent in destination.Colored
         let rows = (field.Elements.Count + field.Columns - 1) / field.Columns
         from tiled in IO.lift(Fault.Unless(
             (extent.Width, extent.Height) == (field.Columns * field.Side, rows * field.Side), MetalReason.Mismatch, (extent.Width, extent.Height, field.Columns, rows, field.Side)))
         from font in Fitted(field.Font, field.Elements, field.Side)
         from tiles in field.Elements.Map((element, at) => Tile(element, font, new Point(at % field.Columns, rows - 1 - (at / field.Columns)), field.Side)).TraverseM(identity).As()
         from atlas in tiles.Fold(IO.pure(CIImage.ClearImage), static (prior, tile) => prior.Bind(atlas => use(() => tile.CreateByCompositingOverImage(atlas))))
         from written in Render(scope, atlas, destination, flipped: true)
         select written).Bracket();

    private static IO<NSFont> Fitted(string font, Seq<string> elements, int side) =>
        from nominal in IO.lift(Sized(font, side))
        from sizes in elements.TraverseM(element => use(() => new NSAttributedString(element, new NSStringAttributes { Font = nominal })).Map(static text => text.GetSize())).As()
        let most = sizes.Fold((Width: 1d, Height: 1d), static (held, size) => (double.Max(held.Width, size.Width), double.Max(held.Height, size.Height)))
        from fitted in IO.lift(Sized(font, side * double.Min(side / most.Width, side / most.Height)))
        select fitted;

    private static Fin<NSFont> Sized(string font, double size) => Optional(NSFont.FromFontName(font, (NFloat)size)).ToFin(Fault.Of(MetalReason.Missing, font));

    private static IO<CIImage> Tile(string element, NSFont font, Point cell, int side) =>
        from text in use(() => new NSAttributedString(element, new NSStringAttributes { Font = font, ForegroundColor = NSColor.White }))
        from generator in use(() => new CIAttributedTextImageGenerator { Text = text, ScaleFactor = 1f, Padding = 0f })
        from image in Output(generator, element)
        from placed in use(() => image.ImageByApplyingTransform(CGAffineTransform.MakeTranslation(
            (NFloat)(((double)cell.X * side) + double.Round((side - image.Extent.Width) / 2d, MidpointRounding.ToEven) - image.Extent.X), (NFloat)(((double)cell.Y * side) - image.Extent.Y))))
        from tile in use(() => placed.ImageByCroppingToRect(new CGRect((double)cell.X * side, (double)cell.Y * side, side, side)))
        select tile;

    // --- [RENDERING]

    private static readonly nint Symbols = Dlfcn.dlopen(Constants.CoreImageLibrary, 0);

    internal static Fin<CIContext> Context(IMTLDevice device) =>
        from format in Optional(CIFormat.Rgbaf.GetConstant()).ToFin(Fault.Of(MetalReason.Missing, CIFormat.Rgbaf))
        from options in Options([
            ("kCIContextWorkingColorSpace", NSNull.Null), ("kCIContextOutputColorSpace", NSNull.Null),
            ("kCIContextWorkingFormat", NSNumber.FromInt32(format)), ("kCIContextCacheIntermediates", NSNumber.FromBoolean(value: false)),
        ])
        select CIContext.FromMetalDevice(device, options);

    private static IO<CIImage> Textured(MPSImage image) =>
        from options in use(IO.lift(static () => Options([("kCIImageColorSpace", NSNull.Null)])))
        from textured in use(IO.lift(() => Optional(CIImage.FromMetalTexture(image.Texture, options)).ToFin(Fault.Of(MetalReason.Refused, image.PixelFormat))))
        select textured;

    private static Fin<NSDictionary<NSString, NSObject>> Options(Seq<(string Symbol, NSObject Value)> entries) =>
        entries.Traverse(static entry => Optional(Dlfcn.GetStringConstant(Symbols, entry.Symbol)).ToFin(Fault.Of(MetalReason.Missing, entry.Symbol))).As()
            .Map(keys => new NSDictionary<NSString, NSObject>([.. keys], [.. entries.Map(static entry => entry.Value)]));

    private static IO<CIImage> Output(CIFilter filter, object subject) => use(IO.lift(() => Optional(filter.OutputImage).ToFin(Fault.Of(MetalReason.Refused, subject))));

    private static IO<Unit> Render(CommandScope scope, CIImage image, MPSImage destination, bool flipped) =>
        from extent in destination.Colored
        from context in IO.lift(scope.Encoder.Context.Value)
        from target in use(() => new CIRenderDestination(destination.Texture, scope.Buffer.RootCommandBuffer) {
            AlphaMode = CIRenderDestinationAlphaMode.Premultiplied, ColorSpace = null, Clamped = false, Dithered = false, Flipped = flipped,
        })
        from task in use(IO.lift(() => Answered(context.StartTaskToRender(image, new CGRect(0, 0, extent.Width, extent.Height), target, CGPoint.Empty, out NSError? error), error, (extent.Width, extent.Height))))
        select unit;

    private static Fin<T> Answered<T>(T? answer, NSError? error, object subject) where T : class =>
        Optional(answer).ToFin(Fault.Of(MetalReason.Refused, subject, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));
}
