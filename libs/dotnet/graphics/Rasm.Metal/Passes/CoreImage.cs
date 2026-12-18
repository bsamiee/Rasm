using System.Drawing;
using System.Runtime.InteropServices;
using AppKit;
using CoreGraphics;
using CoreImage;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Metal.Frames;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GlyphFonts {
    public static Seq<string> Installed {
        get {
            using NSAutoreleasePool pool = new();
            return toSeq(NSFontManager.SharedFontManager.AvailableFonts.Distinct(StringComparer.Ordinal).Order(StringComparer.CurrentCulture)).Strict();
        }
    }

    internal static Fin<NSFont> Open(Option<string> font, NFloat size)
        => font.Match(
            Some: name => Optional(NSFont.FromFontName(name, size)).ToFin(Fault.Of(MetalReason.Missing, name)),
            None: () => Optional(NSFont.MonospacedSystemFont(size, NSFontWeight.Regular)).ToFin(Fault.Of(MetalReason.Missing, nameof(NSFont.MonospacedSystemFont))));
}

internal static class CoreImageRendering {
    private const int ClusterPasses = 20;

    private static readonly Fin<int> s_clusters = Clusters();

    private static Fin<int> Clusters() {
        using CIKMeans filter = new();
        return from count in Optional(filter.Attributes[CIFilterInputKey.Count] as NSDictionary).ToFin(Fault.Of(MetalReason.Missing, CIFilterInputKey.Count))
               from most in Optional(count[CIFilterAttributes.Max] as NSNumber).ToFin(Fault.Of(MetalReason.Missing, CIFilterAttributes.Max))
               select most.Int32Value;
    }

    // --- [CONTOURS]

    internal static IO<Unit> Canny(Target target, ImageFilter.Canny settings)
        => (from valid in IO.lift(Fault.Unless(
                settings.Low is >= 0f and <= 1f && settings.High >= settings.Low && settings.High <= 1f
                    && settings.Sigma.ForAll(static sigma => sigma is >= 0f and < float.PositiveInfinity) && settings.HysteresisPasses.ForAll(static passes => passes >= 0),
                ImagingReason.Range, settings))
            from image in Textured(target.Source)
            from filter in use(() => {
                CICannyEdgeDetector filter = new() {
                    InputImage = image, ThresholdLow = settings.Low, ThresholdHigh = settings.High, Perceptual = settings.Perceptual,
                };
                settings.Sigma.Iter(sigma => filter.GaussianSigma = sigma);
                settings.HysteresisPasses.Iter(passes => filter.HysteresisPasses = passes);
                return filter;
            })
            from output in Output(filter, filter.Name)
            from rendered in Render(target.Scope, output, target.Destination, flipped: false)
            select rendered).Bracket();

    // --- [PALETTES]

    internal static IO<Unit> Palettized(CommandScope scope, QuantizationScheme.Palette palette, Option<KernelDispatch> dither, MPSImage input, MPSImage destination)
        => (from extent in input.Colored
            from entries in palette.Source switch {
                PaletteSource.Reduced reduced => Reduce(scope, input, extent, reduced.Count),
                PaletteSource.Mapped mapped => scope.Image(mapped.Lights),
            }
            from written in dither.Match(
                Some: dispatch => scope.Dispatch(dispatch with { WorkUnits = dispatch.WorkUnits + (long)entries.Width * (long)entries.Height }, destination, [input, entries]),
                None: () => Nearest(scope, input, entries, destination))
            select written).Bracket();

    internal static IO<(MPSImage Colors, MPSImage Means)> ClusterMeans(CommandScope scope, MPSImage input, PixelExtent extent, Sample_region region, int count, bool stored)
        => from strip in IO.lift(PixelExtent.Validated(count, 1))
           from colors in scope.Scratch(extent)
           from seeds in scope.Scratch(strip)
           from means in scope.Scratch(strip)
           from covered in scope.Dispatch(new Color_samples { region = region, stored = stored.Flag }, colors, [input])
           from picked in scope.Execute(new LevelPicks(extent, count), [colors], [seeds])
           from clustered in stored && count <= 32 && (long)extent.Width * extent.Height <= 256L * count + extent.Width + extent.Height
               ? scope.Dispatch(Parameters.Of((uint)ClusterPasses).Called("palette_centroids") with {
                   Tile = Some(new MTLSize(256, 1, 1)),
                   Block = (count, 1),
               }, means, [colors, seeds])
               : Cluster(scope, colors, extent, seeds, count, means)
           select ((MPSImage)colors, (MPSImage)means);

    private static IO<MPSImage> Reduce(CommandScope scope, MPSImage input, PixelExtent extent, int count) {
        long samples = (long)count * 64;
        long pixels = (long)extent.Width * extent.Height;
        return from strip in IO.lift(PixelExtent.Validated(count, 1))
               from sampled in pixels <= samples
                   ? IO.pure((Image: input, Extent: extent))
                   : (from factor in IO.pure(double.Sqrt((double)samples / pixels))
                      from coarseExtent in IO.lift(PixelExtent.Validated(
                          int.Max(1, (int)double.Round(extent.Width * factor, MidpointRounding.ToEven)),
                          int.Max(1, (int)double.Round(extent.Height * factor, MidpointRounding.ToEven))))
                      from coarse in scope.Scratch(coarseExtent)
                      from scaled in scope.Encode(MPSImageEdgeMode.Clamp, static d => new MPSImageBilinearScale(d), input, coarse)
                      select (Image: (MPSImage)coarse, Extent: coarseExtent))
               from clustered in ClusterMeans(scope, sampled.Image, sampled.Extent, Statistics.Region(sampled.Extent), count, stored: true)
               from entries in scope.Scratch(strip)
               from occupied in scope.Execute(new OccupiedMeans(count), [clustered.Means], [entries])
               select (MPSImage)entries;
    }

    private static IO<Unit> Nearest(CommandScope scope, MPSImage input, MPSImage entries, MPSImage destination)
        => from image in Textured(input)
           from palette in Textured(entries)
           from filter in use(() => new CIPalettize { InputImage = image, PaletteImage = palette, Perceptual = false })
           from output in Output(filter, filter.Name)
           from written in Render(scope, output, destination, flipped: false)
           select written;

    internal static IO<Unit> Cluster(CommandScope scope, MPSImage colors, PixelExtent extent, MPSTemporaryImage seeds, int count, MPSImage means)
        => iff(
            IO.lift(s_clusters).Map(most => count <= most),
            Clustered(scope, colors, extent, seeds, count, means),
            from moments in IO.lift(PixelExtent.Validated(count, 2))
            from labels in scope.Scratch(extent)
            from settled in toSeq(Range(0, ClusterPasses)).FoldM(seeds, (prior, _) => scope.Chain(moments, prior, (current, next) =>
                scope.Dispatch("palette_labels", labels, [colors, current], count).Bind(_ => scope.Execute(new ClusterMoments(extent, count), [colors, labels], [next]))))
            from copied in scope.Copy(means, [(settled, new Rectangle(0, 0, count, 1), Point.Empty)])
            select copied).As();

    private static IO<Unit> Clustered(CommandScope scope, MPSImage colors, PixelExtent extent, MPSImage seeds, int count, MPSImage means)
        => from image in Textured(colors)
           from centers in Textured(seeds)
           from filter in use(() => new CIKMeans {
               InputImage = image, InputExtent = new CGRect(0, 0, extent.Width, extent.Height), InputCount = count,
               InputPasses = ClusterPasses, Perceptual = false, Means = centers,
           })
           from output in Output(filter, filter.Name)
           from clustered in Render(scope, output, means, flipped: false)
           select clustered;

    // --- [GLYPHS]

    internal static IO<Unit> Glyphs(CommandScope scope, ProceduralField.Glyphs field, MPSImage destination) {
        int side = field.Side;
        int rows = field.Extent.Height / side;
        Seq<(int Index, string Item)> ink = toSeq(field.Elements.Index()).Filter(static held => !string.IsNullOrWhiteSpace(held.Item)).Strict();
        return Fitted(field.Font, ink.Map(static held => held.Item), side).Using(
            font => from tiles in ink.MapM(held => Tile(held.Item, font, new Point(held.Index % field.Columns, rows - 1 - held.Index / field.Columns), side))
                    from atlas in tiles.FoldM(CIImage.ClearImage, static (atlas, tile) => use(() => tile.CreateByCompositingOverImage(atlas)))
                    from written in Render(scope, atlas, destination, flipped: true)
                    select written,
            static font => IO.lift(font.Dispose));
    }

    private static IO<NSFont> Fitted(Option<string> font, Seq<string> elements, int side)
        => from sizes in IO.lift(() => GlyphFonts.Open(font, side)).Using(
               nominal => elements.MapM(element => use(() => new NSAttributedString(element, new NSStringAttributes { Font = nominal })).Map(static text => text.GetSize())),
               static nominal => IO.lift(nominal.Dispose))
           let most = sizes.Fold((Width: 1d, Height: 1d), static (held, size) => (double.Max(held.Width, size.Width), double.Max(held.Height, size.Height)))
           from fitted in IO.lift(() => GlyphFonts.Open(font, (NFloat)(side * double.Min(side / most.Width, side / most.Height))))
           select fitted;

    private static IO<CIImage> Tile(string element, NSFont font, Point cell, int side)
        => from text in use(() => new NSAttributedString(element, new NSStringAttributes { Font = font, ForegroundColor = NSColor.White }))
           from generator in use(() => new CIAttributedTextImageGenerator { Text = text, ScaleFactor = 1f, Padding = 0f })
           from image in Output(generator, element)
           from placed in use(() => image.ImageByApplyingTransform(CGAffineTransform.MakeTranslation(
               (NFloat)((double)cell.X * side + double.Round((side - image.Extent.Width) / 2d, MidpointRounding.ToEven) - image.Extent.X),
               (NFloat)((double)cell.Y * side + double.Round((side - image.Extent.Height) / 2d, MidpointRounding.ToEven) - image.Extent.Y))))
           from tile in use(() => placed.ImageByCroppingToRect(new CGRect((double)cell.X * side, (double)cell.Y * side, side, side)))
           select tile;

    // --- [RENDERING]

    internal static readonly HeldResource<NSDictionary<NSString, NSObject>> s_tags = new(static () => ImageDecoding.s_light.Value.Map(static space => {
        using NSDictionary tags = new CIImageInitializationOptions { ColorSpace = space }.Dictionary;
        return NSDictionary<NSString, NSObject>.FromObjectsAndKeys(tags.Values, tags.Keys, (nint)tags.Count);
    }));

    internal static Fin<CIContext> Context(IMTLCommandQueue queue)
        => ImageDecoding.s_light.Value.Map(space => {
            using NSAutoreleasePool pool = new();
            using NSDictionary options = new CIContextOptions {
                WorkingColorSpace = space, OutputColorSpace = space, WorkingFormatField = (CIFormat?)CIFormat.Rgbaf.GetConstant(), CacheIntermediates = false,
            }.Dictionary;
            using NSDictionary<NSString, NSObject> settings = NSDictionary<NSString, NSObject>.FromObjectsAndKeys(options.Values, options.Keys, (nint)options.Count);
            return CIContext.Create(queue, settings);
        });

    private static IO<CIImage> Textured(MPSImage image)
        => use(IO.lift(() => s_tags.Value.Bind(tags => Optional(CIImage.FromMetalTexture(image.Texture, tags)).ToFin(Fault.Of(MetalReason.Refused, image.PixelFormat)))));

    private static IO<CIImage> Output(CIFilter filter, object subject) => use(IO.lift(() => Optional(filter.OutputImage).ToFin(Fault.Of(MetalReason.Refused, subject))));

    private static IO<Unit> Render(CommandScope scope, CIImage image, MPSImage destination, bool flipped)
        => from extent in destination.Colored
           from context in IO.lift(scope.Encoder.Context.Value)
           let root = scope.Stream.Settled().RootCommandBuffer
           from target in use(() => new CIRenderDestination(destination.Texture, root) {
               AlphaMode = CIRenderDestinationAlphaMode.Premultiplied, ColorSpace = null, Clamped = false, Dithered = false, Flipped = flipped,
           })
           from task in use(IO.lift(() => PipelineCache.Refused(
               context.StartTaskToRender(image, new CGRect(0, 0, extent.Width, extent.Height), target, CGPoint.Empty, out NSError? error),
               error, (extent.Width, extent.Height))))
           select unit;
}
